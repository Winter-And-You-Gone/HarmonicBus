package dev.harmonicbus.harmonic_bus.playback

import org.junit.Assert.assertEquals
import org.junit.Test

/** Notification ids/labels are a contract with the manual test checklist. */
class ReceiverNotificationSpecTest {

    @Test
    fun `channel and notification ids stay stable`() {
        assertEquals("hb_receiver", ReceiverNotificationSpec.CHANNEL_ID)
        assertEquals("HarmonicBus 接收", ReceiverNotificationSpec.CHANNEL_NAME)
        assertEquals(12001, ReceiverNotificationSpec.NOTIFICATION_ID)
    }

    @Test
    fun `notification text and action labels are stable`() {
        assertEquals("HarmonicBus 接收运行中", ReceiverNotificationSpec.TITLE)
        assertEquals("正在混音播放局域网音频", ReceiverNotificationSpec.TEXT)
        assertEquals("停止接收", ReceiverNotificationSpec.ACTION_STOP_LABEL)
        assertEquals("电池优化设置", ReceiverNotificationSpec.ACTION_BATTERY_LABEL)
        assertEquals(
            "dev.harmonicbus.harmonic_bus.action.STOP_RECEIVER",
            ReceiverNotificationSpec.ACTION_STOP,
        )
    }
}
