package xyz.haoea.harmonicbus.playback

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.content.ContextCompat
import xyz.haoea.harmonicbus.MainActivity
import xyz.haoea.harmonicbus.capture.BatteryOptimization
import xyz.haoea.harmonicbus.capture.LockPair
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Receiver keep-alive foreground service (manifest
 * foregroundServiceType="mediaPlayback"). The Dart side owns the receiver
 * session; MainActivity polls the Rust running flag and calls [sync], which
 * starts this service while a session is active and stops it afterwards.
 *
 * While running the service holds a low-latency WifiLock and a partial
 * WakeLock (tags "hb-receiver") so a locked screen / Doze does not starve the
 * UDP receive path. Repeated onStartCommand deliveries are gated by
 * [started]: the locks are acquired exactly once and released strictly in
 * onDestroy.
 *
 * The notification's "停止接收" action runs the full Rust stop path before
 * stopping the service, so the bye is flushed while the sockets are alive.
 */
class ReceiverForegroundService : Service() {

    private val started = AtomicBoolean(false)
    private var wakeLockPair: LockPair? = null
    private var wifiLockPair: LockPair? = null
    private var wifiLockPolicy: ReceiverWifiLockPolicy? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val monitorRunnable = object : Runnable {
        override fun run() {
            if (!isRunning) return
            if (!ReceiverBridge.isReceiverActive()) {
                stopSelf()
                return
            }
            val policy = wifiLockPolicy
            val wifiPair = wifiLockPair
            if (policy != null && wifiPair != null) {
                val want = policy.onTick(
                    nowMs = SystemClock.elapsedRealtime(),
                    audioPacketCount = ReceiverBridge.audioPacketCount(),
                )
                val wasHeld = wifiPair.held
                if (want) {
                    wifiPair.acquire()
                } else {
                    wifiPair.release()
                }
                isWifiLockHeld = wifiPair.held
                if (wasHeld != wifiPair.held) {
                    Log.i(
                        TAG,
                        if (wifiPair.held) {
                            "WifiLock acquired (audio active)"
                        } else {
                            "WifiLock released (idle grace elapsed)"
                        },
                    )
                }
            }
            mainHandler.postDelayed(this, MONITOR_INTERVAL_MS)
        }
    }

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        createChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            ReceiverBridge.requestStopSession()
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            startForeground(
                ReceiverNotificationSpec.NOTIFICATION_ID,
                buildNotification(),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
            )
        } catch (t: RuntimeException) {
            // SecurityException (missing type permission) / OEM policy: keep
            // the process alive is pointless without the FGS, so bail out.
            Log.w(TAG, "startForeground(mediaPlayback) rejected", t)
            stopSelf()
            return START_NOT_STICKY
        }
        if (started.compareAndSet(false, true)) acquireLocks()
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        isRunning = false
        mainHandler.removeCallbacks(monitorRunnable)
        wifiLockPair?.release()
        wifiLockPair = null
        isWifiLockHeld = false
        wakeLockPair?.release()
        wakeLockPair = null
        wifiLockPolicy = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    private fun acquireLocks() {
        if (wakeLockPair != null || wifiLockPair != null) return
        val wifi = getSystemService(Context.WIFI_SERVICE) as WifiManager
        val wifiLock = wifi.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, LOCK_TAG)
        wifiLock.setReferenceCounted(false)
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        val wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, LOCK_TAG)
        wakeLock.setReferenceCounted(false)
        // PARTIAL_WAKE_LOCK stays held for the service lifetime so locked-screen /
        // Doze never drops TCP keepalive or the first resumed UDP packet.
        wakeLockPair = LockPair(
            onAcquire = {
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
            },
        ).also { it.acquire() }
        // High-power low-latency WifiLock is acquired initially and dynamically
        // released after idle grace when no active (non-DTX) audio arrives.
        wifiLockPair = LockPair(
            onAcquire = {
                try {
                    wifiLock.acquire()
                } catch (t: RuntimeException) {
                    Log.w(TAG, "WifiLock acquire failed", t)
                }
            },
            onRelease = {
                try {
                    wifiLock.release()
                } catch (t: RuntimeException) {
                    Log.w(TAG, "WifiLock release failed", t)
                }
            },
        ).also {
            it.acquire()
            isWifiLockHeld = it.held
        }
        wifiLockPolicy = ReceiverWifiLockPolicy(startMs = SystemClock.elapsedRealtime())
        mainHandler.removeCallbacks(monitorRunnable)
        mainHandler.postDelayed(monitorRunnable, MONITOR_INTERVAL_MS)
    }

    private fun createChannel() {
        val channel = NotificationChannel(
            ReceiverNotificationSpec.CHANNEL_ID,
            ReceiverNotificationSpec.CHANNEL_NAME,
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "HarmonicBus 接收端混音播放前台服务"
            setSound(null, null)
            enableVibration(false)
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val content = PendingIntent.getActivity(
            this,
            REQUEST_CONTENT,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val builder = Notification.Builder(this, ReceiverNotificationSpec.CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle(ReceiverNotificationSpec.TITLE)
            .setContentText(ReceiverNotificationSpec.TEXT)
            .setContentIntent(content)
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)

        val stop = PendingIntent.getService(
            this,
            REQUEST_STOP,
            Intent(this, ReceiverForegroundService::class.java)
                .setAction(ReceiverNotificationSpec.ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        builder.addAction(
            Notification.Action.Builder(
                // Null icons are hidden by some OEM ROMs (field report: "no
                // stop button in the notification").
                android.graphics.drawable.Icon.createWithResource(
                    this,
                    android.R.drawable.ic_media_pause,
                ),
                ReceiverNotificationSpec.ACTION_STOP_LABEL,
                stop,
            ).build(),
        )

        // 电池优化豁免引导：仍在被优化时给一个跳系统设置页的入口。
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        if (BatteryOptimization.needsHint(power.isIgnoringBatteryOptimizations(packageName))) {
            val settings = PendingIntent.getActivity(
                this,
                REQUEST_BATTERY,
                Intent(BatteryOptimization.SETTINGS_ACTION).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            builder.addAction(
                Notification.Action.Builder(
                    android.graphics.drawable.Icon.createWithResource(
                        this,
                        android.R.drawable.ic_menu_manage,
                    ),
                    ReceiverNotificationSpec.ACTION_BATTERY_LABEL,
                    settings,
                ).build(),
            )
        }
        return builder.build()
    }

    companion object {
        private const val TAG = "hb-receiver"
        private const val LOCK_TAG = "hb-receiver"
        private const val ACTION_STOP = ReceiverNotificationSpec.ACTION_STOP
        private const val REQUEST_CONTENT = 0
        private const val REQUEST_STOP = 1
        private const val REQUEST_BATTERY = 2
        private const val MONITOR_INTERVAL_MS = 1_000L

        /**
         * True from onCreate to onDestroy; read by [sync] and safe to read
         * from any thread (service lifecycle itself runs on the main thread).
         */
        @Volatile
        var isRunning: Boolean = false
            private set

        /** Whether the low-latency WifiLock is currently held (diagnostics). */
        @Volatile
        var isWifiLockHeld: Boolean = false
            private set

        /**
         * Idempotent reconciliation between the Rust session flag and the
         * service state. Must be called on the main thread (MainActivity
         * posts the poller result there); background-start rejections are
         * logged and retried by the next tick.
         */
        fun sync(context: Context, active: Boolean) {
            val app = context.applicationContext
            if (ReceiverKeepAlive.shouldStart(active, isRunning)) {
                try {
                    ContextCompat.startForegroundService(
                        app,
                        Intent(app, ReceiverForegroundService::class.java),
                    )
                } catch (t: RuntimeException) {
                    // ForegroundServiceStartNotAllowedException (API 31+) and
                    // friends: never let a rejected background start crash.
                    Log.w(TAG, "receiver keep-alive start rejected", t)
                }
            } else if (ReceiverKeepAlive.shouldStop(active, isRunning)) {
                try {
                    app.stopService(Intent(app, ReceiverForegroundService::class.java))
                } catch (t: RuntimeException) {
                    Log.w(TAG, "receiver keep-alive stop failed", t)
                }
            }
        }
    }
}
