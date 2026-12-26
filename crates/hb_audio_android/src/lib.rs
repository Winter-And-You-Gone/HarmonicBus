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
//! until [`OutputHandle::drop`], which requests a stop and joins with a
//! bounded wait (see *Wait bounds* below). Error callbacks run on a separate
//! Oboe thread; that thread is exempt from the RT logging rule for exactly
//! one `eprintln!` line, and additionally records the failure into the
//! stream health ([`OutputHandle::last_error`]).
//!
//! # Recovery and health
//!
//! Stream death (Oboe `Error::Disconnected` / `NoService`, device removal,
//! audio service crash) is visible through [`OutputHandle::is_finished`] /
//! [`OutputHandle::last_error`]: the supervisor notices the dead flag, stops
//! cleanly and exits, so a still-held handle whose thread has finished means
//! the stream died unexpectedly. Unlike `hb_audio_win`, this worker does
//! **not** rebuild the stream in place ([`OutputHandle::restarts`] therefore
//! stays 0): oboe-rs moves the callback object — which owns the user `pull`
//! closure and, through it, the mixer state (`ReceiverRt`) — into C++ Oboe
//! ownership (`Box::into_raw`, freed by C++ when the stream is deleted) and
//! offers no way to move the closure back out. A rebuild would mean handing
//! the *same* closure to a second callback object, i.e. unsafe aliasing
//! between the C++ callback thread and the supervisor; the designed recovery
//! path is caller-level instead: dropping the handle returns `ReceiverRt`
//! to hb_bridge's parking slot and a fresh `open_default_output` re-wraps it
//! (same flow as a device switch).
//!
//! # Wait bounds (docs/ffi.md: all platform waits must have an upper limit)
//!
//! - ready wait in [`open_default_output`]: 5 s (`OUTPUT_READY_TIMEOUT`);
//!   on timeout the caller gets an error and the detached supervisor exits
//!   on its own under its stop flag;
//! - supervisor join in [`OutputHandle::drop`]: 500 ms
//!   (`WORKER_JOIN_TIMEOUT`, same as `hb_audio_win`); when the bound elapses
//!   the supervisor is detached and finishes by itself;
//! - Oboe stop: `stop_with_timeout(100 ms)`; supervisor park slices 100 ms;
//!   no restart backoff (no in-worker rebuild, see *Recovery* above).
//!
//! Non-goals for v1: no exclusive mode; device switching stays a
//! caller-level operation (drop the handle, re-open).
//!
//! Platform scope: the Oboe backend exists only on Android. Other targets
//! (workspace builds, Windows Flutter desktop) compile the same API surface
//! as stubs returning [`AudioError::Backend`].

#[cfg(target_os = "android")]
mod oboe_backend;

use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::mpsc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

/// How long [`open_default_output`] waits for the Oboe stream to start.
/// Oboe setup on a wedged audio service can block indefinitely; an unbounded
/// wait would freeze the caller's stop path (docs/ffi.md wait bounds, same
/// 5 s as `hb_audio_win`'s `CAPTURE_READY_TIMEOUT`).
#[cfg(target_os = "android")]
const OUTPUT_READY_TIMEOUT: Duration = Duration::from_secs(5);

/// Upper bound on the supervisor join performed by the handle drops. A
/// supervisor stuck inside an Oboe call must not freeze the caller's stop
/// button; when the bound elapses the thread is detached and exits on its
/// own under its stop flag (same as `hb_audio_win`).
const WORKER_JOIN_TIMEOUT: Duration = Duration::from_millis(500);

/// Pure, deterministic detector for a silent Oboe callback stall (e.g.
/// AudioFlinger `AT::remove` that never delivered `on_error_after_close`).
///
/// An active Oboe output stream invokes `on_audio_ready` continuously
/// (~5–40 ms per callback) even during DTX silence (it still pulls zeroed
/// buffers from `ReceiverRt::mix_into`). A frozen `cb_count` while the
/// process itself is awake therefore means the underlying audio track is
/// dead or wedged.
///
/// Freeze safety: if Android's ROM freezer suspends the whole process, both
/// Oboe and the supervisor thread pause together. When unfrozen, the
/// supervisor sees a single large tick jump (`dt > max_normal_tick`), which
/// resets the stall window instead of false-triggering before Oboe resumes.
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
#[derive(Debug)]
pub(crate) struct CallbackStallDetector {
    last_cb_count: u64,
    last_tick_at: Instant,
    stall_started_at: Instant,
    stalled_ticks: u32,
    stall_threshold: Duration,
    min_stalled_ticks: u32,
    max_normal_tick: Duration,
}

#[cfg_attr(not(target_os = "android"), allow(dead_code))]
impl CallbackStallDetector {
    /// Production defaults: 3.0 s of continuous awake ticks (>= 20 ticks of
    /// <= 500 ms each) with zero callback progress.
    pub(crate) fn new(now: Instant) -> Self {
        Self::with_params(now, Duration::from_secs(3), 20, Duration::from_millis(500))
    }

