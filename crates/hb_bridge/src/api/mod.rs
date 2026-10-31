//! Bridged surface (flutter_rust_bridge codegen input). Thin wrappers over
//! `crate::session`. Iron rule (docs/architecture.md): audio data never
//! crosses this boundary — only control commands and 1 Hz statistics
//! snapshots.

pub mod diagnostics;
pub mod discovery;
pub mod presence;
pub mod quality;
pub mod receiver;
pub mod sender;
pub mod system;
pub mod types;

/// Optional entry hook generated into Dart (`RustLib.init` calls it).
#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}
