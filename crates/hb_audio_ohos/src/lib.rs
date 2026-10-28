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
//! thread opens/starts the stream and parks until [`OutputHandle::drop`].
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
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::{self, JoinHandle};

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
/// the supervisor thread.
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
}

#[cfg(target_env = "ohos")]
impl PlaybackJob {
    pub(crate) fn run(self) {
        ohaudio_backend::run(self);
    }
}

/// Open the default output device and start pulling through `pull`.
///
/// Blocks until the stream is created and started (or fails), so a caller
/// that gets `Ok` can assume audio is flowing. The returned handle stops and
/// joins the backend on drop.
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
        let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel(1);
        let stop_for_job = Arc::clone(&stop);
        let join = thread::Builder::new()
            .name("hb-ohos-audio".into())
            .spawn(move || {
                let job = PlaybackJob {
                    pull: Box::new(pull),
                    stop: stop_for_job,
                    ready_tx,
                };
                job.run();
            })
            .map_err(|e| AudioError::Backend(format!("spawn audio thread: {e}")))?;
        let wake = {
            // The supervisor publishes its Thread handle when the stream is
            // playing, so `drop` can unpark it out of the park loop.
            match ready_rx.recv_timeout(std::time::Duration::from_secs(5)) {
                Ok(Ok(thread)) => thread,
                Ok(Err(e)) => {
                    let _ = join.join();
                    return Err(AudioError::Backend(e));
                }
                Err(_) => {
                    stop.store(true, Ordering::Release);
                    let _ = join.join();
                    return Err(AudioError::Backend(
                        "OHAudio stream did not start within 5 s".to_owned(),
                    ));
                }
            }
        };
        Ok(OutputHandle {
            stop,
            wake,
            join: Some(join),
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
}
