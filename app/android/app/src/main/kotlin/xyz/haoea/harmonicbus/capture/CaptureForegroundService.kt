package xyz.haoea.harmonicbus.capture

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import android.widget.Toast
import java.lang.ref.WeakReference
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * MediaProjection capture foreground service (manifest
 * foregroundServiceType="mediaProjection"). Owns the full capture side:
 * projection → AudioRecord (float preferred, 16-bit + conversion fallback)
 * → reader thread → JNI feed into the Rust sender session.
 *
 * Android 14+ mandated order (SecurityException otherwise): the user's
 * consent result arrives via the intent, [startForeground] with the
 * mediaProjection type runs FIRST, then getMediaProjection (任务 1).
 *
 * RT discipline (docs/ffi.md): the reader thread only calls AudioRecord.read,
 * the 16→f32 conversion and the lock-free JNI push — no allocation in the
 * steady state (the rare partial-read path copies), no locks, no logging.
 *
 * Teardown order (任务 4): stop reader → join → detach feed → release
 * AudioRecord/projection/WifiLock+WakeLock → stopForeground. The Rust session stop
 * (bye) is issued by the state machine via [NativeCaptureLink.requestStopSession].
 */
class CaptureForegroundService : Service() {

    private val running = AtomicBoolean(false)
    private var readerThread: Thread? = null
    private var projection: MediaProjection? = null
    private var projectionCallback: MediaProjection.Callback? = null
    private var audioRecord: AudioRecord? = null
    private var locks: LockPair? = null
    private var feedHolder: FeedHandleHolder? = null
    private var capturing = false

    /** Encoding chosen by the build trial (float preferred, 16-bit fallback). */
    private var activeEncoding: Int = CaptureStreamSpec.ENCODING_FLOAT

