//! Streaming conversion of a device mix format to [`hb_core::HB_FORMAT`]
//! (48 kHz / 2ch / f32le interleaved).
//!
//! Pure logic, no I/O. Every scratch buffer is allocated once in
//! [`StreamConverter::new`]; [`StreamConverter::convert`] only reads and
//! writes preallocated memory, so it is safe to run on the WASAPI event
//! thread (no allocation, no locks, no syscalls).

use crate::AudioError;
use hb_core::types::HB_FORMAT;

/// Sample encoding of the device mix format accepted by [`StreamConverter`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum InSample {
    /// 32-bit IEEE float — the usual shared-mode mix format on Windows 10+.
    F32,
    /// 16-bit signed PCM — legacy mix formats.
    S16,
}

impl InSample {
    pub(crate) fn bytes_per_sample(self) -> usize {
        match self {
            InSample::F32 => 4,
            InSample::S16 => 2,
        }
    }
}

/// Streaming linear-interpolation resampler to the HB sample rate.
///
/// The output position is tracked in u64 fixed point (2^-32 input-frame
/// units), so every state transition is an integer operation and the
/// concatenated output is bit-identical no matter how the input is split
/// into chunks. Sample interpolation itself is a pure f32 function of
/// (left, right, position). Input/output domain: interleaved stereo f32.
#[derive(Debug)]
pub(crate) struct LinearResampler {
    in_rate: u32,
    /// Input-frame advance per output frame, 2^-32 fixed point:
    /// round(in_rate * 2^32 / out_rate).
    step: u64,
    /// Position of the next output frame relative to the carried frame, in
    /// 2^-32 fixed-point virtual-buffer coordinates: integer part 0 is the
    /// carried last frame of the previous chunk, integer part i is input
    /// frame i-1. Starts at 1.0 so the first emitted sample is exactly the
    /// first input frame.
    pos: u64,
    /// Last frame of the previous chunk (stereo). Used to interpolate across
    /// chunk boundaries; zeros before the first chunk (never read: pos starts
    /// at 1.0 and integer part 0 is only reached after a real carry exists).
    carry: [f32; 2],
}

impl LinearResampler {
    pub(crate) fn new(in_rate: u32) -> Self {
        let out_rate = u128::from(HB_FORMAT.sample_rate);
        let step = (((u128::from(in_rate) << 32) + out_rate / 2) / out_rate) as u64;
        Self {
            in_rate,
            step,
            pos: 1 << 32,
            carry: [0.0; 2],
        }
    }

    /// Upper bound on output frames [`Self::process`] may emit for `n_in`
    /// input frames. Callers must size the output buffer from this.
    pub(crate) fn out_frames_bound(&self, n_in: usize) -> usize {
        (n_in as u64 * u64::from(HB_FORMAT.sample_rate) / u64::from(self.in_rate)) as usize + 2
    }

    /// Resample one chunk of interleaved stereo f32 into `out`.
    /// Returns the number of output frames written (<= out.len()/2). An `out`
    /// smaller than the bound promised at construction is clamped in release
    /// builds; debug builds assert the sizing contract.
    pub(crate) fn process(&mut self, input: &[f32], out: &mut [f32]) -> usize {
        let n_in = input.len() / 2;
        let out_cap = out.len() / 2;
        let mut written = 0usize;
        let mut pos = self.pos;
        // Emit while both interpolation neighbors are available: virtual
        // integer index k (left) and k+1 (right). Index 0 is the carry, index
        // i is input[i-1].
        while written < out_cap {
            let k = (pos >> 32) as usize;
            if k + 1 > n_in {
                break;
            }
            let frac = (pos & 0xFFFF_FFFF) as f32 / 4_294_967_296.0;
            let (l0, l1) = if k == 0 {
                (self.carry[0], self.carry[1])
            } else {
                (input[(k - 1) * 2], input[(k - 1) * 2 + 1])
            };
            let (r0, r1) = (input[k * 2], input[k * 2 + 1]);
            out[written * 2] = l0 + (r0 - l0) * frac;
            out[written * 2 + 1] = l1 + (r1 - l1) * frac;
            written += 1;
            pos += self.step;
        }
        // Rebase onto the next chunk's virtual buffer (new carry = old index
        // n_in). The loop leaves pos < (n_in + 1) << 32, so this stays small.
        self.pos = pos - ((n_in as u64) << 32);
        if n_in > 0 {
            self.carry = [input[(n_in - 1) * 2], input[(n_in - 1) * 2 + 1]];
        }
        written
    }
}

