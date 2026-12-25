//! Sender-side receiver discovery (docs/protocol.md §0.1): probe UDP
//! broadcast and stream the visible receivers to the UI.
//!
//! The stream pushes the **full current list** every poll tick (initially
//! empty, then as receivers answer). Each entry carries `stale` when it has
//! stopped answering for a few probes; those stay in the list (greying out)
//! until the TTL expires, because dropping them on the first missed reply made
//! the list jump. Discovery is best effort: no receivers found is an empty
//! list, and the UI can always fall back to a typed address.

use std::sync::Arc;
use std::thread;
use std::time::Duration;

use anyhow::Result;

use crate::frb_generated::{RustAutoOpaque, StreamSink};
use crate::session;

/// Poll cadence of the pusher thread. The probe loop ticks at the same 500 ms
/// (see `DiscoveryCore`); this side only reads the cache, never probes.
const POLL_PERIOD: Duration = Duration::from_millis(500);

/// One receiver found by discovery, shaped for the UI.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DiscoveredReceiver {
    /// Stable identity while the receiver keeps answering (`bcast-<ip>`).
    pub instance: String,
    /// Display name reported by the receiver (falls back to the instance).
    pub name: String,
    /// Resolved IP address (no port).
    pub host: String,
    /// Control TCP port (`welcome` handshake).
    pub port: u16,
    /// `host:port`, ready to pass to `SenderSession::start`.
    pub address: String,
    /// No reply for a few probes: probably gone, shown greyed out.
    ///
    /// The entry stays in the list on purpose (a device that misses a few
    /// broadcast rounds is usually still there, and dropping it made the list
    /// jump). The UI greys it out and retries/removes on a failed connect.
    pub stale: bool,
}

impl From<session::SnapshotEntry> for DiscoveredReceiver {
    fn from(entry: session::SnapshotEntry) -> Self {
        let ep = entry.ep;
        Self {
            instance: ep.instance,
            name: ep.name,
            host: ep.addr.ip().to_string(),
            port: ep.addr.port(),
            address: ep.addr.to_string(),
            stale: entry.stale,
        }
    }
}

/// Sender-side discovery session. `stop` is deterministic; `Drop` is the
/// backstop. The UI starts it when entering the sender page and stops it on
/// dispose (or when leaving the page).
#[derive(Clone)]
pub struct DiscoverySession(pub(crate) RustAutoOpaque<Arc<session::DiscoveryCore>>);

impl DiscoverySession {
    /// Start probing for `group`'s receivers (`""` = 默认群组).
    ///
    /// Infallible in practice: the probe socket is opened per poll and its
    /// failure is reported through the diagnostics text. No receivers found is
    /// an empty stream, not an error.
    pub fn start(group: String) -> Result<DiscoverySession> {
        let core = session::DiscoveryCore::start(group)?;
        Ok(Self(RustAutoOpaque::new(core)))
    }

    /// Stop browsing and end the stream. Idempotent.
    pub fn stop(&self) -> Result<()> {
        self.0.blocking_read().stop();
        Ok(())
    }

    /// Push the current receiver list immediately, then every 500 ms. The
    /// stream ends when the Dart listener is cancelled or after `stop`.
    pub fn snapshot_stream(&self, sink: StreamSink<Vec<DiscoveredReceiver>>) -> Result<()> {
        let core = {
            let guard = self.0.blocking_read();
            Arc::clone(&*guard)
        };
        thread::Builder::new()
            .name("hb-bridge-discovery".into())
            .spawn(move || {
                loop {
                    // 只读快照，不调 poll()：探测由后台 poller 专职驱动（它有
                    // 1s 限速 + 300ms 应答窗口）。这里再 poll 会与 poller 竞争
                    // 限速锁，把快照节奏抖成 500+300ms，还是重复探测。
                    let list: Vec<DiscoveredReceiver> = core
                        .snapshot()
                        .into_iter()
                        .map(DiscoveredReceiver::from)
                        .collect();
                    if sink.add(list).is_err() {
                        return; // Dart listener closed
                    }
                    if core.is_stopped() {
                        return;
                    }
                    thread::sleep(POLL_PERIOD);
                }
            })?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{IpAddr, Ipv6Addr, SocketAddr};

    #[test]
    fn receiver_endpoint_maps_to_ui_shape() {
        let ep = hb_net::ReceiverEndpoint {
            instance: "living-room".into(),
            addr: SocketAddr::new(IpAddr::from([192, 168, 1, 20]), 46000),
            name: "客厅接收端".into(),
            gid: None,
        };
        let d = DiscoveredReceiver::from(session::SnapshotEntry { ep, stale: false });
        assert_eq!(d.instance, "living-room");
        assert_eq!(d.name, "客厅接收端");
        assert_eq!(d.host, "192.168.1.20");
        assert_eq!(d.port, 46000);
        assert_eq!(d.address, "192.168.1.20:46000");
        assert!(!d.stale, "刚应答的设备不是 stale");
    }

    #[test]
    fn ipv6_endpoint_keeps_a_dialable_address() {
        let ep = hb_net::ReceiverEndpoint {
            instance: "v6".into(),
            addr: SocketAddr::new(
                IpAddr::V6(Ipv6Addr::new(0xfe80, 0, 0, 0, 0, 0, 0, 1)),
                46000,
            ),
            name: "v6".into(),
            gid: None,
        };
        let d = DiscoveredReceiver::from(session::SnapshotEntry { ep, stale: false });
        assert_eq!(d.host, "fe80::1");
        assert_eq!(d.address, "[fe80::1]:46000");
    }
}
