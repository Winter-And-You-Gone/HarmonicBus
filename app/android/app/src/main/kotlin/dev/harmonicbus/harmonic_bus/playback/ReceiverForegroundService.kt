package dev.harmonicbus.harmonic_bus.playback

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.content.ContextCompat
import dev.harmonicbus.harmonic_bus.MainActivity
import dev.harmonicbus.harmonic_bus.capture.BatteryOptimization
import dev.harmonicbus.harmonic_bus.capture.LockPair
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
    private var locks: LockPair? = null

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
        locks?.release() // LockPair: release without acquire is a no-op
        locks = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    private fun acquireLocks() {
        if (locks != null) return
        val wifi = getSystemService(Context.WIFI_SERVICE) as WifiManager
        val wifiLock = wifi.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, LOCK_TAG)
        wifiLock.setReferenceCounted(false)
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        val wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, LOCK_TAG)
        wakeLock.setReferenceCounted(false)
        // Each acquire/release is attempted independently and guarded: a
        // failing platform lock must neither crash the service nor leave the
        // other lock unbalanced.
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

        /**
         * True from onCreate to onDestroy; read by [sync] and safe to read
         * from any thread (service lifecycle itself runs on the main thread).
         */
        @Volatile
        var isRunning: Boolean = false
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
