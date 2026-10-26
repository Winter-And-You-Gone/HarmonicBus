package dev.harmonicbus.harmonic_bus.playback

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
 * Notification contract shared by the service and its JVM tests. Framework
 * types are deliberately absent so the values stay testable off-device.
 */
object ReceiverNotificationSpec {
    const val CHANNEL_ID = "hb_receiver"
    const val CHANNEL_NAME = "HarmonicBus 接收"
    const val NOTIFICATION_ID = 12001
    const val TITLE = "HarmonicBus 接收运行中"
    const val TEXT = "正在混音播放局域网音频"
    const val ACTION_STOP = "dev.harmonicbus.harmonic_bus.action.STOP_RECEIVER"
    const val ACTION_STOP_LABEL = "停止接收"
    const val ACTION_BATTERY_LABEL = "电池优化设置"
}
