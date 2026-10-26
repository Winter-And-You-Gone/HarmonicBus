//! Oboe low-latency playback for Android.
//! 契约：docs/architecture.md §关键设计决策 3；docs/ffi.md 线程分区。
//!
//! Audio format is fixed at [`hb_core::HB_FORMAT`] (48 kHz / stereo /
//! f32le interleaved) end to end, exactly like `hb_audio_win`. The pull
//! model matches that crate: [`open_default_output`] takes an
//! `FnMut(&mut [f32])` that fills one Oboe callback buffer, and the backend
//! pre-zeroes it so a short pull degrades to silence instead of garbage.
//!
//! # Backend choice
//!
//! [`oboe`](https://crates.io/crates/oboe) (oboe-rs 0.6) instead of cpal's
//! Oboe backend:
//! - oboe-rs is a thin safe wrapper over Oboe itself, so the callback buffer
//!   maps 1:1 onto the existing `pull(&mut [f32])` RT boundary — no extra
//!   cross-platform stream abstraction on the audio path;
//! - it links the Oboe C++ sources with the NDK toolchain through `cc`
//!   (no cmake/bindgen requirement at build time), which keeps
//!   `cargo ndk` self-contained;
//! - cpal would add its device/stream state machine and a larger dependency
//!   graph for no gain, since v1 has one fixed format and one output.
//!
//! Oboe picks AAudio when available (Android 8.1+) and falls back to
//! OpenSL ES; the stream is requested as shared / low-latency with 5 ms
//! callbacks. Format conversion is allowed so a device whose native mix
//! rate or sample type differs still opens at HB_FORMAT (Oboe only inserts
//! a converter when the device needs it).
//!
//! # Thread / RT discipline
//!
//! `on_audio_ready` runs on Oboe's own real-time callback thread: it only
//! zero-fills the buffer, calls `pull` (which drives
//! `ReceiverRt::mix_into`), and returns — no allocation, locks, syscalls or
//! logging. A dedicated supervisor thread opens/starts the stream and parks
//! until [`OutputHandle::drop`], which requests a stop and joins (blocking at
//! most ~100 ms). Error callbacks run on a separate Oboe thread and only set
//! a flag plus one `eprintln!`.
//!
//! Non-goals for v1 (same as `hb_audio_win`): no automatic device-switch or
//! stream-reconnect recovery — a removed output ends the stream and callers
//! re-open; no exclusive mode.
//!
//! Platform scope: the Oboe backend exists only on Android. Other targets
//! (workspace builds, Windows Flutter desktop) compile the same API surface
//! as stubs returning [`AudioError::Backend`].

#[cfg(target_os = "android")]
mod oboe_backend;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(target_os = "android")]
use std::sync::mpsc;
use std::thread::{self, JoinHandle};

/// Errors surfaced by this crate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AudioError {
    /// No output device / audio service available.
    NoDevice(String),
    /// Oboe/backend failure during setup or streaming (error text included).
    Backend(String),
    /// The requested HB_FORMAT could not be opened on this device.
    UnsupportedFormat {
        channels: u16,
        sample_rate: u32,
        bits: u16,
    },
}

impl std::fmt::Display for AudioError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AudioError::NoDevice(d) => write!(f, "audio device unavailable: {d}"),
            AudioError::Backend(e) => write!(f, "Oboe backend error: {e}"),
            AudioError::UnsupportedFormat {
                channels,
                sample_rate,
                bits,
            } => write!(
                f,
                "unsupported output format: {channels}ch {sample_rate} Hz {bits}-bit"
            ),
        }
    }
}

impl std::error::Error for AudioError {}

/// Handle for a running playback stream. Dropping stops the stream and joins
/// the supervisor thread (blocks at most ~100 ms).
#[derive(Debug)]
pub struct OutputHandle {
    stop: Arc<AtomicBool>,
    /// Supervisor thread handle; `unpark` makes drop's stop request wake it
    /// immediately instead of waiting for the park timeout.
    wake: thread::Thread,
    join: Option<JoinHandle<()>>,
}

impl Drop for OutputHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        self.wake.unpark();
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}

/// User playback callback: fills an HB_FORMAT slice (interleaved f32) once
/// per Oboe callback. `FnMut` so hosts can drive
/// `ReceiverRt::mix_into(&mut self, …)` without locking on the RT thread
/// (docs/ffi.md thread-partition contract).
#[cfg(target_os = "android")]
pub(crate) type PullCallback = dyn FnMut(&mut [f32]) + Send;

#[cfg(target_os = "android")]
pub(crate) struct PlaybackJob {
    pub(crate) pull: Box<PullCallback>,
    pub(crate) stop: Arc<AtomicBool>,
    pub(crate) ready: mpsc::SyncSender<Result<(), AudioError>>,
}

/// Render one Oboe callback buffer through the user pull.
///
/// Contract (docs/ffi.md thread partition, identical to `hb_audio_win`):
/// - `scratch` is pre-zeroed **before** `pull`, so a pull that fills only
///   part of the period plays silence for the rest instead of stale samples;
/// - the interleaved `f32` result is copied into Oboe's `(L, R)` frame slice
///   (channel order preserved);
/// - a callback larger than the preallocated scratch plays silence — the RT
///   thread must not allocate or index out of bounds.
///
/// Pure (no Oboe types beyond the frame tuple), so the callback contract is
/// unit-tested off-device while the real callback runs exactly this code.
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
pub(crate) fn render_frames(
    frames: &mut [(f32, f32)],
    scratch: &mut [f32],
    pull: &mut dyn FnMut(&mut [f32]),
) {
    let needed = frames.len().saturating_mul(2);
    if needed > scratch.len() {
        frames.fill((0.0, 0.0));
        return;
    }
    let out = &mut scratch[..needed];
    out.fill(0.0);
    pull(out);
    for (frame, pair) in frames.iter_mut().zip(out.as_chunks::<2>().0) {
        *frame = (pair[0], pair[1]);
    }
}

