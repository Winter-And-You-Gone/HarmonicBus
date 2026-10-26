package dev.harmonicbus.harmonic_bus.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Raw-handle lifecycle guard against the JNI seam (android_feed.rs contract:
 * attach once → push → detach exactly once, after the reader thread joined).
 */
class FeedHandleHolderTest {

    private class FakeLink : NativeCaptureLink {
        var active = true
        var attachCalls = 0
        var detachCalls = 0
        val pushed = mutableListOf<Pair<Int, Long>>()
        var attachResult = 0xdeadL

        override fun isSenderActive(): Boolean = active

        override fun attachFeed(): Long {
            attachCalls++
            return attachResult
        }

        override fun pushPcm(handle: Long, samples: FloatArray, tsNs: Long): Boolean {
            pushed += samples.size to tsNs
            return true
        }

        override fun detachFeed(handle: Long) {
            detachCalls++
        }

        override fun requestStopSession() = Unit
    }

    @Test
    fun `attach reports success only for a nonzero handle`() {
        val link = FakeLink()
        val holder = FeedHandleHolder(link)

        link.attachResult = 0L // session not started / already taken
        assertFalse(holder.attach())
        assertEquals(0L, holder.handle)

        // Re-attach after a failed one is allowed (no handle was taken).
        link.attachResult = 0xdeadL
        assertTrue(holder.attach())
        assertEquals(0xdeadL, holder.handle)
    }

    @Test
    fun `push forwards handle data and rejects after detach`() {
        val link = FakeLink()
        val holder = FeedHandleHolder(link)
        holder.attach()

        assertTrue(holder.push(FloatArray(960), 42L))
        assertEquals(listOf(960L to 42L), link.pushed.map { it.first.toLong() to it.second })

        holder.detach()
        assertFalse(holder.push(FloatArray(960), 43L))
        assertEquals(1, link.pushed.size)
    }

    @Test
    fun `detach is idempotent - never a double free`() {
        val link = FakeLink()
        val holder = FeedHandleHolder(link)
        holder.attach()

        holder.detach()
        holder.detach()
        holder.detach()
        assertEquals(1, link.detachCalls)
        assertEquals(0L, holder.handle)
    }

    @Test(expected = IllegalStateException::class)
    fun `double attach is a contract violation`() {
        val link = FakeLink()
        val holder = FeedHandleHolder(link)
        holder.attach()
        holder.attach()
    }
}
