package dev.harmonicbus.harmonic_bus.capture

/**
 * Pure capture stream spec (no android.* types — unit tested on the JVM):
 * HB_FORMAT is fixed at 48 kHz / stereo / f32le end to end (docs/protocol.md
 * §2). The platform side prefers ENCODING_PCM_FLOAT and falls back to
 * ENCODING_PCM_16BIT + in-Kotlin conversion; these constants mirror
 * `AudioFormat.ENCODING_PCM_FLOAT` (=4) / `ENCODING_PCM_16BIT` (=2), and the
 * Android host maps them onto the framework values.
 */
object CaptureStreamSpec {
    const val SAMPLE_RATE = 48_000
    const val CHANNELS = 2

    /** One read/push quantum: 10 ms at 48 kHz. */
    const val CHUNK_FRAMES = 480

    const val ENCODING_FLOAT = 4
    const val ENCODING_16BIT = 2

    /** Interleaved samples per chunk (960). The Rust ring requires even counts. */
    fun chunkSamples(): Int = CHUNK_FRAMES * CHANNELS

    fun bytesPerSample(encoding: Int): Int = if (encoding == ENCODING_FLOAT) 4 else 2

    /** Bytes one chunk occupies in the AudioRecord buffer for `encoding`. */
    fun chunkBytes(encoding: Int): Int = chunkSamples() * bytesPerSample(encoding)

    /**
     * AudioRecord buffer size for `encoding`: at least 4 chunks of headroom
     * (absorbs reader-thread scheduling hiccups), never below the platform
     * minimum `minBufferBytes`.
     */
    fun preferredBufferBytes(encoding: Int, minBufferBytes: Int): Int =
        maxOf(minBufferBytes, chunkBytes(encoding) * 4)

    /** Immutable capture parameters the service turns into an AudioRecord. */
    data class CaptureParams(
        val sampleRate: Int,
        val channelCount: Int,
        val encoding: Int,
        val chunkSamples: Int,
        val bufferBytes: Int,
    )

    /** Build the capture parameters for `encoding` given the platform minimum buffer. */
    fun captureParams(encoding: Int, minBufferBytes: Int): CaptureParams = CaptureParams(
        sampleRate = SAMPLE_RATE,
        channelCount = CHANNELS,
        encoding = encoding,
        chunkSamples = chunkSamples(),
        bufferBytes = preferredBufferBytes(encoding, minBufferBytes),
    )

    /**
     * Convert signed 16-bit LE PCM samples to f32 in [-1, 1) (divide by
     * 32768; -32768 → exactly -1.0f, 32767 → 0.99996948f). Converts the
     * first `count` samples of `pcm` into `out` and returns `count`.
     */
    fun pcm16ToFloat32(pcm: ShortArray, count: Int, out: FloatArray): Int {
        require(count in 0..pcm.size) { "count $count outside pcm size ${pcm.size}" }
        require(out.size >= count) { "out size ${out.size} smaller than count $count" }
        for (i in 0 until count) {
            out[i] = pcm[i] * (1f / 32768f)
        }
        return count
    }
}
