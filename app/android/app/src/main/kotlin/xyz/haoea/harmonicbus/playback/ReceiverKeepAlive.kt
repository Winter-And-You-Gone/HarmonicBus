package xyz.haoea.harmonicbus.playback

/**
 * Pure start/stop gating for the receiver keep-alive foreground service.
 * `running` mirrors [ReceiverForegroundService.isRunning]; both transitions
 * are idempotent so a repeated poll tick can neither double-start nor
 * double-stop the service.
 */
object ReceiverKeepAlive {
    fun shouldStart(active: Boolean, running: Boolean): Boolean = active && !running

    fun shouldStop(active: Boolean, running: Boolean): Boolean = !active && running
}

/**
 * Pure state machine deciding whether the receiver foreground service should
 * hold the high-power `WIFI_MODE_FULL_LOW_LATENCY` WifiLock.
 *
 * Starts held for an initial [idleGraceMs] window so connection startup gets
 * low-latency Wi-Fi immediately. Whenever non-DTX audio packets advance, the
 * lock is acquired (or kept) immediately and the grace timer resets. Once no
 * active audio packets arrive for [idleGraceMs] (all senders silent-idle/DTX
 * or disconnected), the WifiLock is released while the foreground service and
 * PARTIAL_WAKE_LOCK remain alive to receive resumed packets and TCP keepalive.
 */
class ReceiverWifiLockPolicy(
    startMs: Long,
    private val idleGraceMs: Long = DEFAULT_IDLE_GRACE_MS,
) {
    private var lastAudioAtMs: Long = startMs
    private var lastPacketCount: Long = 0L

    var shouldHold: Boolean = true
        private set

    fun onTick(nowMs: Long, audioPacketCount: Long): Boolean {
        if (audioPacketCount != lastPacketCount) {
            lastPacketCount = audioPacketCount
            lastAudioAtMs = nowMs
            shouldHold = true
        } else if (nowMs - lastAudioAtMs >= idleGraceMs) {
            shouldHold = false
        }
        return shouldHold
    }

    companion object {
        const val DEFAULT_IDLE_GRACE_MS: Long = 12_000L
    }
}

/**
 * Notification contract shared by the service and its JVM tests. Framework
 * types are deliberately absent so the values stay testable off-device.
 */
object ReceiverNotificationSpec {
    const val CHANNEL_ID = "hb_receiver"
    const val CHANNEL_NAME = "HarmonicBus 接收"
    const val NOTIFICATION_ID = 12001
    const val TITLE = "HarmonicBus 接收运行中"
    const val TEXT = "正在混音播放局域网音频"
    const val ACTION_STOP = "xyz.haoea.harmonicbus.action.STOP_RECEIVER"
    const val ACTION_STOP_LABEL = "停止接收"
    const val ACTION_BATTERY_LABEL = "电池优化设置"
}