    pub(crate) fn with_params(
        now: Instant,
        stall_threshold: Duration,
        min_stalled_ticks: u32,
        max_normal_tick: Duration,
    ) -> Self {
        Self {
            last_cb_count: 0,
            last_tick_at: now,
            stall_started_at: now,
            stalled_ticks: 0,
            stall_threshold,
            min_stalled_ticks,
            max_normal_tick,
        }
    }

    /// Feed one supervisor tick's `(cb_count, now)`. Returns `true` once the
    /// callback has been stalled for at least `stall_threshold` across at
    /// least `min_stalled_ticks` normal (non-frozen) ticks.
    pub(crate) fn observe(&mut self, cb_count: u64, now: Instant) -> bool {
        let dt = now.saturating_duration_since(self.last_tick_at);
        self.last_tick_at = now;

        if cb_count != self.last_cb_count {
            self.last_cb_count = cb_count;
            self.stall_started_at = now;
            self.stalled_ticks = 0;
            return false;
        }

        // Large gap between supervisor ticks means the whole process was
        // suspended/throttled (e.g. Android Doze/freezer). Reset the window so
        // Oboe gets a fresh grace period to resume callbacks after wake.
        if dt > self.max_normal_tick {
            self.stall_started_at = now;
            self.stalled_ticks = 0;
            return false;
        }

        self.stalled_ticks = self.stalled_ticks.saturating_add(1);
        self.stalled_ticks >= self.min_stalled_ticks
            && now.saturating_duration_since(self.stall_started_at) >= self.stall_threshold
    }
}

/// 流健康度：由错误回调写、上层 watchdog 读（读写分离）。
///
/// 与 `hb_audio_win` 的 `worker::StreamHealth` 对称，hb_bridge 统一消费。
/// 本后端不在 worker 内重建流（crate 文档 *Recovery*），所以没有
/// `note_restart`——`restarts()` 恒为 0。
#[derive(Debug, Default)]
pub(crate) struct StreamHealth {
    restarts: AtomicU32,
    last_error: Mutex<Option<String>>,
}

impl StreamHealth {
    #[cfg_attr(not(target_os = "android"), allow(dead_code))]
    fn note_error(&self, msg: String) {
        if let Ok(mut slot) = self.last_error.lock() {
            *slot = Some(msg);
        }
    }

    fn restarts(&self) -> u32 {
        self.restarts.load(Ordering::Relaxed)
    }

    fn last_error(&self) -> Option<String> {
        self.last_error.lock().ok().and_then(|g| g.clone())
    }
}

/// Join a supervisor thread without letting a wedged Oboe call block the
/// caller (the UI's stop path) forever (docs/ffi.md wait bounds). A reaper
/// thread owns the join; if the bound elapses we simply stop waiting — the
/// supervisor keeps its stop flag and exits whenever its current call
/// returns.
fn join_worker_bounded(join: JoinHandle<()>) {
    let (tx, rx) = mpsc::channel();
    let spawned = thread::Builder::new()
        .name("hb-audio-join".to_owned())
        .spawn(move || {
            let _ = join.join();
            let _ = tx.send(());
        });
    // Spawn failure detaches the worker: dropping the un-run closure drops
    // the JoinHandle, which is the documented "do not wait" path.
    if spawned.is_ok() {
        let _ = rx.recv_timeout(WORKER_JOIN_TIMEOUT);
    }
}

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
/// the supervisor thread (blocks at most ~`WORKER_JOIN_TIMEOUT`).
#[derive(Debug)]
pub struct OutputHandle {
    stop: Arc<AtomicBool>,
    /// Supervisor thread handle; `unpark` makes drop's stop request wake it
    /// immediately instead of waiting for the park timeout.
    wake: thread::Thread,
    join: Option<JoinHandle<()>>,
    /// 播放健康度（重启次数 / 最近错误），供上层 watchdog 与界面读取。
    health: Arc<StreamHealth>,
}

impl OutputHandle {
    /// Whether the supervisor thread has finished.
    ///
    /// Normal shutdown drops the handle, so `true` while the caller still
    /// holds it means the stream died unexpectedly (device removed, audio
    /// service crash — the reason is in [`Self::last_error`]). The watchdog
    /// layer (hb_bridge) re-opens from the parking slot when it sees this.
    pub fn is_finished(&self) -> bool {
        self.join.as_ref().is_none_or(JoinHandle::is_finished)
    }

    /// Number of in-worker stream rebuilds. This backend never rebuilds
    /// in-worker (crate docs, *Recovery*), so it stays 0; the method exists
    /// to keep the handle API symmetric with `hb_audio_win` / `hb_audio_ohos`.
    pub fn restarts(&self) -> u32 {
        self.health.restarts()
    }

    /// Most recent stream error (kept even after a successful rebuild, for
    /// post-mortem).
    pub fn last_error(&self) -> Option<String> {
        self.health.last_error()
    }
}

