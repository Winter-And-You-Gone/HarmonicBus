package dev.harmonicbus.harmonic_bus.capture

/**
 * Kotlin → Rust seam for the platform-supplied PCM path (JNI exports live in
 * crates/hb_bridge/src/session/android_feed.rs). Pure interface — faked in
 * unit tests; [dev.harmonicbus.harmonic_bus.capture.CaptureBridge] is the
 * production implementation.
 */
interface NativeCaptureLink {
    /** Mirrors the sender session running flag (polled by the auth state machine). */
    fun isSenderActive(): Boolean

    /**
     * Take the session's feed-side ring producer out; returns an owning raw
     * handle (0 = no active session / already attached). Call only from the
     * capture-start path (non-RT), before the reader thread exists.
     */
    fun attachFeed(): Long

    /** RT path from the AudioRecord reader thread: no locks, no allocation Rust-side. */
    fun pushPcm(handle: Long, samples: FloatArray, tsNs: Long): Boolean

    /**
     * Reclaim the ring producer. MUST be called exactly once, strictly after
     * the reader thread has been joined (double detach is a double free;
     * [FeedHandleHolder] enforces the once).
     */
    fun detachFeed(handle: Long)

    /** Full session stop (bye + teardown): consent denied / projection revoked fallback. */
    fun requestStopSession()
}

/**
 * Guards the raw native feed handle lifecycle: attach exactly once, detach
 * idempotent (second detach is a no-op, never a double free), push rejected
 * after detach. The service joins the reader thread before detaching.
 */
class FeedHandleHolder(private val link: NativeCaptureLink) {
    @Volatile
    var handle: Long = 0L
        private set

    /** Returns false when the session had no feed (not started / already taken). */
    fun attach(): Boolean {
        check(handle == 0L) { "feed already attached" }
        handle = link.attachFeed()
        return handle != 0L
    }

    /** Push one interleaved chunk; false after detach or when the chunk was dropped. */
    fun push(samples: FloatArray, tsNs: Long): Boolean {
        val h = handle
        return h != 0L && link.pushPcm(h, samples, tsNs)
    }

    fun detach() {
        val h = handle
        if (h != 0L) {
            handle = 0L
            link.detachFeed(h)
        }
    }
}