/// Streaming converter: device mix format -> HB_FORMAT (48k/2ch/f32le).
pub(crate) struct StreamConverter {
    in_channels: usize,
    in_blockalign: usize,
    in_sample: InSample,
    /// Decode scratch: interleaved f32 in the mix format's channel count.
    decoded: Vec<f32>,
    /// Fold scratch: interleaved stereo.
    folded: Vec<f32>,
    resampler: Option<LinearResampler>,
}

impl StreamConverter {
    /// `max_in_frames` is the largest per-callback input frame count the
    /// caller will ever pass (the WASAPI buffer size); scratch buffers are
    /// sized for it once, here.
    pub(crate) fn new(
        in_channels: usize,
        in_rate: u32,
        in_sample: InSample,
        max_in_frames: usize,
    ) -> Result<Self, AudioError> {
        let bits = match in_sample {
            InSample::F32 => 32,
            InSample::S16 => 16,
        };
        let unsupported = |channels: usize, rate: u32| {
            Err(AudioError::UnsupportedFormat {
                channels: channels as u16,
                sample_rate: rate,
                bits,
            })
        };
        if in_channels == 0 || in_channels > 64 {
            return unsupported(in_channels, in_rate);
        }
        if !(8_000..=192_000).contains(&in_rate) {
            return unsupported(in_channels, in_rate);
        }
        let resampler = (in_rate != HB_FORMAT.sample_rate).then(|| LinearResampler::new(in_rate));
        Ok(Self {
            in_channels,
            in_blockalign: in_channels * in_sample.bytes_per_sample(),
            in_sample,
            decoded: vec![0.0; in_channels * max_in_frames],
            folded: vec![0.0; 2 * max_in_frames],
            resampler,
        })
    }

    /// Upper bound on output frames [`Self::convert`] may write for `in_frames`
    /// input frames. Callers must size the output buffer from this.
    pub(crate) fn out_frames_bound(&self, in_frames: usize) -> usize {
        match &self.resampler {
            Some(r) => r.out_frames_bound(in_frames),
            None => in_frames,
        }
    }

    /// Convert one raw interleaved mix-format chunk into HB_FORMAT.
    /// Returns the number of output frames written into `out`.
    /// A too-small `out` is clamped (never panics); callers size it with
    /// [`Self::out_frames_bound`].
    pub(crate) fn convert(&mut self, input: &[u8], out: &mut [f32]) -> usize {
        let frames = input.len() / self.in_blockalign;
        let out_cap = out.len() / 2;
        if frames == 0 || out_cap == 0 {
            return 0;
        }
        debug_assert!(
            out.len() >= self.out_frames_bound(frames) * 2,
            "out scratch smaller than out_frames_bound promised at construction"
        );
        // Fast path: mix format is already HB_FORMAT (48k/2ch/f32) — decode
        // straight into `out` with no extra scratch hop.
        if self.in_channels == 2 && self.in_sample == InSample::F32 && self.resampler.is_none() {
            let n = frames.min(out_cap);
            decode(&input[..n * 8], InSample::F32, &mut out[..n * 2]);
            return n;
        }
        let decoded = &mut self.decoded[..frames * self.in_channels];
        decode(input, self.in_sample, decoded);
        let stereo: &[f32] = if self.in_channels == 2 {
            &self.decoded[..frames * 2]
        } else {
            let folded = &mut self.folded[..frames * 2];
            fold_to_stereo(
                &self.decoded[..frames * self.in_channels],
                self.in_channels,
                folded,
            );
            folded
        };
        match &mut self.resampler {
            None => {
                let n = frames.min(out_cap);
                out[..n * 2].copy_from_slice(&stereo[..n * 2]);
                n
            }
            Some(r) => r.process(stereo, out),
        }
    }
}

