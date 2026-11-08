//! WASAPI loopback capture and shared-mode playback (Windows).
//! 契约：docs/architecture.md §关键设计决策 3；docs/ffi.md 线程分区。
//!
//! Audio format is fixed at [`hb_core::HB_FORMAT`] (48 kHz / stereo /
//! f32le interleaved) end to end. Capture converts the device mix format
//! in-crate (see `convert.rs`); playback relies on WASAPI autoconvert for
//! devices whose mix format is not 48 kHz.
//!
//! Thread / RT discipline:
//! - each stream runs on its own dedicated worker thread;
//! - the RT rules (no allocations, no locks, no logging) apply to the
//!   **steady-state callback path only** — i.e. while the stream is alive and
//!   healthy. Once the stream has died (device removed, driver reset, stream
//!   invalidated) the worker is exempt: it may allocate and lock to report
//!   the error, sleep out a backoff and rebuild the WASAPI stream;
//! - the steady-state path performs only the syscalls inherent to
//!   event-driven WASAPI (event wait, GetBuffer/ReleaseBuffer) plus a
//!   monotonic clock read on capture-silence timeouts — no allocations, no
//!   locks, no logging per wakeup; every buffer is preallocated at setup;
//! - `on_pcm` / `pull` run on that worker thread and are the RT boundary:
//!   they must be allocation-, lock- and panic-free (the capture path passes
//!   timestamps on the process-wide engine clock, the playback path
//!   pre-zeroes the output slice per the `mix_into` pre-clear contract);
//! - dropping the handle sets a stop flag and joins the worker, blocking at
//!   most a couple of engine periods.
//!
//! Logging: never install a `trace`-level logger while streams are running.
//! wasapi 0.26 emits `trace!` on the GetBuffer/ReleaseBuffer path of every
//! single period, which would violate the RT discipline above.
//!
//! Recovery: both stream workers self-heal. On WASAPI failure the worker
//! re-resolves the device (name / current default) and re-opens the stream
//! with a 1s→2s→4s→5s backoff — interruptible by stop, reset by a successful
//! reopen — instead of ending the stream. Only the WASAPI stream objects are
//! rebuilt; the user callback closure (`on_pcm` / `pull`) is never dropped or
//! recreated by the worker (the playback `pull` borrows mixer state owned by
//! hb_bridge). Health (restart count / last error / worker finished) is
//! exposed on the handles. Device switching stays a caller-level operation:
//! drop the handle and re-open (hb_bridge parks the mixer state in between).
//!
//! Non-goals for this layer (v1): no exclusive mode, no resampler quality
//! above linear interpolation.
//!
//! Platform scope: the WASAPI backend exists only on Windows. Other targets
//! (the Android cdylib of `hb_bridge`, today) compile the same API surface as
//! stubs that return [`AudioError::Backend`] — the graph stays single-crate,
//! and a non-Windows caller fails loudly instead of linking COM symbols.

#[cfg(windows)]
mod capture;
#[cfg(windows)]
mod convert;
#[cfg(windows)]
mod playback;
pub mod wifi_tuning;
#[cfg(windows)]
mod worker;

#[cfg(not(windows))]
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(windows)]
use std::sync::{Arc, mpsc};
use std::thread::JoinHandle;
#[cfg(windows)]
use std::time::Duration;

/// How long [`start_loopback_capture`] waits for its worker to finish device
/// setup. WASAPI init on a wedged endpoint (virtual/aggregate devices whose
/// backing render stream is being reconfigured) can block indefinitely; an
/// unbounded wait there would freeze the caller's stop path forever.
#[cfg(windows)]
const CAPTURE_READY_TIMEOUT: Duration = Duration::from_secs(5);

/// Upper bound on the worker join performed by the handle drops. A worker
/// stuck inside a WASAPI call must not freeze the UI's stop button; when the
/// bound elapses the thread is detached and finishes on its own.
#[cfg(windows)]
const WORKER_JOIN_TIMEOUT: Duration = Duration::from_millis(500);

