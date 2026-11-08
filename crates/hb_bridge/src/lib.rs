//! hb_bridge: flutter_rust_bridge v2 session layer for the Flutter UI.
//!
//! Three session objects are bridged — [`api::ReceiverSession`],
//! [`api::SenderSession`] and [`api::DiscoverySession`] — wrapping the same
//! wiring as the command-line host (crates/hb_host receiver.rs/sender.rs;
//! 第 2 期接线裁定): UDP thread → engine-owner thread with 1 Hz
//! `events()`/`stats()` polling and idempotent source-name re-application,
//! `drop_session` + 50 ms flush before shutdown, control/keepalive/reconnect
//! on TCP, audio on UDP. Discovery probes UDP broadcast and streams the receiver
//! list (第 6 期).
//!
//! Iron rule (docs/architecture.md): **audio data never crosses the FFI.**
//! The bridge carries control commands and 1 Hz statistics snapshots only;
//! PCM flows between platform capture/playback and the engine inside Rust
//! threads. `ReceiverRt::mix_into` runs on the platform playback worker
//! (WASAPI on Windows, Oboe on Android); capture runs inside
//! [`SenderSession`] (`CaptureMode::Device`) or is injected natively
//! (`CaptureMode::None` — tests on every platform, and the Android JNI
//! capture seam in production, docs/ffi.md「Android JNI」).
//!
//! Regenerate the FFI glue with the pinned codegen CLI (see README.md):
//!
//! ```text
//! flutter_rust_bridge_codegen generate --config-file crates/hb_bridge/flutter_rust_bridge.yaml
//! ```
//!
//! (run from the repository root; the config pins every path).

// The FRB glue pulls in `dart-sys`, which needs the Dart VM symbol
// `Dart_InitializeApiDL` at load time. HarmonyOS has no Dart runtime, so on
// OHOS the whole bridged surface is compiled out and only the flat C ABI
// (`ohos_api`) remains. Without this split the HAP's libhb_bridge.so fails
// to relocate on device: "Dart_InitializeApiDL: symbol not found".
#[cfg(not(target_env = "ohos"))]
pub mod api;
#[cfg(not(target_env = "ohos"))]
mod frb_generated;
pub(crate) mod session;

// 链路质量打分：纯函数本体（无会话状态、无 I/O）。Flutter 的 frb 壳
// （api/quality.rs）与 HarmonyOS 的 C 导出（ohos_api::hb_link_score）都调
// 这一份实现——公式不允许在任何 UI 侧复写。
pub mod quality;

// HarmonyOS (ArkTS) C ABI: the Flutter build talks through frb_generated,
// the HarmonyOS build has no Dart runtime and uses this flat C surface
// instead. Compiled only for OHOS targets so it never widens the desktop
// cdylib's export surface.
#[cfg(target_env = "ohos")]
pub mod ohos_api;

// The codegen emits `use crate::*;` in frb_generated.rs and resolves the
// opaque inner types by bare name; keep them reachable at the crate root.
/// flutter_rust_bridge 的 rb_generated_moi_arc_impl_value! 按裸名引用
/// opaque 内部类型，所以这里也重导出一次（与 DiscoveryCore/ReceiverCore 同）。
#[cfg(not(target_env = "ohos"))]
pub(crate) use api::presence::PresenceInner;
#[cfg(not(target_env = "ohos"))]
pub(crate) use session::{DiscoveryCore, ReceiverCore, SenderCore};
