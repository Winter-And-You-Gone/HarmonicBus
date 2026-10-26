package dev.harmonicbus.harmonic_bus.playback

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Start/stop gating matrix for the receiver keep-alive service. */
class ReceiverKeepAliveTest {

    @Test
    fun `service starts only while a session is active and the service is not running`() {
        assertFalse(ReceiverKeepAlive.shouldStart(active = false, running = false))
        assertTrue(ReceiverKeepAlive.shouldStart(active = true, running = false))
        assertFalse(ReceiverKeepAlive.shouldStart(active = false, running = true))
        assertFalse(ReceiverKeepAlive.shouldStart(active = true, running = true))
    }

    @Test
    fun `service stops only after the session ended while it is running`() {
        assertFalse(ReceiverKeepAlive.shouldStop(active = false, running = false))
        assertFalse(ReceiverKeepAlive.shouldStop(active = true, running = false))
        assertTrue(ReceiverKeepAlive.shouldStop(active = false, running = true))
        assertFalse(ReceiverKeepAlive.shouldStop(active = true, running = true))
    }
}