impl Drop for OutputHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        self.wake.unpark();
        if let Some(join) = self.join.take() {
            join_worker_bounded(join);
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
    /// Stream health shared with the returned [`OutputHandle`]; the error
    /// callback records device loss here so the watchdog can name it.
    pub(crate) health: Arc<StreamHealth>,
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
/// synchronously with a bounded wait ([`OUTPUT_READY_TIMEOUT`]): this
/// function returns only after the stream is running or failed.
#[cfg(target_os = "android")]
pub fn open_default_output(
    pull: impl FnMut(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    let (ready_tx, ready_rx) = mpsc::sync_channel(1);
    let stop = Arc::new(AtomicBool::new(false));
    let health = Arc::new(StreamHealth::default());
    let job = PlaybackJob {
        pull: Box::new(pull),
        stop: Arc::clone(&stop),
        ready: ready_tx,
        health: Arc::clone(&health),
    };
    let join = thread::Builder::new()
        .name("hb-audio-android-playback".to_owned())
        .spawn(move || oboe_backend::run(job))
        .map_err(|e| AudioError::Backend(format!("spawn playback thread: {e}")))?;
    let wake = join.thread().clone();
    match ready_rx.recv_timeout(OUTPUT_READY_TIMEOUT) {
        Ok(Ok(())) => Ok(OutputHandle {
            stop,
            wake,
            join: Some(join),
            health,
        }),
        Ok(Err(e)) => {
            // Setup failed fast: the worker already sent its verdict and is
            // exiting, so this join is bounded by construction.
            join_worker_bounded(join);
            Err(e)
        }
        Err(mpsc::RecvTimeoutError::Timeout) => {
            // Worker wedged in Oboe setup (audio service restarting, driver
            // hang): tell it to stop and detach — it exits when the current
            // Oboe call returns. Blocking here would freeze the caller's
            // stop path indefinitely (docs/ffi.md wait bounds).
            stop.store(true, Ordering::Release);
            wake.unpark();
            join_worker_bounded(join);
            Err(AudioError::Backend(format!(
                "playback stream did not start within {} ms",
                OUTPUT_READY_TIMEOUT.as_millis()
            )))
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => {
            join_worker_bounded(join);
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

    /// Stream health round trip: the same shape hb_audio_win tests, so the
    /// hb_bridge watchdog can consume all three backends uniformly.
    #[test]
    fn stream_health_read_write_round_trip() {
        let health = StreamHealth::default();
        assert_eq!(health.restarts(), 0);
        assert_eq!(health.last_error(), None);
        health.note_error("output stream error: Disconnected".to_owned());
        assert_eq!(health.restarts(), 0);
        assert_eq!(
            health.last_error().as_deref(),
            Some("output stream error: Disconnected")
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

    #[test]
    fn stall_detector_stays_quiet_while_callbacks_advance() {
        let t0 = Instant::now();
        let mut det = CallbackStallDetector::new(t0);
        for i in 1..=100u64 {
            let now = t0 + Duration::from_millis(i * 100);
            // Even 1 callback per 100 ms (DTX silence still runs at ~50-200 Hz)
            // keeps the detector healthy.
            assert!(!det.observe(i, now));
        }
    }

    #[test]
    fn stall_detector_triggers_after_sustained_awake_silence_of_callbacks() {
        let t0 = Instant::now();
        let mut det = CallbackStallDetector::new(t0);
        // Healthy for 1 s (callbacks advancing).
        for i in 1..=10u64 {
            assert!(!det.observe(i * 20, t0 + Duration::from_millis(i * 100)));
        }
        // Track silently removed at t=1.0s: cb_count freezes at 200 while
        // supervisor keeps ticking every 100 ms.
        let freeze_cb = 200;
        let mut triggered_at = None;
        for step in 1..=35u64 {
            let now = t0 + Duration::from_millis(1000 + step * 100);
            if det.observe(freeze_cb, now) {
                triggered_at = Some(step * 100);
                break;
            }
        }
        assert_eq!(
            triggered_at,
            Some(3000),
            "must trigger at 3.0 s of continuous stalled awake ticks"
        );
    }

    #[test]
    fn stall_detector_does_not_false_trigger_after_process_freeze() {
        let t0 = Instant::now();
        let mut det = CallbackStallDetector::new(t0);
        assert!(!det.observe(10, t0 + Duration::from_millis(100)));
        // Process frozen for 30 s: supervisor wakes with a single large dt.
        let wake = t0 + Duration::from_secs(30);
        assert!(
            !det.observe(10, wake),
            "process freeze jump must reset stall window, not false-trigger"
        );
        // Even 2.9 s after wake with no callback yet, still within grace.
        for step in 1..=29u64 {
            assert!(!det.observe(10, wake + Duration::from_millis(step * 100)));
        }
        // Callback resumes at 2.95 s -> resets completely.
        assert!(!det.observe(11, wake + Duration::from_millis(2950)));
    }

    #[test]
    fn stall_detector_ignores_spurious_rapid_wake_storms() {
        let t0 = Instant::now();
        let mut det = CallbackStallDetector::new(t0);
        // 50 rapid wakeups inside 50 ms must not trigger because elapsed < 3 s.
        for i in 1..=50u64 {
            assert!(!det.observe(0, t0 + Duration::from_millis(i)));
        }
    }
}