/// Open the default output device for shared-mode playback at HB_FORMAT.
///
/// `pull(out)` runs on Oboe's real-time callback thread once per callback
/// buffer (5 ms requested). The slice is pre-zeroed; whatever `pull` does
/// not overwrite plays as silence, matching the `mix_into` pre-clear
/// contract in docs/ffi.md.
///
/// Setup (stream open + start) runs on a dedicated thread and is reported
/// synchronously: this function returns only after the stream is running or
/// failed.
#[cfg(target_os = "android")]
pub fn open_default_output(
    pull: impl FnMut(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    let (ready_tx, ready_rx) = mpsc::sync_channel(1);
    let stop = Arc::new(AtomicBool::new(false));
    let job = PlaybackJob {
        pull: Box::new(pull),
        stop: Arc::clone(&stop),
        ready: ready_tx,
    };
    let join = thread::Builder::new()
        .name("hb-audio-android-playback".to_owned())
        .spawn(move || oboe_backend::run(job))
        .map_err(|e| AudioError::Backend(format!("spawn playback thread: {e}")))?;
    let wake = join.thread().clone();
    match ready_rx.recv() {
        Ok(Ok(())) => Ok(OutputHandle {
            stop,
            wake,
            join: Some(join),
        }),
        Ok(Err(e)) => {
            let _ = join.join();
            Err(e)
        }
        Err(_) => {
            let _ = join.join();
            Err(AudioError::Backend(
                "playback worker died during setup".to_owned(),
            ))
        }
    }
}

/// Non-Android stub: same signature, no backend.
#[cfg(not(target_os = "android"))]
pub fn open_default_output(
    _pull: impl FnMut(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    Err(AudioError::Backend(
        "Oboe playback is Android-only".to_owned(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn render_preserves_channel_order_and_zero_fills_first() {
        let mut frames = [(0.0, 0.0); 3];
        let mut scratch = [0.0f32; 8];
        // A pull that leaves scratch untouched must play silence, not stale
        // data (the `mix_into` pre-clear contract).
        scratch[..6].fill(7.0);
        render_frames(&mut frames, &mut scratch, &mut |_| {});
        assert_eq!(frames, [(0.0, 0.0), (0.0, 0.0), (0.0, 0.0)]);

        let mut scratch = [0.0f32; 8];
        render_frames(&mut frames, &mut scratch, &mut |out| {
            for (i, v) in out.iter_mut().enumerate() {
                *v = (i as f32 + 1.0) * if i % 2 == 0 { 1.0 } else { -1.0 };
            }
        });
        assert_eq!(frames, [(1.0, -2.0), (3.0, -4.0), (5.0, -6.0)]);
    }

    #[test]
    fn render_zeroes_a_partial_pull_remainder() {
        let mut frames = [(9.0, 9.0); 4];
        let mut scratch = [0.0f32; 8];
        // Fill only the first two frames; the rest must be silence.
        render_frames(&mut frames, &mut scratch, &mut |out| {
            out[..4].copy_from_slice(&[0.5, 0.25, -0.5, -0.25]);
        });
        assert_eq!(frames, [(0.5, 0.25), (-0.5, -0.25), (0.0, 0.0), (0.0, 0.0)]);
    }

    #[test]
    fn render_oversized_callback_plays_silence_without_touching_scratch() {
        // Scratch holds 2 frames; the callback asks for 4 → silence, and the
        // pull must not even be invoked (it would be given too small a slice).
        let mut frames = [(3.0, 3.0); 4];
        let mut scratch = [0.0f32; 4];
        let mut called = false;
        render_frames(&mut frames, &mut scratch, &mut |_| called = true);
        assert_eq!(frames, [(0.0, 0.0); 4]);
        assert!(!called, "oversized callback must not call pull");
    }

    #[test]
    fn render_empty_callback_is_a_no_op() {
        let mut frames: [(f32, f32); 0] = [];
        let mut scratch = [0.0f32; 4];
        render_frames(&mut frames, &mut scratch, &mut |_| {});
    }

    #[test]
    fn error_display_names_the_backend() {
        assert_eq!(
            AudioError::Backend("open output stream: Unavailable".into()).to_string(),
            "Oboe backend error: open output stream: Unavailable"
        );
        assert_eq!(
            AudioError::NoDevice("no output".into()).to_string(),
            "audio device unavailable: no output"
        );
        assert_eq!(
            AudioError::UnsupportedFormat {
                channels: 2,
                sample_rate: 48_000,
                bits: 32,
            }
            .to_string(),
            "unsupported output format: 2ch 48000 Hz 32-bit"
        );
    }

    /// Off-device contract: the stub fails loudly instead of pretending to
    /// play. Live Oboe behavior is covered by docs/manual-test-checklist.md
    /// M-13 on a real device.
    #[cfg(not(target_os = "android"))]
    #[test]
    fn non_android_open_reports_backend_error() {
        let err = open_default_output(|_| {}).expect_err("stub must not open a stream");
        assert_eq!(
            err,
            AudioError::Backend("Oboe playback is Android-only".to_owned())
        );
    }
}