/// Errors surfaced by this crate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AudioError {
    /// Default device missing or named device not found.
    NoDevice(String),
    /// WASAPI/backend failure during setup or streaming (error text included).
    Backend(String),
    /// Device mix format outside this layer's conversion range. Only f32-32
    /// and s16-16 input samples are supported, 8..=192 kHz, 1..=64 channels.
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
            AudioError::Backend(e) => write!(f, "WASAPI backend error: {e}"),
            AudioError::UnsupportedFormat {
                channels,
                sample_rate,
                bits,
            } => write!(
                f,
                "unsupported device mix format: {channels}ch {sample_rate} Hz {bits}-bit \
                 (supported: f32-32 or s16-16, 8..=192 kHz, 1..=64 ch)"
            ),
        }
    }
}

impl std::error::Error for AudioError {}

/// Join a stream worker without letting a wedged WASAPI call block the
/// caller (the UI's stop button) forever. The reaper thread owns the join;
/// if the bound elapses we simply stop waiting — the worker keeps its stop
/// flag and exits whenever its current syscall returns.
#[cfg(windows)]
fn join_worker_bounded(join: JoinHandle<()>) {
    let (tx, rx) = mpsc::channel();
    let spawned = std::thread::Builder::new()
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

/// Handle for a running loopback capture. Dropping stops the stream and joins
/// the worker thread (blocks at most ~`WORKER_JOIN_TIMEOUT`).
#[derive(Debug)]
pub struct CaptureHandle {
    stop: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
    /// 采集健康度（重启次数 / 最近错误），供上层 watchdog 与界面读取。
    #[cfg(windows)]
    health: Arc<worker::StreamHealth>,
}

impl CaptureHandle {
    /// 采集线程是否已经结束。
    ///
    /// 正常停止时上层会 drop 本句柄，所以运行期间返回 `true` 只可能是
    /// **意外退出**（设备被拔、驱动崩溃等）。watchdog 据此报警并重建。
    pub fn is_finished(&self) -> bool {
        self.join.as_ref().is_none_or(JoinHandle::is_finished)
    }

    /// 采集线程因底层流失效而自动重建的次数。
    pub fn restarts(&self) -> u32 {
        #[cfg(windows)]
        {
            self.health.restarts()
        }
        #[cfg(not(windows))]
        {
            0
        }
    }

    /// 最近一次采集错误（重建成功也保留，便于事后取证）。
    pub fn last_error(&self) -> Option<String> {
        #[cfg(windows)]
        {
            self.health.last_error()
        }
        #[cfg(not(windows))]
        {
            None
        }
    }
}

impl Drop for CaptureHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(join) = self.join.take() {
            #[cfg(windows)]
            join_worker_bounded(join);
            #[cfg(not(windows))]
            let _ = join.join();
        }
    }
}

/// Handle for a running playback stream. Dropping stops the stream and joins
/// the worker thread (blocks at most ~`WORKER_JOIN_TIMEOUT`).
#[derive(Debug)]
pub struct OutputHandle {
    stop: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
    /// 播放健康度（重启次数 / 最近错误），供上层 watchdog 与界面读取。
    #[cfg(windows)]
    health: Arc<worker::StreamHealth>,
}

impl OutputHandle {
    /// 播放线程是否已经结束。
    ///
    /// 正常停止时上层会 drop 本句柄，所以运行期间返回 `true` 只可能是
    /// **意外退出**（设备被拔、驱动崩溃等）。自愈循环会尽量重建（见
    /// [`Self::restarts`] / [`Self::last_error`]）；线程彻底结束说明连
    /// 自愈也放弃了，watchdog 据此报警并重建。
    pub fn is_finished(&self) -> bool {
        self.join.as_ref().is_none_or(JoinHandle::is_finished)
    }

    /// 播放线程因底层流失效而自动重建的次数。
    pub fn restarts(&self) -> u32 {
        #[cfg(windows)]
        {
            self.health.restarts()
        }
        #[cfg(not(windows))]
        {
            0
        }
    }

    /// 最近一次播放错误（重建成功也保留，便于事后取证）。
    pub fn last_error(&self) -> Option<String> {
        #[cfg(windows)]
        {
            self.health.last_error()
        }
        #[cfg(not(windows))]
        {
            None
        }
    }
}

impl Drop for OutputHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(join) = self.join.take() {
            #[cfg(windows)]
            join_worker_bounded(join);
            #[cfg(not(windows))]
            let _ = join.join();
        }
    }
}

