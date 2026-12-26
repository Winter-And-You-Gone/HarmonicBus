package xyz.haoea.harmonicbus.playback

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

    @Test
    fun `wifi lock policy holds during initial grace then releases when idle`() {
        val policy = ReceiverWifiLockPolicy(startMs = 1_000L, idleGraceMs = 12_000L)
        assertTrue(policy.shouldHold)
        assertTrue(policy.onTick(nowMs = 12_999L, audioPacketCount = 0L))
        assertFalse(policy.onTick(nowMs = 13_000L, audioPacketCount = 0L))
        assertFalse(policy.shouldHold)
    }

    @Test
    fun `wifi lock policy re-acquires immediately on audio resume and releases after silence`() {
        val policy = ReceiverWifiLockPolicy(startMs = 0L, idleGraceMs = 12_000L)
        // Idle past grace -> released.
        assertFalse(policy.onTick(nowMs = 12_000L, audioPacketCount = 0L))
        // First active audio packet arrives -> re-acquired immediately.
        assertTrue(policy.onTick(nowMs = 15_000L, audioPacketCount = 1L))
        // Streaming continues -> stays held.
        assertTrue(policy.onTick(nowMs = 25_000L, audioPacketCount = 4000L))
        // Sender enters DTX (packet count freezes) -> stays held during grace.
        assertTrue(policy.onTick(nowMs = 36_999L, audioPacketCount = 4000L))
        // Grace elapsed -> released.
        assertFalse(policy.onTick(nowMs = 37_000L, audioPacketCount = 4000L))
        // Audio resumes -> re-acquired immediately.
        assertTrue(policy.onTick(nowMs = 50_000L, audioPacketCount = 4004L))
        // Session restarts (counter resets to 0) -> re-arms initial grace window.
        assertTrue(policy.onTick(nowMs = 60_000L, audioPacketCount = 0L))
        assertFalse(policy.onTick(nowMs = 72_000L, audioPacketCount = 0L))
    }
}
