//! In-app diagnostics for the settings panel (development aid, safe in
//! production): local interfaces, receiver/sender session view and discovery
//! channel health. Assembled from the process-wide session registries; no
//! audio path involvement and no blocking beyond a short mutex.
//!
//! The phone's UI appends the Kotlin-side block (capture authorization
//! state, notification permission, multicast lock) through the platform
//! channel — together they explain "connecting forever" / "no discovery"
//! field reports without adb.

use hb_net::local_ipv4_interfaces;

/// One multi-line diagnostics snapshot (Chinese labels, copyable as-is).
#[flutter_rust_bridge::frb(sync)]
pub fn diagnostics() -> String {
    let mut out = String::new();
    out.push_str(&format!("HarmonicBus v{}\n", env!("CARGO_PKG_VERSION")));

    out.push_str("local ipv4:\n");
    let ips = local_ipv4_interfaces();
    if ips.is_empty() {
        out.push_str("  (none)\n");
    } else {
        for (ip, name) in ips {
            out.push_str(&format!("  {ip} ({name})\n"));
        }
    }

    out.push_str(&format!(
        "{}\n",
        crate::session::receiver::diagnostics_line()
    ));
    out.push_str("discovery:\n");
    out.push_str(&crate::session::discovery::status_text());
    out.push_str(&format!("{}\n", crate::session::sender::diagnostics_line()));
    out
}
