//! Sender-side receiver discovery (docs/protocol.md §0): browse
//! `_harmonicbus._tcp` and stream the visible receivers to the UI.
//!
//! The stream pushes the **full current list** every poll tick (initially
//! empty, then as mDNS resolves). A `Down` event removes the entry; the UI
//! treats the list as authoritative while the session is running. Discovery
//! is best effort: an mDNS daemon failure surfaces as a Dart exception and
//! the UI falls back to manual host entry.

use std::sync::Arc;
use std::thread;
use std::time::Duration;

use anyhow::Result;

use crate::frb_generated::{RustAutoOpaque, StreamSink};
use crate::session;

/// Poll cadence of the pusher thread. mDNS announcements are asynchronous;
/// 500 ms keeps the list responsive without busy-looping.
const POLL_PERIOD: Duration = Duration::from_millis(500);

/// One receiver found by discovery, shaped for the UI.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DiscoveredReceiver {
    /// mDNS instance name (stable identity while the receiver is up).
    pub instance: String,
    /// Display name from TXT `name` (falls back to the instance).
    pub name: String,
    /// Resolved IP address (no port).
    pub host: String,
    /// Control TCP port (`welcome` handshake).
    pub port: u16,
    /// `host:port`, ready to pass to `SenderSession::start`.
    pub address: String,
}

impl From<hb_net::ReceiverEndpoint> for DiscoveredReceiver {
    fn from(ep: hb_net::ReceiverEndpoint) -> Self {
        Self {
            instance: ep.instance,
            name: ep.name,
            host: ep.addr.ip().to_string(),
            port: ep.addr.port(),
            address: ep.addr.to_string(),
        }
    }
}

/// Sender-side discovery session. `stop` is deterministic; `Drop` is the
/// backstop. The UI starts it when entering the sender page and stops it on
/// dispose (or when leaving the page).
#[derive(Clone)]
pub struct DiscoverySession(pub(crate) RustAutoOpaque<Arc<session::DiscoveryCore>>);

impl DiscoverySession {
    /// Open the mDNS daemon and start browsing for `group`'s receivers
    /// (`""` = 默认群组). Fails only when the daemon or browse setup fails
    /// (e.g. no network stack); no receivers found is an empty stream, not
    /// an error.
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
                    core.poll();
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
        let d = DiscoveredReceiver::from(ep);
        assert_eq!(d.instance, "living-room");
        assert_eq!(d.name, "客厅接收端");
        assert_eq!(d.host, "192.168.1.20");
        assert_eq!(d.port, 46000);
        assert_eq!(d.address, "192.168.1.20:46000");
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
        let d = DiscoveredReceiver::from(ep);
        assert_eq!(d.host, "fe80::1");
        assert_eq!(d.address, "[fe80::1]:46000");
    }
}
