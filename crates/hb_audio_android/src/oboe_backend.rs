//! Oboe playback backend (Android only).
//!
//! One supervisor thread per stream: opens the stream, starts it, then parks
//! until [`crate::OutputHandle::drop`] wakes it. Oboe owns the RT callback
//! thread; `on_audio_ready` only zero-fills and calls the user pull.
//!
//! Steady-state cost on the callback thread is a memset plus the pull; no
//! allocation, locks, syscalls or logging (docs/ffi.md RT rules). The error
//! callback runs on a different Oboe thread and only stores a flag plus one
//! `eprintln!`.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use oboe::{
    AudioOutputCallback, AudioOutputStreamSafe, AudioStream, AudioStreamAsync, AudioStreamBuilder,
    DataCallbackResult, Error, Output, PerformanceMode, SampleRateConversionQuality, SharingMode,
    Stereo,
};

use crate::{AudioError, PlaybackJob, PullCallback};

/// 5 ms at 48 kHz — inside the 5–10 ms playback budget of
/// docs/latency-budget.md; Oboe may adjust it to the device burst size.
const FRAMES_PER_CALLBACK: i32 = 240;
/// Upper bound for one Oboe callback buffer. Oboe's default buffer is a few
/// bursts; 8192 frames (170 ms at 48 kHz) leaves ample headroom. A buffer
/// larger than this plays as silence instead of allocating on the RT thread.
const MAX_CALLBACK_FRAMES: usize = 8192;
/// Upper bound for [`crate::OutputHandle::drop`] waiting on Oboe's stop.
const STOP_TIMEOUT_NS: i64 = 100_000_000;
/// Supervisor park slice; `unpark` from drop short-circuits it.
const PARK_SLICE: Duration = Duration::from_millis(100);

/// Oboe output callback: the RT boundary. Zero-fills the buffer (the
/// `mix_into` contract) and lets the host pull a full period.
struct OutputPull {
    pull: Box<PullCallback>,
    /// Interleaved f32 staging buffer. oboe-rs hands the callback a slice of
    /// `(f32, f32)` frames (its stereo frame type), while `mix_into` writes
    /// interleaved `f32`; this buffer is preallocated at setup so the copy
    /// stays allocation-free on the RT thread.
    scratch: Vec<f32>,
    /// Set by the error callback (separate Oboe thread) so the supervisor
    /// exits instead of parking forever after a device loss.
    dead: Arc<AtomicBool>,
}

impl AudioOutputCallback for OutputPull {
    type FrameType = (f32, Stereo);

    fn on_audio_ready(
        &mut self,
        _audio_stream: &mut dyn AudioOutputStreamSafe,
        audio_data: &mut [(f32, f32)],
    ) -> DataCallbackResult {
        // 契约（docs/ffi.md mix_into）：欠载即静音，绝无垃圾内存。
        // `render_frames` pre-zeroes, pulls, then copies into Oboe's (L, R)
        // frame slice; an oversized callback degrades to silence instead of
        // allocating on this thread.
        crate::render_frames(audio_data, &mut self.scratch, &mut *self.pull);
        DataCallbackResult::Continue
    }

    fn on_error_after_close(
        &mut self,
        _audio_stream: &mut dyn AudioOutputStreamSafe,
        error: Error,
    ) {
        // Not the RT callback: logging is allowed here.
        self.dead.store(true, Ordering::Release);
        eprintln!("hb_audio_android: output stream error: {error:?}");
    }
}

pub(crate) fn run(job: PlaybackJob) {
    let PlaybackJob { pull, stop, ready } = job;
    let dead = Arc::new(AtomicBool::new(false));
    let mut stream = match open_stream(pull, Arc::clone(&dead)) {
        Ok(s) => s,
        Err(e) => {
            let _ = ready.send(Err(e));
            return;
        }
    };
    if let Err(e) = stream
        .start()
        .map_err(|e| backend_error("start output stream", e))
    {
        let _ = ready.send(Err(e));
        return;
    }
    if ready.send(Ok(())).is_err() {
        // Nobody holds the handle (caller vanished during setup): stop
        // instead of parking forever with a live stream.
        let _ = stream.stop_with_timeout(STOP_TIMEOUT_NS);
        return;
    }

    // Oboe drives the callbacks; this thread only supervises the lifetime.
    while !stop.load(Ordering::Acquire) && !dead.load(Ordering::Acquire) {
        std::thread::park_timeout(PARK_SLICE);
    }
    let _ = stream.stop_with_timeout(STOP_TIMEOUT_NS);
    // Dropping the stream closes it; Oboe has no callbacks after stop/close.
}

fn open_stream(
    pull: Box<PullCallback>,
    dead: Arc<AtomicBool>,
) -> Result<AudioStreamAsync<Output, OutputPull>, AudioError> {
    AudioStreamBuilder::default()
        .set_output()
        .set_stereo()
        .set_f32()
        .set_sample_rate(hb_core::types::HB_FORMAT.sample_rate as i32)
        .set_frames_per_callback(FRAMES_PER_CALLBACK)
        .set_performance_mode(PerformanceMode::LowLatency)
        .set_sharing_mode(SharingMode::Shared)
        // Only matters when the device's native format differs; otherwise
        // Oboe opens the requested format directly (no converter inserted).
        .set_format_conversion_allowed(true)
        .set_sample_rate_conversion_quality(SampleRateConversionQuality::Medium)
        .set_callback(OutputPull {
            pull,
            scratch: vec![0.0; MAX_CALLBACK_FRAMES * 2],
            dead,
        })
        .open_stream()
        .map_err(map_open_error)
}

fn map_open_error(e: Error) -> AudioError {
    match e {
        Error::Disconnected | Error::NoService => {
            AudioError::NoDevice(format!("no audio output device: {e:?}"))
        }
        Error::InvalidFormat | Error::InvalidRate | Error::OutOfRange => {
            AudioError::UnsupportedFormat {
                channels: hb_core::types::HB_FORMAT.channels,
                sample_rate: hb_core::types::HB_FORMAT.sample_rate,
                bits: 32,
            }
        }
        other => backend_error("open output stream", other),
    }
}

fn backend_error(context: &str, e: Error) -> AudioError {
    AudioError::Backend(format!("{context}: {e:?}"))
}