    override fun onCreate() {
        super.onCreate()
        createChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            // Notification action: full Rust stop (bye flushed) then tear down.
            CaptureBridge.requestStopSession()
            stopSelf()
            return START_NOT_STICKY
        }
        startCapture(intent)
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        teardown()
        super.onDestroy()
    }

    private fun startCapture(intent: Intent?) {
        if (capturing) return
        val resultCode = intent?.getIntExtra(EXTRA_RESULT_CODE, Int.MIN_VALUE) ?: Int.MIN_VALUE
        val resultData = intent?.let { readResultData(it) }
        if (resultCode == Int.MIN_VALUE || resultData == null) {
            fail("缺少屏幕采集授权数据")
            return
        }
        // Android 14+ order: foreground service with the mediaProjection type
        // must be running BEFORE getMediaProjection is called.
        startForeground(
            NOTIFICATION_ID,
            buildNotification(),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
        )
        Log.i(TAG, "capture: foreground service up (mediaProjection)")

        val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        val proj: MediaProjection = try {
            // SDK 36 types getMediaProjection as @Nullable: reject invalid results.
            manager.getMediaProjection(resultCode, resultData)
                ?: throw IllegalStateException("授权结果无效（code=$resultCode）")
        } catch (t: Throwable) {
            fail("无法获取屏幕采集授权：${t.message}")
            return
        }
        projection = proj
        val callback = object : MediaProjection.Callback() {
            override fun onStop() {
                // Programmatic teardown stops the projection itself; only a
                // user-side revoke is reported upstream.
                if (!capturing) return
                capturing = false
                listener()?.onProjectionRevoked()
            }
        }
        proj.registerCallback(callback, Handler(Looper.getMainLooper()))
        projectionCallback = callback

        // The capture config is built FROM the projection and matches the
        // three usages Android allows apps to capture.
        val config = AudioPlaybackCaptureConfiguration.Builder(proj)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
            .addMatchingUsage(AudioAttributes.USAGE_GAME)
            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
            .build()
        val record = buildRecord(config)
        if (record == null) {
            fail("设备不支持 48kHz 立体声采集格式（float/16bit 均失败）")
            return
        }
        audioRecord = record
        Log.i(TAG, "capture: AudioRecord up (encoding=$activeEncoding)")

        // WifiLock (WIFI_MODE_FULL_LOW_LATENCY) + PARTIAL_WAKE_LOCK（任务 3）：
        // 锁屏/Doze 下维持低延迟 WiFi 与采集 reader 线程运行；LockPair 保证
        // acquire/release 严格配对。
        acquireLocks()

        // Attach the Rust feed (non-RT moment) BEFORE the reader thread exists.
        val holder = FeedHandleHolder(CaptureBridge)
        if (!holder.attach()) {
            fail("发送会话未就绪（或已停止）")
            return
        }
        feedHolder = holder

        capturing = true
        running.set(true) // reader-loop gate; teardown clears it before joining
        isRunning = true
        framesRead.set(0)
        val encoding = activeEncoding
        readerThread = thread(name = "hb-capture-read") {
            Log.i(TAG, "capture: reader thread started (feeding Rust)")
            readLoop(record, holder, encoding)
        }
        listener()?.onCaptureReady()
        // Field reports of "connected but 0 packets" need a visible signal:
        // if the capture stream yields nothing for 3 s (some devices only
        // deliver while media is playing), say so once. Do NOT tear the
        // session down — silence is a legal state.
        Handler(Looper.getMainLooper()).postDelayed({
            if (capturing && framesRead.get() == 0L) {
                Log.w(TAG, "capture: no PCM after 3s (AudioRecord delivering nothing)")
                Toast.makeText(
                    applicationContext,
                    "采集 3 秒无数据：请确认正在播放声音，或检查录屏授权",
                    Toast.LENGTH_LONG,
                ).show()
            }
        }, NO_DATA_WARN_MS)
    }

    /**
     * Prefer ENCODING_PCM_FLOAT; fall back to ENCODING_PCM_16BIT (converted
     * Kotlin-side) when the device rejects float. The trial order IS the
     * priority decision; `activeEncoding` records the outcome.
     */
    private fun buildRecord(config: AudioPlaybackCaptureConfiguration): AudioRecord? {
        // Trial order IS the priority: float first, 16-bit fallback.
        val candidates = listOf(
            CaptureStreamSpec.ENCODING_FLOAT to AudioFormat.ENCODING_PCM_FLOAT,
            CaptureStreamSpec.ENCODING_16BIT to AudioFormat.ENCODING_PCM_16BIT,
        )
        for ((specEncoding, androidEncoding) in candidates) {
            val minBuffer = AudioRecord.getMinBufferSize(
                CaptureStreamSpec.SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_STEREO,
                androidEncoding,
            )
            if (minBuffer <= 0) continue // encoding not usable on this device
            val params = CaptureStreamSpec.captureParams(specEncoding, minBuffer)
            val format = AudioFormat.Builder()
                .setSampleRate(params.sampleRate)
                .setEncoding(androidEncoding)
                .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
                .build()
            val record = try {
                AudioRecord.Builder()
                    .setAudioPlaybackCaptureConfig(config)
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(params.bufferBytes)
                    .build()
            } catch (t: Throwable) {
                Log.w(TAG, "AudioRecord build failed for encoding $androidEncoding", t)
                null
            }
            if (record != null && record.state == AudioRecord.STATE_INITIALIZED) {
                activeEncoding = specEncoding
                return record
            }
            record?.release()
        }
        return null
    }

    /** Reader loop: blocking 10 ms reads → (16→f32 when needed) → JNI push. */
    private fun readLoop(record: AudioRecord, holder: FeedHandleHolder, encoding: Int) {
        // Audio priority: video decoding must not starve the capture reader
        // (a stalled reader makes the sender replay seconds of backlog later).
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO)
        val floats = FloatArray(CaptureStreamSpec.chunkSamples())
        val shorts = ShortArray(CaptureStreamSpec.chunkSamples())
        val floatEncoding = encoding == CaptureStreamSpec.ENCODING_FLOAT
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            fail("AudioRecord 未初始化（state=${record.state}）")
            return
        }
        record.startRecording()
        Log.i(TAG, "capture: reader loop started (encoding=$encoding)")
        var firstChunk = true
        while (running.get()) {
            val n = if (floatEncoding) {
                record.read(floats, 0, floats.size, AudioRecord.READ_BLOCKING)
            } else {
                val r = record.read(shorts, 0, shorts.size, AudioRecord.READ_BLOCKING)
                if (r > 0) CaptureStreamSpec.pcm16ToFloat32(shorts, r, floats) else r
            }
            if (n < 0) {
                Log.w(TAG, "capture: AudioRecord.read error $n")
                fail("AudioRecord 读取失败（$n）")
                return
            }
            if (n == 0) continue
            if (firstChunk) {
                firstChunk = false
                Log.i(TAG, "capture: first PCM chunk ($n samples)")
            }
            framesRead.addAndGet((n / 2).toLong())
            // Steady state pushes the preallocated array; the rare partial
            // read pays one small copy to keep the pushed slice exact.
            val samples = if (n == floats.size) floats else floats.copyOf(n)
            if (samples.size % 2 != 0) continue // never push a half frame
            val tsNs = SystemClock.elapsedRealtimeNanos()
            holder.push(samples, tsNs) // false = dropped Rust-side (counted in pcm_drops)
        }
        record.stop()
        Log.i(TAG, "capture: reader loop stopped (frames=${framesRead.get()})")
    }

    /** Full teardown; idempotent, ordering: join reader → detach → release resources. */
    private fun teardown() {
        capturing = false
        isRunning = false
        running.set(false)
        readerThread?.let { reader ->
            try {
                reader.join(JOIN_TIMEOUT_MS)
            } catch (t: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
        readerThread = null
        // Strictly after the reader thread joined (android_feed.rs contract).
        feedHolder?.detach()
        feedHolder = null
        audioRecord?.let { record ->
            try {
                record.release()
            } catch (t: Throwable) {
                Log.w(TAG, "AudioRecord release failed", t)
            }
        }
        audioRecord = null
        projectionCallback?.let { callback -> projection?.unregisterCallback(callback) }
        projectionCallback = null
        projection?.let { proj ->
            try {
                proj.stop()
            } catch (t: Throwable) {
                Log.w(TAG, "MediaProjection stop failed", t)
            }
        }
        projection = null
        locks?.release() // LockPair: release without acquire is a no-op
        locks = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun acquireLocks() {
        if (locks != null) return
        val wifi = getSystemService(Context.WIFI_SERVICE) as WifiManager
        val wifiLock = wifi.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, LOCK_TAG)
        wifiLock.setReferenceCounted(false)
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        val wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, LOCK_TAG)
        wakeLock.setReferenceCounted(false)
        // 与 ReceiverForegroundService 同口径：逐锁独立 try/catch，单个平台锁
        // 异常不会崩服务，也不会导致另一把锁失衡。
        locks = LockPair(
            onAcquire = {
                try {
                    wifiLock.acquire()
                } catch (t: RuntimeException) {
                    Log.w(TAG, "WifiLock acquire failed", t)
                }
                try {
                    wakeLock.acquire()
                } catch (t: RuntimeException) {
                    Log.w(TAG, "WakeLock acquire failed", t)
                }
            },
            onRelease = {
                try {
                    wakeLock.release()
                } catch (t: RuntimeException) {
                    Log.w(TAG, "WakeLock release failed", t)
                }
                try {
                    wifiLock.release()
                } catch (t: RuntimeException) {
                    Log.w(TAG, "WifiLock release failed", t)
                }
            },
        ).also { it.acquire() }
    }

    private fun fail(reason: String) {
        Log.w(TAG, "capture failed: $reason")
        listener()?.onCaptureFailed(reason)
        teardown()
    }

    private fun readResultData(intent: Intent): Intent? =
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(EXTRA_RESULT_DATA)
        }

    private fun createChannel() {
        val channel = NotificationChannel(
            CHANNEL_ID,
            "采集会话",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "HarmonicBus 屏幕声音采集前台服务"
            setSound(null, null)
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        val builder = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle("HarmonicBus 采集运行中")
            .setContentText("正在发送系统声音到接收端")
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)
        // 通知栏直接停止采集（不用回 App）。Icon 不能为 null：部分厂商 ROM
        // 会隐藏无图标的 action（真机上表现为“没有停止按钮”）。
        val stop = PendingIntent.getService(
            this,
            REQUEST_STOP,
            Intent(this, CaptureForegroundService::class.java)
                .setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        builder.addAction(
            Notification.Action.Builder(
                Icon.createWithResource(this, android.R.drawable.ic_media_pause),
                "停止发送",
                stop,
            ).build(),
        )
        // 电池优化豁免引导（任务 3）：仍在被优化时给一个跳系统设置页的入口。
        if (BatteryOptimization.needsHint(power.isIgnoringBatteryOptimizations(packageName))) {
            val settings = PendingIntent.getActivity(
                this,
                REQUEST_BATTERY,
                Intent(BatteryOptimization.SETTINGS_ACTION).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            builder.addAction(
                Notification.Action.Builder(
                    Icon.createWithResource(this, android.R.drawable.ic_menu_manage),
                    "电池优化设置",
                    settings,
                ).build(),
            )
        }
        return builder.build()
    }

    companion object {
        private const val TAG = "hb-capture"
        private const val LOCK_TAG = "hb-capture"
        private const val CHANNEL_ID = "hb_capture"
        private const val NOTIFICATION_ID = 0x4842 // "HB"
        private const val JOIN_TIMEOUT_MS = 1_000L
        private const val NO_DATA_WARN_MS = 3_000L
        private const val ACTION_STOP = "xyz.haoea.harmonicbus.action.STOP_CAPTURE"
        private const val REQUEST_STOP = 10
        private const val REQUEST_BATTERY = 11
        const val EXTRA_RESULT_CODE = "hb.result_code"
        const val EXTRA_RESULT_DATA = "hb.result_data"

        /** Frames delivered by AudioRecord since capture start (diagnostics). */
        val framesRead = AtomicLong(0)

        /** True while the capture service is feeding PCM (diagnostics). */
        @Volatile
        var isRunning: Boolean = false
            private set

        @Volatile
        private var listenerRef: WeakReference<CaptureServiceEvents>? = null

        /** The state machine registers itself (main thread, activity lifetime). */
        fun setListener(listener: CaptureServiceEvents?) {
            listenerRef = listener?.let { WeakReference(it) }
        }

        private fun listener(): CaptureServiceEvents? = listenerRef?.get()
    }
}