/// Decode interleaved little-endian samples to interleaved f32.
/// `dst.len()` samples are consumed from `input` (f32: 4 B each, s16: 2 B).
pub(crate) fn decode(input: &[u8], sample: InSample, dst: &mut [f32]) {
    match sample {
        InSample::F32 => {
            for (i, d) in dst.iter_mut().enumerate() {
                let b = &input[i * 4..i * 4 + 4];
                *d = f32::from_le_bytes([b[0], b[1], b[2], b[3]]);
            }
        }
        InSample::S16 => {
            for (i, d) in dst.iter_mut().enumerate() {
                let b = &input[i * 2..i * 2 + 2];
                *d = f32::from(i16::from_le_bytes([b[0], b[1]])) / 32768.0;
            }
        }
    }
}

/// Encode interleaved f32 to little-endian bytes (the playback write path).
pub(crate) fn encode_f32_le(src: &[f32], dst: &mut [u8]) {
    for (i, v) in src.iter().enumerate() {
        dst[i * 4..i * 4 + 4].copy_from_slice(&v.to_le_bytes());
    }
}

/// Fold interleaved multi-channel audio to stereo in place of `dst`.
/// 1ch: duplicated to L/R. 2ch+: the first two channels are kept as-is
/// (front-left/front-right for standard Windows channel masks).
/// `dst` must hold `frames * 2` samples.
pub(crate) fn fold_to_stereo(src: &[f32], channels: usize, dst: &mut [f32]) {
    let frames = src.len() / channels;
    match channels {
        1 => {
            for (f, v) in src.iter().take(frames).enumerate() {
                dst[f * 2] = *v;
                dst[f * 2 + 1] = *v;
            }
        }
        2 => dst[..frames * 2].copy_from_slice(src),
        _ => {
            for f in 0..frames {
                dst[f * 2] = src[f * channels];
                dst[f * 2 + 1] = src[f * channels + 1];
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Deterministic LCG so jitter-style scenarios need no `rand` dependency.
    fn lcg_next(state: &mut u64) -> u64 {
        *state = state
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        *state >> 33
    }

    #[test]
    fn decode_f32_preserves_exact_bits() {
        let samples = [1.0f32, -0.5, 0.0, -1.0, f32::MIN_POSITIVE];
        let mut bytes = Vec::new();
        for s in &samples {
            bytes.extend_from_slice(&s.to_le_bytes());
        }
        let mut out = vec![0f32; samples.len()];
        decode(&bytes, InSample::F32, &mut out);
        assert_eq!(out, samples);
    }

    #[test]
    fn decode_s16_scales_by_32768() {
        let input: [i16; 4] = [0, 16384, -16384, 32767];
        let mut bytes = Vec::new();
        for v in &input {
            bytes.extend_from_slice(&v.to_le_bytes());
        }
        let mut out = vec![0f32; input.len()];
        decode(&bytes, InSample::S16, &mut out);
        assert_eq!(out[0], 0.0);
        assert_eq!(out[1], 0.5);
        assert_eq!(out[2], -0.5);
        assert!((out[3] - (32767.0 / 32768.0)).abs() < f32::EPSILON);
    }

    #[test]
    fn fold_policies_one_two_and_six_channels() {
        // 1ch duplicated
        let mut dst = vec![0f32; 4];
        fold_to_stereo(&[0.25, 0.75], 1, &mut dst);
        assert_eq!(dst, [0.25, 0.25, 0.75, 0.75]);
        // 2ch pass-through
        let src = [1.0, 2.0, 3.0, 4.0];
        fold_to_stereo(&src, 2, &mut dst);
        assert_eq!(dst, [1.0, 2.0, 3.0, 4.0]);
        // 6ch: only front-left/front-right (channels 0 and 1) kept
        let src = [
            1.0, 2.0, 99.0, 99.0, 99.0, 99.0, 5.0, 6.0, 99.0, 99.0, 99.0, 99.0,
        ];
        let mut dst = vec![0f32; 4];
        fold_to_stereo(&src, 6, &mut dst);
        assert_eq!(dst, [1.0, 2.0, 5.0, 6.0]);
    }

    #[test]
    fn resampler_96k_downsample_takes_every_other_frame() {
        // step = 2 exactly: integral positions pass every second input frame.
        // 12 samples = 6 stereo frames at 96 kHz -> 3 frames at 48 kHz.
        let input: Vec<f32> = (0..12).map(|i| i as f32).collect();
        let mut out = vec![0f32; 8];
        let mut r = LinearResampler::new(96_000);
        let n = r.process(&input, &mut out);
        assert_eq!(n, 3);
        // Frames 0, 2, 4 = stereo pairs (0,1), (4,5), (8,9).
        assert_eq!(&out[..n * 2], &[0., 1., 4., 5., 8., 9.]);
    }

    #[test]
    fn resampler_24k_upsample_interpolates_midpoints() {
        // step = 0.5: frames [0,2,4] -> [0,1,2,3] now, 4 waits for the next
        // chunk's right neighbor (deferred, not dropped).
        let input = [0.0, 0.0, 2.0, 2.0, 4.0, 4.0];
        let mut out = vec![0f32; 16];
        let mut r = LinearResampler::new(24_000);
        let n = r.process(&input, &mut out);
        assert_eq!(n, 4);
        assert_eq!(&out[..n * 2], &[0., 0., 1., 1., 2., 2., 3., 3.]);
        // Continuation chunk completes the stream: carry 4 interpolates in.
        let next = [6.0, 6.0, 8.0, 8.0];
        let mut out2 = vec![0f32; 16];
        let n2 = r.process(&next, &mut out2);
        assert_eq!(n2, 4);
        assert_eq!(&out2[..n2 * 2], &[4., 4., 5., 5., 6., 6., 7., 7.]);
    }

    #[test]
    fn resampler_output_identical_across_chunk_splits() {
        // Same stream, split by a fixed-seed pseudo-random chunk schedule:
        // state must make the concatenated output bit-identical.
        let frames = 500;
        let mut input = Vec::with_capacity(frames * 2);
        for f in 0..frames {
            let l = (f as f32 * 0.37).sin();
            input.push(l);
            input.push(-l);
        }
        let mut whole = vec![0f32; 4096];
        let mut r = LinearResampler::new(44_100);
        let n_whole = r.process(&input, &mut whole);

        let mut streamed = Vec::new();
        let mut r = LinearResampler::new(44_100);
        let mut state = 0x2545_F491_4F6C_DD1Du64;
        let mut off = 0usize;
        while off < input.len() {
            let take = (lcg_next(&mut state) as usize % 199 + 1) * 2;
            let end = (off + take).min(input.len());
            let mut buf = vec![0f32; 4096];
            let n = r.process(&input[off..end], &mut buf);
            streamed.extend_from_slice(&buf[..n * 2]);
            off = end;
        }
        assert_eq!(streamed, whole[..n_whole * 2]);
    }

    #[test]
    fn converter_bound_covers_every_chunk_size() {
        // Property: for a fixed-seed pseudo-random frame schedule, the emitted
        // frame count never exceeds out_frames_bound.
        for &(rate, channels) in &[(44_100u32, 2usize), (96_000, 6), (48_000, 1), (88_200, 4)] {
            let mut conv =
                StreamConverter::new(channels, rate, InSample::F32, 4_000).expect("in range");
            let blockalign = channels * 4;
            let mut state = 0x1234_5678_9ABC_DEF0u64;
            for _ in 0..200 {
                let frames = lcg_next(&mut state) as usize % 2_000;
                let input = vec![0u8; frames * blockalign];
                let mut out = vec![0f32; 8_096];
                let n = conv.convert(&input, &mut out);
                assert!(
                    n <= conv.out_frames_bound(frames),
                    "rate {rate} ch {channels} frames {frames} -> {n}"
                );
            }
        }
    }

    #[test]
    fn converter_s16_6ch_keeps_front_pair() {
        // 48 kHz mix, s16, 6 channels: values pass through without resampling
        // after s16 -> f32 scaling (i / 32768).
        let frames = 3usize;
        let mut input = Vec::new();
        for f in 0..frames {
            for ch in 0..6i16 {
                input.extend_from_slice(&((f as i16 + 1) * 100 * (ch + 1)).to_le_bytes());
            }
        }
        let mut conv = StreamConverter::new(6, 48_000, InSample::S16, 64).expect("in range");
        let mut out = vec![0f32; 128];
        let n = conv.convert(&input, &mut out);
        assert_eq!(n, frames);
        let expected: Vec<f32> = [100.0, 200.0, 200.0, 400.0, 300.0, 600.0]
            .iter()
            .map(|v| v / 32768.0)
            .collect();
        assert_eq!(&out[..n * 2], &expected[..6]);
    }

    #[test]
    fn converter_44k1_constant_preserves_dc_and_count() {
        // A constant signal must stay bit-identical through the resampler and
        // the total frame count must not depend on chunk splitting.
        let frames = 4_410usize; // 100 ms at 44.1 kHz
        let mut input = Vec::with_capacity(frames * 8);
        for _ in 0..frames {
            input.extend_from_slice(&0.5f32.to_le_bytes());
            input.extend_from_slice(&(-0.25f32).to_le_bytes());
        }
        let mut conv = StreamConverter::new(2, 44_100, InSample::F32, 4_410).expect("in range");
        let mut out = vec![0f32; 10_000]; // >= out_frames_bound(4410) * 2 = 9604
        let n = conv.convert(&input, &mut out);
        // 44100/48000 is not a binary-exact step, allow ±1 accumulated ulp.
        assert!(
            (n as i64 - 4_800).abs() <= 1,
            "100 ms at 44.1 kHz -> ~4800 frames at 48 kHz, got {n}"
        );
        assert!(out[..n * 2].iter().all(|&v| v == 0.5 || v == -0.25));
        // Even/odd split of the same stream (2205 + 2205 frames) must produce
        // the same total as one big chunk.
        let mut conv2 = StreamConverter::new(2, 44_100, InSample::F32, 2_500).expect("in range");
        let mut total = 0usize;
        let mut out2 = vec![0f32; 10_000];
        let (a, b) = input.split_at(frames * 4);
        total += conv2.convert(a, &mut out2);
        total += conv2.convert(b, &mut out2);
        assert_eq!(total, n);
    }

    #[test]
    fn converter_fast_path_passthrough_exact() {
        // 48k/2ch/f32 mix format must come out bit-identical (no resampler).
        let src: [f32; 6] = [1.0, -2.5, 0.0, f32::MIN_POSITIVE, -1.0, 3.75e-40];
        let mut input = Vec::new();
        for v in &src {
            input.extend_from_slice(&v.to_le_bytes());
        }
        let mut conv = StreamConverter::new(2, 48_000, InSample::F32, 16).expect("in range");
        let mut out = vec![0f32; 32];
        let n = conv.convert(&input, &mut out);
        assert_eq!(n, 3);
        assert_eq!(&out[..6], &src);
    }

    #[test]
    fn converter_rejects_out_of_range_formats() {
        assert!(matches!(
            StreamConverter::new(0, 48_000, InSample::F32, 16),
            Err(AudioError::UnsupportedFormat { channels: 0, .. })
        ));
        assert!(matches!(
            StreamConverter::new(2, 384_000, InSample::F32, 16),
            Err(AudioError::UnsupportedFormat {
                sample_rate: 384_000,
                ..
            })
        ));
    }

    #[test]
    fn encode_f32_le_round_trips_decode() {
        let src: [f32; 3] = [0.25, -0.75, 1.0];
        let mut dst = vec![0u8; 12];
        encode_f32_le(&src, &mut dst);
        let mut back = vec![0f32; 3];
        decode(&dst, InSample::F32, &mut back);
        assert_eq!(back, src);
    }
}
