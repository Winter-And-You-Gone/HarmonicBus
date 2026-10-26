package dev.harmonicbus.harmonic_bus.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Lock hold/release pairing (任务 5) + feed handle lifecycle guard. */
class LockPairTest {

    @Test
    fun `acquire and release are paired one to one`() {
        val calls = mutableListOf<String>()
        val lock = LockPair({ calls += "acquire" }, { calls += "release" })
        assertFalse(lock.held)

        lock.acquire()
        assertTrue(lock.held)
        lock.acquire() // double acquire is a no-op on the platform lock
        assertEquals(listOf("acquire"), calls)

        lock.release()
        assertFalse(lock.held)
        lock.release() // release without hold is a no-op (never unbalanced)
        assertEquals(listOf("acquire", "release"), calls)
    }

    @Test
    fun `re-acquire after release works for a restarted session`() {
        var acquisitions = 0
        var releases = 0
        val lock = LockPair({ acquisitions++ }, { releases++ })

        lock.acquire(); lock.release()
        lock.acquire(); lock.release()
        assertEquals(2, acquisitions)
        assertEquals(2, releases)
        assertFalse(lock.held)
    }
}
