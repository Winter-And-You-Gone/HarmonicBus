//! HarmonyOS platform-supplied PCM seam (`cfg(target_env = "ohos")` only):
//! a registry of the live sender session plus `napi_value`-free C exports the
//! ArkTS capture host calls directly (docs/ffi.md「HarmonyOS NAPI」— audio
//! never crosses the Dart layer: it goes ArkTS AVScreenCapture / AudioCapturer
//! → NAPI → SPSC ring → sender thread).
//!
//! # Why a plain C ABI instead of ArkTS `napi_module`
//!
//! The ArkTS side (entry/src/main/cpp) owns the N-API module registration: it
//! is the only place that knows the module name and `napi_property_descriptor`
//! table, and the OHOS build already compiles a small C++ shim there. This
//! crate exposes the same four operations the Android JNI seam does, in plain
//! `extern "C"`, so the shim is a ~30-line forwarder and this crate stays
//! free of N-API headers (no extra dependency, no build-script fragility).
//!
//! Contract with the ArkTS host (`entry/src/main/ets/capture/*`):
//! - `hb_ohos_attach_feed()` moves the session's feed-side ring producer out
//!   and returns an owning pointer (0 = no active session / already attached);
//! - `hb_ohos_push_pcm(handle, samples, frames, ts_ns)` is the capture-thread
//!   RT path: no locks, no allocation — the only synchronisation is rtrb's
//!   SPSC atomics (docs/ffi.md RT rules). Safe after the session stopped (the
//!   ring partner disconnects and pushes become no-ops);
//! - `hb_ohos_detach_feed(handle)` takes ownership back. MUST be called
//!   exactly once, after the capture reader thread has stopped;
//! - `hb_ohos_sender_active()` mirrors the session running flag;
//!   `hb_ohos_request_stop_session()` runs the full stop path (bye + worker
//!   teardown + registry clear) and is idempotent.

use std::ptr;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, OnceLock, Weak};

use super::pcm_ring::PcmRingTx;
use super::sender::SenderCore;

/// The registered session (weak: Dart/ArkTS owns the real lifetime; a
/// stopped or dropped session must never be kept alive by the seam).
static SESSION: OnceLock<Mutex<Option<Weak<SenderCore>>>> = OnceLock::new();

fn registry() -> &'static Mutex<Option<Weak<SenderCore>>> {
    SESSION.get_or_init(|| Mutex::new(None))
}

fn registered_core() -> Option<Arc<SenderCore>> {
    let slot = registry().lock().unwrap();
    slot.as_ref().and_then(Weak::upgrade)
}

/// Called by `api::SenderSession::start` on HarmonyOS: expose this session to
/// the ArkTS capture host.
pub(crate) fn register(core: &Arc<SenderCore>) {
    *registry().lock().unwrap() = Some(Arc::downgrade(core));
}

/// Called from `SenderCore::stop` (Drop implies stop, so both teardown paths
/// land here): clear the entry iff it points at this core.
pub(crate) fn unregister_if(core: &SenderCore) {
    let mut slot = registry().lock().unwrap();
    let same = slot
        .as_ref()
        .and_then(Weak::upgrade)
        .is_some_and(|c| Arc::as_ptr(&c) == ptr::from_ref(core));
    if same {
        *slot = None;
    }
}

/// 1 = a sender session is running; polled by the ArkTS capture coordinator
/// (non-RT).
#[unsafe(no_mangle)]
pub extern "C" fn hb_ohos_sender_active() -> i32 {
    registered_core().is_some_and(|core| core.shared().running.load(Ordering::SeqCst)) as i32
}

/// Take the feed-side ring producer out of the session as an owning handle.
/// Not an RT call (capture start path, before the reader thread exists).
#[unsafe(no_mangle)]
pub extern "C" fn hb_ohos_attach_feed() -> *mut PcmRingTx {
    let Some(core) = registered_core() else {
        return ptr::null_mut();
    };
    let Some(tx) = core.feed_handle().lock().unwrap().take() else {
        return ptr::null_mut();
    };
    Box::into_raw(Box::new(tx))
}

/// RT path from the capture reader thread. `samples` points at `frames × 2`
/// interleaved f32 samples at 48 kHz; `ts_ns` is the host monotonic clock at
/// capture time. Returns 1 on success, 0 when there is no handle, the
/// timestamp is negative, or the chunk was dropped (ring full — counted in
/// `pcm_drops`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_ohos_push_pcm(
    handle: *mut PcmRingTx,
    samples: *const f32,
    frames: u32,
    ts_ns: i64,
) -> i32 {
    if handle.is_null() || samples.is_null() || ts_ns < 0 {
        return 0;
    }
    let len = frames as usize * 2;
    // SAFETY: the ArkTS capture host guarantees `samples` holds `frames × 2`
    // valid f32 samples for the duration of this call (it owns the buffer).
    let slice = unsafe { std::slice::from_raw_parts(samples, len) };
    // SAFETY: handle came from `attach_feed` (Box::into_raw); the host
    // guarantees exactly one detach, strictly after the reader thread that
    // can call this function has stopped.
    let tx = unsafe { &mut *handle };
    i32::from(tx.push(slice, ts_ns as u64))
}

/// Reclaim the ring producer (capture teardown, non-RT). Exactly-once
/// contract, see module docs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_ohos_detach_feed(handle: *mut PcmRingTx) {
    if handle.is_null() {
        return;
    }
    // SAFETY: the one matching attach_feed; the ring partner (consumer half)
    // may already be gone after a session stop — a disconnected producer
    // drops safely (rtrb halves are lifetime-independent).
    drop(unsafe { Box::from_raw(handle) });
}

/// Full stop path (bye flushed + worker teardown + registry clear). Idempotent;
/// non-RT (coordinator thread).
#[unsafe(no_mangle)]
pub extern "C" fn hb_ohos_request_stop_session() {
    // Release the registry lock before stop(): stop() itself unregisters
    // (unregister_if re-locks; std Mutex is not reentrant).
    if let Some(core) = registered_core() {
        core.stop();
    }
}
