//! Android-only JNI seam for the receiver keep-alive foreground service
//! (`app/android .../playback/ReceiverBridge.kt`).
//!
//! The Dart side owns the receiver session; Kotlin only needs two probes so
//! it can keep a `mediaPlayback` foreground service + WifiLock alive while a
//! receiver runs in the background:
//! - `nativeReceiverActive` mirrors the session's running flag (polled by
//!   `MainActivity` at the same cadence as the capture probe);
//! - `nativeRequestStopReceiverSession` runs the full stop path (bye + worker
//!   teardown) from the notification's "停止接收" action; idempotent and
//!   non-RT.
//!
//! Same weak-registry discipline as `android_feed.rs`: Dart owns the real
//! lifetime, the seam never keeps a stopped session alive.

use std::ptr;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, OnceLock, Weak};

use jni::JNIEnv;
use jni::objects::JClass;
use jni::sys::jboolean;

use super::receiver::ReceiverCore;

static RECEIVER: OnceLock<Mutex<Option<Weak<ReceiverCore>>>> = OnceLock::new();

fn registry() -> &'static Mutex<Option<Weak<ReceiverCore>>> {
    RECEIVER.get_or_init(|| Mutex::new(None))
}

fn registered_core() -> Option<Arc<ReceiverCore>> {
    registry().lock().unwrap().as_ref().and_then(Weak::upgrade)
}

/// Called by `api::ReceiverSession::start` on Android. A later start
/// replaces the entry; the previous core stays reachable for the Dart-side
/// stop and unregisters itself.
pub(crate) fn register(core: &Arc<ReceiverCore>) {
    *registry().lock().unwrap() = Some(Arc::downgrade(core));
}

/// Called from `ReceiverCore::stop` (Drop implies stop): clear the entry iff
/// it points at this core.
pub(crate) fn unregister_if(core: &ReceiverCore) {
    let mut slot = registry().lock().unwrap();
    let same = slot
        .as_ref()
        .and_then(Weak::upgrade)
        .is_some_and(|c| Arc::as_ptr(&c) == ptr::from_ref(core));
    if same {
        *slot = None;
    }
}

/// Kotlin `ReceiverBridge.nativeReceiverActive()` — the keep-alive service's
/// session probe (polled, non-RT).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Java_dev_harmonicbus_harmonic_1bus_playback_ReceiverBridge_nativeReceiverActive(
    _env: JNIEnv,
    _class: JClass,
) -> jboolean {
    registered_core().is_some_and(|core| core.shared().running.load(Ordering::SeqCst)) as jboolean
}

/// Kotlin `ReceiverBridge.nativeRequestStopReceiverSession()` — notification
/// "停止接收" action: full stop path (bye flushed + worker teardown + registry
/// clear). Idempotent; non-RT.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Java_dev_harmonicbus_harmonic_1bus_playback_ReceiverBridge_nativeRequestStopReceiverSession(
    _env: JNIEnv,
    _class: JClass,
) {
    // Release the registry lock before stop(): stop() itself unregisters
    // (unregister_if re-locks; std Mutex is not reentrant).
    if let Some(core) = registered_core() {
        core.stop();
    }
}
