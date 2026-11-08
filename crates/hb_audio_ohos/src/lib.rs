//! OHAudio low-latency playback for HarmonyOS (OpenHarmony / HarmonyOS NEXT).
//! 契约：docs/architecture.md §关键设计决策 3；docs/ffi.md 线程分区。
//!
//! Same pull model as `hb_audio_win` / `hb_audio_android`: [`open_default_output`]
//! takes an `FnMut(&mut [f32])` that fills one renderer callback buffer, and the
//! backend pre-zeroes it so a short pull degrades to silence instead of garbage.
//! Audio format is fixed at [`hb_core::HB_FORMAT`] (48 kHz / stereo / f32le).
//!
//! # Why hand-written FFI instead of a binding crate
//!
//! HarmonyOS' audio NDK (`<ohaudio/native_audiorenderer.h>` + friends) is a
//! stable C ABI shipped in the SDK sysroot. A binding generator would add
//! bindgen + clang-sys to the build for ~10 functions; declaring them here
//! keeps the OHOS build self-contained (only the SDK/NDK is required) and
//! keeps `unsafe` confined to this crate, exactly like `hb_audio_win` does for
//! WASAPI (AGENTS.md §分工边界).
//!
//! # Thread / RT discipline
//!
//! `on_write_data` runs on OHAudio's real-time callback thread: it only
//! zero-fills the buffer, calls `pull` (which drives `ReceiverRt::mix_into`),
//! and returns — no allocation, locks, syscalls or logging. A supervisor
//! thread opens/starts the stream and parks until [`OutputHandle::drop`]. The
//! renderer error callback (API 20+, see *Recovery* below) runs on an
//! audio-service thread; that thread is exempt from the RT logging rule for
//! exactly one `eprintln!` line, and additionally records the failure into
//! the stream health ([`OutputHandle::last_error`]).
//!
//! # Recovery and health
//!
//! Renderer death (audio service error, device/policy change) is recorded by
//! the error callback into [`OutputHandle::last_error`]; the supervisor then
//! rebuilds **only the renderer** (stream builder + `OH_AudioRenderer`) with
//! a 1 s → 2 s → 4 s → 5 s backoff that is interruptible by stop and resets
//! on a successful reopen — the same schedule as `hb_audio_win`. The user
//! `pull` closure, which owns the mixer state (`ReceiverRt`), is never
//! dropped or recreated by the worker: it lives in the shared stream state
//! and outlives every renderer. [`OutputHandle::restarts`] counts successful
//! rebuilds; a supervisor that still ends ([`OutputHandle::is_finished`])
//! means even self-heal gave up and the watchdog layer (hb_bridge) must
//! re-open from the parking slot.
//!
//! `OH_AudioStreamBuilder_SetRendererErrorCallback` is an API 20+ symbol;
//! this crate's minimum supported HarmonyOS API level is therefore 20.
//!
//! # Wait bounds (docs/ffi.md: all platform waits must have an upper limit)
//!
//! - ready wait in [`open_default_output`]: 5 s (`OUTPUT_READY_TIMEOUT`);
//!   on timeout the caller gets an error and the detached supervisor exits
//!   on its own under its stop flag;
//! - supervisor join in [`OutputHandle::drop`]: 500 ms
//!   (`WORKER_JOIN_TIMEOUT`, same as `hb_audio_win`); when the bound elapses
//!   the supervisor is detached and finishes by itself;
//! - rebuild backoff ≤ 5 s, slept in 50 ms stop-interruptible slices;
//! - teardown calls (`OH_AudioRenderer_Stop` / `Release`,
//!   `OH_AudioStreamBuilder_Destroy`) are the only potentially slow backend
//!   waits; they run on the supervisor and are covered by the drop join
//!   bound.
//!
//! # Platform scope
//!
//! The OHAudio backend exists only on `target_env = "ohos"`. Other targets
//! (workspace builds on Windows/Android) compile the same API surface as
//! stubs returning [`AudioError::Backend`], so the workspace stays buildable
//! everywhere and `hb_bridge` needs no extra cfg gates.

#[cfg(target_env = "ohos")]
mod ohaudio_backend;

use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::mpsc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

