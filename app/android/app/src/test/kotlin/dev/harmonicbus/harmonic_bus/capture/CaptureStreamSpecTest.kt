package dev.harmonicbus.harmonic_bus.capture

import org.junit.Assert.assertEquals
import org.junit.Test

/** Capture parameter construction + 16→32 bit conversion (任务 2/5). */
class CaptureStreamSpecTest {

    // —— AudioRecord 参数构造 ——

    @Test
    fun `capture params are 48k stereo with 10ms chunks`() {
        val params = CaptureStreamSpec.captureParams(CaptureStreamSpec.ENCODING_FLOAT, minBufferBytes = 0)
        assertEquals(48_000, params.sampleRate)
        assertEquals(2, params.channelCount)
        assertEquals(480, params.chunkSamples / params.channelCount) // 480 frames
        assertEquals(960, params.chunkSamples)
    }

    @Test
    fun `buffer keeps at least four chunks and never drops below the platform minimum`() {
        val floatChunkBytes = CaptureStreamSpec.chunkBytes(CaptureStreamSpec.ENCODING_FLOAT)
        assertEquals(960 * 4, floatChunkBytes)
        // Four chunks of headroom when the platform minimum is smaller.
        assertEquals(floatChunkBytes * 4, CaptureStreamSpec.preferredBufferBytes(CaptureStreamSpec.ENCODING_FLOAT, 1024))
        // Platform minimum wins when it is larger.
        assertEquals(200_000, CaptureStreamSpec.preferredBufferBytes(CaptureStreamSpec.ENCODING_FLOAT, 200_000))

        val bitsChunkBytes = CaptureStreamSpec.chunkBytes(CaptureStreamSpec.ENCODING_16BIT)
        assertEquals(960 * 2, bitsChunkBytes)
        assertEquals(bitsChunkBytes * 4, CaptureStreamSpec.preferredBufferBytes(CaptureStreamSpec.ENCODING_16BIT, 0))
    }

    @Test
    fun `encoding constants mirror AudioFormat values`() {
        // AudioFormat.ENCODING_PCM_FLOAT == 4, ENCODING_PCM_16BIT == 2; the
        // service maps spec constants onto the framework ones positionally.
        assertEquals(4, CaptureStreamSpec.ENCODING_FLOAT)
        assertEquals(2, CaptureStreamSpec.ENCODING_16BIT)
    }

    // —— 16→32bit 转换 ——

    @Test
    fun `pcm16 to float32 maps full scale exactly`() {
        val pcm = shortArrayOf(0, 1, -1, 32767, -32768, 16384, -16384)
        val out = FloatArray(pcm.size)
        val n = CaptureStreamSpec.pcm16ToFloat32(pcm, pcm.size, out)
        assertEquals(pcm.size, n)
        assertEquals(0.0f, out[0], 0.0f)
        assertEquals(1f / 32768f, out[1], 0.0f)
        assertEquals(-1f / 32768f, out[2], 0.0f)
        assertEquals(32767f / 32768f, out[3], 0.0f) // never reaches +1.0
        assertEquals(-1.0f, out[4], 0.0f) // -32768 maps to exactly -1.0
        assertEquals(0.5f, out[5], 0.0f)
        assertEquals(-0.5f, out[6], 0.0f)
    }

    @Test
    fun `pcm16 to float32 preserves interleaved order and partial counts`() {
        // L/R pairs must stay adjacent — the Rust ring expects interleaved stereo.
        val pcm = shortArrayOf(100, -200, 300, -400)
        val out = FloatArray(4)
        CaptureStreamSpec.pcm16ToFloat32(pcm, pcm.size, out)
        for (i in pcm.indices) {
            assertEquals(pcm[i] * (1f / 32768f), out[i], 0.0f)
        }

        val partial = FloatArray(4)
        val n = CaptureStreamSpec.pcm16ToFloat32(pcm, 2, partial)
        assertEquals(2, n)
        assertEquals(100 * (1f / 32768f), partial[0], 0.0f)
        assertEquals(-200 * (1f / 32768f), partial[1], 0.0f)
    }

    @Test(expected = IllegalArgumentException::class)
    fun `pcm16 to float32 rejects count beyond the source array`() {
        CaptureStreamSpec.pcm16ToFloat32(ShortArray(2), 3, FloatArray(4))
    }

    @Test(expected = IllegalArgumentException::class)
    fun `pcm16 to float32 rejects an output smaller than count`() {
        CaptureStreamSpec.pcm16ToFloat32(ShortArray(4), 4, FloatArray(2))
    }
}
