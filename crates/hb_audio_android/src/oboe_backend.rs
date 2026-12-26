//! Oboe playback backend (Android only).
//!
//! One supervisor thread per stream: opens the stream, starts it, then parks
//! until [`crate::OutputHandle::drop`] wakes it. Oboe owns the RT callback
//! thread; `on_audio_ready` only zero-fills and calls the user pull.
//!
//! Steady-state cost on the callback thread is a memset plus the pull; no
//! allocation, locks, syscalls or logging (docs/ffi.md RT rules). The error
//! callback runs on a different Oboe thread and only stores a flag, records
//! the failure into the stream health and emits one `eprintln!`.
//!
//! Recovery: none in-worker (deliberately degraded vs `hb_audio_win`).
//! oboe-rs moves the callback object — which owns the user pull closure and,
//! through it, the mixer state (`ReceiverRt`) — into C++ Oboe ownership
//! (`Box::into_raw`, freed by C++ when the stream is deleted) with no API to
//! move it back out, so a dead stream cannot be rebuilt around the same
//! closure without unsafe aliasing between the C++ callback thread and this
//! supervisor. On stream death the supervisor exits and reports health;
//! hb_bridge re-opens at the caller level (the parking slot preserves the
//! mixer state).

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use oboe::{
    AudioOutputCallback, AudioOutputStreamSafe, AudioStream, AudioStreamAsync, AudioStreamBuilder,
    AudioStreamSafe, DataCallbackResult, Error, Output, PerformanceMode,
    SampleRateConversionQuality, SharingMode, Stereo, StreamState,
};

use crate::{AudioError, CallbackStallDetector, PlaybackJob, PullCallback, StreamHealth};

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
    /// Monotonic callback heartbeat incremented on every `on_audio_ready`
    /// invocation (single lock-free Relaxed add). Read by the supervisor to
    /// catch silent `AT::remove` / callback stalls when `on_error_after_close`
    /// never fires.
    cb_count: Arc<AtomicU64>,
    /// Supervisor thread handle so `on_error_after_close` wakes it immediately.
    wake: thread::Thread,
    /// Stream health shared with [`crate::OutputHandle`]; the error callback
    /// records the failure so the watchdog layer can name it later.
    health: Arc<StreamHealth>,
}

impl AudioOutputCallback for OutputPull {
    type FrameType = (f32, Stereo);

    fn on_audio_ready(
        &mut self,
        _audio_stream: &mut dyn AudioOutputStreamSafe,
        audio_data: &mut [(f32, f32)],
    ) -> DataCallbackResult {
        self.cb_count.fetch_add(1, Ordering::Relaxed);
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
        // Not the RT callback: logging is allowed here (exactly one line).
        self.dead.store(true, Ordering::Release);
        self.health
            .note_error(format!("output stream error: {error:?}"));
        eprintln!("hb_audio_android: output stream error: {error:?}");
        self.wake.unpark();
    }
}

/// Whether an Oboe stream state after `start()` means the stream is no longer
/// running and must be torn down for caller-level rebuild.
fn is_stream_state_dead(state: StreamState) -> bool {
    !matches!(state, StreamState::Starting | StreamState::Started)
}

pub(crate) fn run(job: PlaybackJob) {
    let PlaybackJob {
        pull,
        stop,
        ready,
        health,
    } = job;
    let dead = Arc::new(AtomicBool::new(false));
    let cb_count = Arc::new(AtomicU64::new(0));
    let wake = thread::current();
    let mut stream = match open_stream(
        pull,
        Arc::clone(&dead),
        Arc::clone(&cb_count),
        wake,
        Arc::clone(&health),
    ) {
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

    // Oboe drives the callbacks; this thread supervises lifetime and watches
    // for both explicit error callbacks (`dead`), silent stream-state deaths
    // (`get_state`), and callback stalls (`cb_count` frozen while awake).
    let mut stall_detector = CallbackStallDetector::new(Instant::now());
    while !stop.load(Ordering::Acquire) && !dead.load(Ordering::Acquire) {
        std::thread::park_timeout(PARK_SLICE);
        if stop.load(Ordering::Acquire) || dead.load(Ordering::Acquire) {
            break;
        }
        let state = stream.get_state();
        if is_stream_state_dead(state) {
            let msg = format!("output stream state became {state:?}");
            health.note_error(msg.clone());
            eprintln!("hb_audio_android: {msg}");
            break;
        }
        let count = cb_count.load(Ordering::Relaxed);
        if stall_detector.observe(count, Instant::now()) {
            let msg = format!("output callback stalled for 3s (cb_count={count}, state={state:?})");
            health.note_error(msg.clone());
            eprintln!("hb_audio_android: {msg}");
            break;
        }
    }
    let _ = stream.stop_with_timeout(STOP_TIMEOUT_NS);
    // Dropping the stream closes it; Oboe has no callbacks after stop/close.
}

fn open_stream(
    pull: Box<PullCallback>,
    dead: Arc<AtomicBool>,
    cb_count: Arc<AtomicU64>,
    wake: thread::Thread,
    health: Arc<StreamHealth>,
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
            cb_count,
            wake,
            health,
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