/// Duration of `frames` at the HB sample rate, rounded to ns. A single frame
/// (20833.33… ns) is not an integral ns count; the rounding is absorbed by
/// the capture silence pacing, which tracks the real clock.
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) fn frame_dur_ns(frames: usize) -> u64 {
    (frames as f64 * 1e9 / f64::from(hb_core::types::HB_FORMAT.sample_rate)).round() as u64
}

/// Start loopback capture of a render device (the whole system mix).
///
/// `device = None` uses the default render device; `Some(name)` matches a
/// friendly name exactly (as returned by [`list_capture_devices`]). Audio is
/// delivered as interleaved 48 kHz stereo f32 regardless of the device mix
/// format; non-matching mix formats pass through an in-crate converter
/// (linear-interpolation resampling for non-48 kHz rates).
///
/// `on_pcm(samples, ts_ns)` runs on the dedicated capture thread:
/// `samples` is valid only for the call, `ts_ns` is a monotonic timestamp
/// (ns) of the chunk's capture time on the process-wide engine clock
/// ([`hb_core::engine::now_ns`], same QPC base as the WASAPI stamps it is
/// extrapolated from). While the device plays silence, the loopback stream
/// produces no data; this layer then synthesizes silence chunks with
/// extrapolated timestamps so the stream stays continuous from t0.
#[cfg(windows)]
pub fn start_loopback_capture(
    device: Option<&str>,
    on_pcm: impl FnMut(&[f32], u64) + Send + 'static,
) -> Result<CaptureHandle, AudioError> {
    let (ready_tx, ready_rx) = mpsc::channel();
    let stop = Arc::new(AtomicBool::new(false));
    let health = Arc::new(worker::StreamHealth::default());
    let job = capture::CaptureJob {
        device: device.map(str::to_owned),
        on_pcm: Box::new(on_pcm),
        stop: Arc::clone(&stop),
        ready: ready_tx,
        health: Arc::clone(&health),
    };
    let join = std::thread::Builder::new()
        .name("hb-audio-capture".to_owned())
        .spawn(move || capture::run(job))
        .map_err(|e| AudioError::Backend(format!("spawn capture thread: {e}")))?;
    let outcome = match ready_rx.recv_timeout(CAPTURE_READY_TIMEOUT) {
        Ok(outcome) => outcome,
        Err(mpsc::RecvTimeoutError::Timeout) => {
            // Worker is wedged in device setup (endpoint reconfiguring,
            // virtual device, driver hang). Tell it to stop and detach: it
            // will exit as soon as setup returns. Blocking here used to
            // freeze the caller's stop path indefinitely.
            stop.store(true, Ordering::Relaxed);
            return Err(AudioError::Backend(format!(
                "capture device did not start within {} ms",
                CAPTURE_READY_TIMEOUT.as_millis()
            )));
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => Err(AudioError::Backend(
            "capture worker died during setup".to_owned(),
        )),
    };
    match outcome {
        Ok(()) => Ok(CaptureHandle {
            stop,
            join: Some(join),
            health,
        }),
        Err(e) => {
            // Setup failed fast: the worker has already sent its verdict and
            // is exiting, so this join is bounded by construction.
            join_worker_bounded(join);
            Err(e)
        }
    }
}

/// Non-Windows stub: same signature, no backend. The Android capture path is
/// the future JNI seam (`docs/ffi.md`), not WASAPI.
#[cfg(not(windows))]
pub fn start_loopback_capture(
    _device: Option<&str>,
    _on_pcm: impl FnMut(&[f32], u64) + Send + 'static,
) -> Result<CaptureHandle, AudioError> {
    Err(AudioError::Backend(
        "WASAPI loopback capture is Windows-only".to_owned(),
    ))
}

/// Open the default output device for shared-mode playback at HB_FORMAT.
///
/// Prefers an `IAudioClient3` shared stream at the engine's minimum period
/// (lowest latency); falls back to the engine's default period with automatic
/// format conversion when the small-period init is rejected (e.g. non-48 kHz
/// mix format devices).
///
/// `pull(out)` runs on the dedicated playback thread once per engine period
/// with the free space (in interleaved f32 samples, `frames * 2`). It takes
/// `FnMut` so the host can call `ReceiverEngine::mix_into(&mut self, …)`
/// lock-free per docs/ffi.md's thread-partition contract. The slice is
/// pre-zeroed; whatever `pull` does not overwrite plays as silence, so a
/// non-filling pull degrades to silence rather than garbage.
#[cfg(windows)]
pub fn open_default_output(
    pull: impl FnMut(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    open_output(None, pull)
}

/// Open a named render endpoint (friendly name from [`list_render_devices`]).
/// `None` behaves exactly like [`open_default_output`]. An unknown or
/// unplugged name is an error (`NoDevice`) rather than a silent fallback to
/// the default device: the UI already picked that name.
#[cfg(windows)]
pub fn open_named_output(
    device: &str,
    pull: impl FnMut(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    open_output(Some(device.to_owned()), pull)
}

#[cfg(windows)]
fn open_output(
    device: Option<String>,
    pull: impl FnMut(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    let (ready_tx, ready_rx) = mpsc::channel();
    let stop = Arc::new(AtomicBool::new(false));
    let health = Arc::new(worker::StreamHealth::default());
    let job = playback::PlaybackJob {
        pull: Box::new(pull),
        stop: Arc::clone(&stop),
        ready: ready_tx,
        device,
        health: Arc::clone(&health),
    };
    let join = std::thread::Builder::new()
        .name("hb-audio-playback".to_owned())
        .spawn(move || playback::run(job))
        .map_err(|e| AudioError::Backend(format!("spawn playback thread: {e}")))?;
    // Same bounded wait as capture: a wedged render endpoint must surface as
    // an error, not as a frozen caller (device switch while running).
    let outcome = match ready_rx.recv_timeout(CAPTURE_READY_TIMEOUT) {
        Ok(outcome) => outcome,
        Err(mpsc::RecvTimeoutError::Timeout) => {
            stop.store(true, Ordering::Relaxed);
            return Err(AudioError::Backend(format!(
                "playback device did not start within {} ms",
                CAPTURE_READY_TIMEOUT.as_millis()
            )));
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => Err(AudioError::Backend(
            "playback worker died during setup".to_owned(),
        )),
    };
    match outcome {
        Ok(()) => Ok(OutputHandle {
            stop,
            join: Some(join),
            health,
        }),
        Err(e) => {
            join_worker_bounded(join);
            Err(e)
        }
    }
}

/// Non-Windows stub: same signature, no backend.
#[cfg(not(windows))]
pub fn open_default_output(
    _pull: impl FnMut(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    Err(AudioError::Backend(
        "WASAPI playback is Windows-only".to_owned(),
    ))
}

/// Non-Windows stub: named output is Windows-only.
#[cfg(not(windows))]
pub fn open_named_output(
    _device: &str,
    _pull: impl FnMut(&mut [f32]) + Send + 'static,
) -> Result<OutputHandle, AudioError> {
    Err(AudioError::Backend(
        "WASAPI playback is Windows-only".to_owned(),
    ))
}

/// Bounded wait for the enumeration worker. Device enumeration is a couple of
/// COM calls; if it takes longer the endpoint stack is wedged and the caller
/// (a UI device picker) must not hang forever — report a timeout and leave
/// the detached worker to finish on its own.
#[cfg(windows)]
const ENUM_TIMEOUT: Duration = Duration::from_secs(2);

/// List friendly names of active render devices (loopback-capturable sinks).
///
/// Enumeration runs on a short-lived thread so the caller's COM apartment
/// state (STA UI threads) is never touched. Returns names in endpoint order;
/// duplicates are possible and passed through as-is. Bounded wait: a wedged
/// endpoint stack surfaces as an error instead of hanging the caller.
#[cfg(windows)]
pub fn list_capture_devices() -> Result<Vec<String>, AudioError> {
    let (tx, rx) = mpsc::channel();
    std::thread::Builder::new()
        .name("hb-audio-enum".to_owned())
        .spawn(move || {
            // COM init/deinit stays on this short-lived thread (guard drop
            // balances the successful CoInitializeEx before thread exit).
            let res = worker::ComMta::new().and_then(|_com| enumerate_render_names());
            let _ = tx.send(res);
        })
        .map_err(|e| AudioError::Backend(format!("spawn enum thread: {e}")))?;
    match rx.recv_timeout(ENUM_TIMEOUT) {
        Ok(res) => res,
        Err(mpsc::RecvTimeoutError::Timeout) => Err(AudioError::Backend(
            "device enumeration timed out".to_owned(),
        )),
        Err(mpsc::RecvTimeoutError::Disconnected) => {
            Err(AudioError::Backend("enum worker died".to_owned()))
        }
    }
}

#[cfg(not(windows))]
pub fn list_capture_devices() -> Result<Vec<String>, AudioError> {
    Err(AudioError::Backend(
        "WASAPI device enumeration is Windows-only".to_owned(),
    ))
}

#[cfg(windows)]
fn enumerate_render_names() -> Result<Vec<String>, AudioError> {
    // COM 初始化由枚举线程入口的 ComMta guard 负责，这里只做枚举。
    let enumerator = wasapi::DeviceEnumerator::new()
        .map_err(|e| AudioError::Backend(format!("device enumerator: {e}")))?;
    let collection = enumerator
        .get_device_collection(&wasapi::Direction::Render)
        .map_err(|e| AudioError::Backend(format!("render device collection: {e}")))?;
    let count = collection
        .get_nbr_devices()
        .map_err(|e| AudioError::Backend(format!("device count: {e}")))?;
    let mut names = Vec::with_capacity(count as usize);
    for i in 0..count {
        let device = collection
            .get_device_at_index(i)
            .map_err(|e| AudioError::Backend(format!("device {i}: {e}")))?;
        let name = device
            .get_friendlyname()
            .map_err(|e| AudioError::Backend(format!("device {i} name: {e}")))?;
        names.push(name);
    }
    Ok(names)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_dur_ns_matches_reference_values() {
        // 10 ms engine period and the single-frame quantum.
        assert_eq!(frame_dur_ns(480), 10_000_000);
        assert_eq!(frame_dur_ns(1), 20_833);
        assert_eq!(frame_dur_ns(0), 0);
    }

    #[test]
    fn list_capture_devices_returns_without_panic() {
        // Live-device enumeration: result depends on the machine, so only the
        // error channel and shape are asserted. Full audio behavior is covered
        // by docs/manual-test-checklist.md.
        match list_capture_devices() {
            Ok(names) => names.iter().for_each(|n| assert!(!n.is_empty())),
            Err(e) => panic!("device enumeration failed on a Windows box with audio: {e}"),
        }
    }

    /// Opt-in smoke on a live machine: open the default output with a sine
    /// generator and loopback-capture it. Asserts callbacks fire, chunks are
    /// well-formed, timestamps never go backwards and drop() stops cleanly.
    /// Run: `cargo test -p hb_audio_win -- --ignored --nocapture live_loopback_smoke`
    #[test]
    #[ignore = "needs a live default render device; run with --ignored"]
    fn live_loopback_smoke() {
        use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
        use std::time::Duration;

        let chunks = Arc::new(AtomicUsize::new(0));
        let samples = Arc::new(AtomicUsize::new(0));
        let last_ts = Arc::new(AtomicU64::new(0));
        let bad = Arc::new(AtomicBool::new(false));
        let (c, s, l, b) = (
            Arc::clone(&chunks),
            Arc::clone(&samples),
            Arc::clone(&last_ts),
            Arc::clone(&bad),
        );
        let capture = start_loopback_capture(None, move |pcm, ts| {
            c.fetch_add(1, Ordering::Relaxed);
            s.fetch_add(pcm.len(), Ordering::Relaxed);
            if pcm.is_empty() || pcm.len() % 2 != 0 {
                b.store(true, Ordering::Relaxed);
            }
            if ts < l.swap(ts, Ordering::Relaxed) {
                b.store(true, Ordering::Relaxed);
            }
        })
        .expect("loopback capture on a machine with a default render device");
        // Stateless square wave — any non-silent stream keeps the loopback
        // delivering packets.
        let output = open_default_output(|out| {
            for (i, v) in out.iter_mut().enumerate() {
                *v = if i % 2 == 0 { 0.2 } else { -0.2 };
            }
        })
        .expect("default output playback");
        std::thread::sleep(Duration::from_millis(1_500));
        drop(output);
        drop(capture);
        let n_chunks = chunks.load(Ordering::Relaxed);
        println!(
            "live_loopback_smoke: {n_chunks} chunks, {} samples, bad={}",
            samples.load(Ordering::Relaxed),
            bad.load(Ordering::Relaxed)
        );
        assert!(n_chunks > 0, "no capture callbacks within 1.5 s");
        assert!(
            !bad.load(Ordering::Relaxed),
            "malformed chunk or ts regression"
        );
    }
}