/// How long [`open_default_output`] waits for the OHAudio renderer to start
/// (docs/ffi.md wait bounds: a wedged audio service must surface as an error,
/// not as a frozen caller).
#[cfg(target_env = "ohos")]
const OUTPUT_READY_TIMEOUT: Duration = Duration::from_secs(5);

/// Upper bound on the supervisor join performed by the handle drops (same as
/// `hb_audio_win`'s `WORKER_JOIN_TIMEOUT`). A supervisor stuck inside an
/// OHAudio call must not freeze the caller's stop path; when the bound
/// elapses the thread is detached and exits on its own under its stop flag.
const WORKER_JOIN_TIMEOUT: Duration = Duration::from_millis(500);

/// 流健康度：由流线程/错误回调写、上层 watchdog 读（读写分离）。
///
/// 与 `hb_audio_win` 的 `worker::StreamHealth` 对称，hb_bridge 统一消费。
#[derive(Debug, Default)]
pub(crate) struct StreamHealth {
    restarts: AtomicU32,
    last_error: Mutex<Option<String>>,
}

impl StreamHealth {
    #[cfg_attr(not(target_env = "ohos"), allow(dead_code))]
    fn note_restart(&self) {
        self.restarts.fetch_add(1, Ordering::Relaxed);
    }

    #[cfg_attr(not(target_env = "ohos"), allow(dead_code))]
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

/// Join a supervisor thread without letting a wedged OHAudio call block the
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

/// Stop-interruptible sleep used by the rebuild backoff: returns `true` as
/// soon as the stop flag was observed. Only the OHOS backend calls it; it
/// lives here so its determinism test can run on every target.
#[cfg_attr(not(target_env = "ohos"), allow(dead_code))]
fn sleep_unless_stopped(stop: &AtomicBool, d: Duration) -> bool {
    let step = Duration::from_millis(50);
    let mut left = d;
    while !left.is_zero() {
        if stop.load(Ordering::Relaxed) {
            return true;
        }
        let s = left.min(step);
        std::thread::sleep(s);
        left = left.saturating_sub(s);
    }
    stop.load(Ordering::Relaxed)
}

/// Errors surfaced by this crate (same shape as hb_audio_win/hb_audio_android).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AudioError {
    /// No output device / audio service available.
    NoDevice(String),
    /// OHAudio failure during setup or streaming (error text included).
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
            AudioError::Backend(e) => write!(f, "OHAudio backend error: {e}"),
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
    /// holds it means even the self-heal loop gave up (the reasons it saw
    /// are in [`Self::last_error`]). The watchdog layer (hb_bridge) re-opens
    /// from the parking slot when it sees this.
    pub fn is_finished(&self) -> bool {
        self.join.as_ref().is_none_or(JoinHandle::is_finished)
    }

