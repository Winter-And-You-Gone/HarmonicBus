//! Android platform-supplied PCM seam (`cfg(target_os = "android")` only):
//! a registry of the live sender session plus JNI exports the Kotlin capture
//! host calls directly (docs/ffi.md「Android JNI」— audio never crosses Dart,
//! it goes Kotlin AudioRecord → JNI → SPSC ring → sender thread).
//!
//! Contract with the Kotlin side (app/android .../capture/CaptureBridge.kt):
//! - `nativeAttachFeed` moves the session's feed-side ring producer out and returns
//!   an owning raw handle (0 = no active session / already attached);
//! - `nativePushPcm` is the capture-thread RT path: no locks, no allocation — the
//!   only synchronisation is rtrb's SPSC atomics (docs/ffi.md RT rules). It
//!   stays safe after the session stopped (the ring partner disconnects and
//!   pushes become no-ops);
//! - `nativeDetachFeed` takes the ownership back. MUST be called exactly once,
//!   after the capture reader thread has been joined (the Kotlin coordinator
//!   owns that ordering; double detach would be a double free);
//! - `nativeSenderActive` mirrors the session running flag for the Kotlin
//!   authorization state machine; `nativeRequestStopSession` runs the full stop
//!   path (bye + worker teardown + registry clear) and is idempotent.
//!
//! Handles live only inside the Kotlin coordinator (never on its RT reader
//! thread), so attach/detach ordering rules are enforceable there and unit
//! tested Kotlin-side.

use std::ptr;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, OnceLock, Weak};

use jni::JNIEnv;
use jni::objects::{JClass, JFloatArray, ReleaseMode};
use jni::sys::{jboolean, jlong};

use super::pcm_ring::PcmRingTx;
use super::sender::SenderCore;

/// The registered session (weak: Dart owns the real lifetime; a stopped or
/// dropped session must never be kept alive by the seam).
static SESSION: OnceLock<Mutex<Option<Weak<SenderCore>>>> = OnceLock::new();

fn registry() -> &'static Mutex<Option<Weak<SenderCore>>> {
    SESSION.get_or_init(|| Mutex::new(None))
}

fn registered_core() -> Option<Arc<SenderCore>> {
    let slot = registry().lock().unwrap();
    slot.as_ref().and_then(Weak::upgrade)
}

/// Called by `api::SenderSession::start` on Android: expose this session to
/// the Kotlin capture host. A later start replaces the entry; the previous
/// core stays reachable for the Dart-side stop and unregisters itself.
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

/// Kotlin `CaptureBridge.nativeSenderActive()` — the authorization state
/// machine's session probe (polled, non-RT).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Java_dev_harmonicbus_harmonic_1bus_capture_CaptureBridge_nativeSenderActive(
    _env: JNIEnv,
    _class: JClass,
) -> jboolean {
    registered_core().is_some_and(|core| core.shared().running.load(Ordering::SeqCst)) as jboolean
}

/// Kotlin `CaptureBridge.nativeAttachFeed()` — take the feed-side ring producer out
/// of the session and hand it to Kotlin as an owning handle. Not an RT call
/// (capture start path, before the reader thread exists).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Java_dev_harmonicbus_harmonic_1bus_capture_CaptureBridge_nativeAttachFeed(
    _env: JNIEnv,
    _class: JClass,
) -> jlong {
    let Some(core) = registered_core() else {
        return 0;
    };
    // The registry lock is already released here; the feed mutex only guards
    // the one-time take-out (second attach gets None → 0).
    let Some(tx) = core.feed_handle().lock().unwrap().take() else {
        return 0;
    };
    Box::into_raw(Box::new(tx)) as jlong
}

/// Kotlin `CaptureBridge.nativePushPcm(handle, samples, tsNs)` — RT path from the
/// AudioRecord reader thread. `samples` is interleaved stereo f32 at 48 kHz;
/// `tsNs` is the host monotonic clock (CLOCK_BOOTTIME domain) at capture
/// time. Returns false when there is no handle, the timestamp is negative,
/// or the chunk was dropped (ring full / malformed — counted in pcm_drops).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Java_dev_harmonicbus_harmonic_1bus_capture_CaptureBridge_nativePushPcm(
    mut env: JNIEnv,
    _class: JClass,
    handle: jlong,
    samples: JFloatArray,
    ts_ns: jlong,
) -> jboolean {
    if handle == 0 || ts_ns < 0 {
        return 0;
    }
    // GetPrimitiveArrayCritical: no guaranteed copy, no allocation on the
    // capture thread; the guard releases the critical region on drop.
    let Ok(elements) =
        (unsafe { env.get_array_elements_critical(&samples, ReleaseMode::NoCopyBack) })
    else {
        return 0;
    };
    // SAFETY: handle came from `attachFeed` (Box::into_raw); the Kotlin
    // coordinator guarantees exactly one detach, strictly after the reader
    // thread that can call this function has been joined.
    let tx = unsafe { &mut *(handle as *mut PcmRingTx) };
    tx.push(&elements, ts_ns as u64) as jboolean
}

/// Kotlin `CaptureBridge.nativeDetachFeed(handle)` — reclaim the ring producer
/// (capture teardown, non-RT). Exactly-once contract, see module docs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Java_dev_harmonicbus_harmonic_1bus_capture_CaptureBridge_nativeDetachFeed(
    _env: JNIEnv,
    _class: JClass,
    handle: jlong,
) {
    if handle == 0 {
        return;
    }
    // SAFETY: the one matching attachFeed; the ring partner (consumer half)
    // may already be gone after a session stop — a disconnected producer
    // drops safely (rtrb halves are lifetime-independent).
    drop(unsafe { Box::from_raw(handle as *mut PcmRingTx) });
}

/// Kotlin `CaptureBridge.nativeRequestStopSession()` — user-side fallback for
/// consent denied / projection revoked: full stop path (bye flushed + worker
/// teardown + registry clear). Idempotent; non-RT (coordinator thread).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Java_dev_harmonicbus_harmonic_1bus_capture_CaptureBridge_nativeRequestStopSession(
    _env: JNIEnv,
    _class: JClass,
) {
    // Release the registry lock before stop(): stop() itself unregisters
    // (unregister_if re-locks; std Mutex is not reentrant).
    if let Some(core) = registered_core() {
        core.stop();
    }
}
