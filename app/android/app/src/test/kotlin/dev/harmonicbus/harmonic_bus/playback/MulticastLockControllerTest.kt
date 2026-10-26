package dev.harmonicbus.harmonic_bus.playback

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Reference counting around the platform multicast lock (pure JVM, fake LockOps). */
class MulticastLockControllerTest {

    private class FakeLockOps : LockOps {
        val calls = mutableListOf<String>()

        override fun acquire() {
            calls += "acquire"
        }

        override fun release() {
            calls += "release"
        }
    }

    @Test
    fun `releasing without a reference never touches the platform lock`() {
        val ops = FakeLockOps()
        val controller = MulticastLockController(ops)

        controller.setHeld(false)
        controller.releaseAll()

        assertEquals(emptyList<String>(), ops.calls)
        assertFalse(controller.isHeld)
    }

    @Test
    fun `repeated acquire acquires the platform lock only once`() {
        val ops = FakeLockOps()
        val controller = MulticastLockController(ops)

        controller.setHeld(true)
        controller.setHeld(true)
        controller.setHeld(true)

        assertEquals(listOf("acquire"), ops.calls)
        assertTrue(controller.isHeld)
    }

    @Test
    fun `paired release hits zero and releases once`() {
        val ops = FakeLockOps()
        val controller = MulticastLockController(ops)

        controller.setHeld(true)
        controller.setHeld(false)

        assertEquals(listOf("acquire", "release"), ops.calls)
        assertFalse(controller.isHeld)
    }

    @Test
    fun `nested references keep the lock until the last release`() {
        val ops = FakeLockOps()
        val controller = MulticastLockController(ops)

        controller.setHeld(true)
        controller.setHeld(true)
        controller.setHeld(false)
        assertEquals(listOf("acquire"), ops.calls)

        controller.setHeld(false)
        assertEquals(listOf("acquire", "release"), ops.calls)
        assertFalse(controller.isHeld)
    }

    @Test
    fun `releaseAll drops every reference once and is idempotent`() {
        val ops = FakeLockOps()
        val controller = MulticastLockController(ops)

        controller.setHeld(true)
        controller.setHeld(true)
        controller.releaseAll()
        controller.releaseAll()

        assertEquals(listOf("acquire", "release"), ops.calls)
        assertFalse(controller.isHeld)
    }

    @Test
    fun `controller can re-acquire after releaseAll`() {
        val ops = FakeLockOps()
        val controller = MulticastLockController(ops)

        controller.setHeld(true)
        controller.releaseAll()
        controller.setHeld(true)
        controller.setHeld(false)

        assertEquals(listOf("acquire", "release", "acquire", "release"), ops.calls)
        assertFalse(controller.isHeld)
    }
}