    /// Number of renderer rebuilds after underlying-stream failures.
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
/// per renderer callback. `FnMut` so hosts can drive
/// `ReceiverRt::mix_into(&mut self, …)` without locking on the RT thread.
#[cfg(target_env = "ohos")]
pub(crate) type PullCallback = dyn FnMut(&mut [f32]) + Send;

#[cfg(target_env = "ohos")]
pub(crate) struct PlaybackJob {
    pub(crate) pull: Box<PullCallback>,
    pub(crate) stop: Arc<AtomicBool>,
    /// Reports readiness: the supervisor's `Thread` handle once the stream is
    /// playing, or the failure text. The opener needs the handle so `drop`
    /// can unpark the supervisor out of its park loop.
    pub(crate) ready_tx: std::sync::mpsc::SyncSender<Result<thread::Thread, String>>,
    /// Stream health shared with the returned [`OutputHandle`]; the error
    /// callback and the self-heal loop record failures/rebuilds here.
    pub(crate) health: Arc<StreamHealth>,
}

#[cfg(target_env = "ohos")]
impl PlaybackJob {
    pub(crate) fn run(self) {
        ohaudio_backend::run(self);
    }
}

/// Open the default output device and start pulling through `pull`.
///
/// Blocks until the stream is created and started (or fails) with a bounded
/// wait ([`OUTPUT_READY_TIMEOUT`]), so a caller that gets `Ok` can assume
/// audio is flowing. The returned handle stops and joins the backend on
/// drop; stream health (rebuilds / last error) stays readable for the
/// session's lifetime.
pub fn open_default_output(
    pull: impl FnMut(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    #[cfg(not(target_env = "ohos"))]
    {
        let _ = pull;
        Err(AudioError::Backend(
            "OHAudio playback is only available on HarmonyOS targets".to_owned(),
        ))
    }
    #[cfg(target_env = "ohos")]
    {
        let stop = Arc::new(AtomicBool::new(false));
        let health = Arc::new(StreamHealth::default());
        let (ready_tx, ready_rx) = mpsc::sync_channel(1);
        let stop_for_job = Arc::clone(&stop);
        let health_for_job = Arc::clone(&health);
        let join = thread::Builder::new()
            .name("hb-ohos-audio".into())
            .spawn(move || {
                let job = PlaybackJob {
                    pull: Box::new(pull),
                    stop: stop_for_job,
                    ready_tx,
                    health: health_for_job,
                };
                job.run();
            })
            .map_err(|e| AudioError::Backend(format!("spawn audio thread: {e}")))?;
        let wake = {
            // The supervisor publishes its Thread handle when the stream is
            // playing, so `drop` can unpark it out of the park loop.
            match ready_rx.recv_timeout(OUTPUT_READY_TIMEOUT) {
                Ok(Ok(thread)) => thread,
                Ok(Err(e)) => {
                    // Setup failed fast: the worker already sent its verdict
                    // and is exiting, so this join is bounded by construction.
                    join_worker_bounded(join);
                    return Err(AudioError::Backend(e));
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    // Supervisor wedged inside an OHAudio call: tell it to
                    // stop and detach; it exits when the current call
                    // returns (docs/ffi.md wait bounds).
                    stop.store(true, Ordering::Release);
                    join_worker_bounded(join);
                    return Err(AudioError::Backend(format!(
                        "OHAudio stream did not start within {} ms",
                        OUTPUT_READY_TIMEOUT.as_millis()
                    )));
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    join_worker_bounded(join);
                    return Err(AudioError::Backend(
                        "audio worker died during setup".to_owned(),
                    ));
                }
            }
        };
        Ok(OutputHandle {
            stop,
            wake,
            join: Some(join),
            health,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Non-OHOS builds must fail cleanly (never panic) so the workspace gate
    /// stays green on Windows/Android and the Flutter bridge can surface a
    /// readable error if someone runs a HarmonyOS build on the wrong device.
    #[test]
    #[cfg(not(target_env = "ohos"))]
    fn non_ohos_open_reports_backend_error() {
        let err = open_default_output(|out| out.fill(0.0)).unwrap_err();
        match err {
            AudioError::Backend(msg) => assert!(msg.contains("HarmonyOS")),
            other => panic!("unexpected error: {other:?}"),
        }
    }

    #[test]
    fn error_display_names_the_backend() {
        assert!(
            AudioError::Backend("boom".into())
                .to_string()
                .contains("OHAudio")
        );
        assert!(
            AudioError::NoDevice("none".into())
                .to_string()
                .contains("audio device")
        );
    }

    /// Stream health round trip: same shape as hb_audio_win's test, so the
    /// hb_bridge watchdog can consume all three backends uniformly.
    #[test]
    fn stream_health_read_write_round_trip() {
        let health = StreamHealth::default();
        assert_eq!(health.restarts(), 0);
        assert_eq!(health.last_error(), None);
        health.note_restart();
        health.note_restart();
        health.note_error("renderer error 3".to_owned());
        assert_eq!(health.restarts(), 2);
        assert_eq!(health.last_error().as_deref(), Some("renderer error 3"));
    }

    /// Deterministic: the stop flag short-circuits the sleep, so no test
    /// ever waits out the full duration.
    #[test]
    fn sleep_unless_stopped_returns_early_on_stop() {
        let stop = AtomicBool::new(false);
        // Not stopped: sleeps out the full (tiny) duration, reports false.
        assert!(!sleep_unless_stopped(&stop, Duration::from_millis(1)));
        stop.store(true, Ordering::Relaxed);
        // Stop flag short-circuits the remaining time.
        assert!(sleep_unless_stopped(&stop, Duration::from_millis(60_000)));
    }
}
