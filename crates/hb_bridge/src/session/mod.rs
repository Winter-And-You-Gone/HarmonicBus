//! Internal session layer: the same wiring as the command-line host
//! (crates/hb_host receiver.rs / sender.rs), packaged as start/stop objects
//! with shared snapshot state. Not bridged — `src/api` holds the FRB
//! surface; this module is also the seam for the future Android JNI
//! capture host.

pub(crate) mod discovery;
pub(crate) mod pcm_ring;
pub(crate) mod playback_watchdog;
pub(crate) mod receiver;
pub(crate) mod sender;
pub(crate) mod snapshot;

// Android platform-supplied PCM seam: JNI exports + live-session registry
// (docs/ffi.md「Android JNI」; only the Android cdylib carries it).
#[cfg(target_os = "android")]
pub(crate) mod android_feed;

// Android receiver keep-alive probe (foreground service + WifiLock): the
// Kotlin host polls whether a receiver session is live.
#[cfg(target_os = "android")]
pub(crate) mod receiver_android;

// HarmonyOS platform-supplied PCM seam: NAPI-side C exports + live-session
// registry (docs/ffi.md「HarmonyOS NAPI」; only the OHOS cdylib carries it).
#[cfg(target_env = "ohos")]
pub(crate) mod ohos_feed;

#[cfg(test)]
mod loopback;

pub(crate) use discovery::DiscoveryCore;
#[cfg(not(target_env = "ohos"))]
pub(crate) use discovery::SnapshotEntry;
pub(crate) use receiver::resolve_jitter_request;
pub(crate) use receiver::{ReceiverCore, ReceiverOptions};
pub(crate) use sender::{CaptureMode, SenderCore, SenderOptions};
