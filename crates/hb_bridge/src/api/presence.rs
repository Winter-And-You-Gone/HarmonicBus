//! Sender-side presence session (接收端设备列表, 2026-11-01).
//!
//! While the sender page is open the app beacons "I can send here" and listens
//! for a receiver's invitation. Keeping this out of [`crate::session::SenderCore`]
//! is deliberate: the streaming path (capture → ring → UDP) has its own
//! lifecycle and tests, and neither should care that presence exists.
//!
//! The Dart side polls [`PresenceSession::wanted`] on its own cadence and, when
//! idle, starts a sender session toward the invited receiver. That keeps the
//! direction of the audio/original control connection unchanged (sender dials
//! receiver); presence only carries the "come here" hint.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::Result;

use crate::frb_generated::RustAutoOpaque;

/// How long an invitation stays actionable. Two beacon intervals plus slack:
/// a receiver re-invites every 2 s, so one lost packet must not drop the ask.
const INVITE_TTL: Duration = Duration::from_secs(6);

/// One receiver that asked this device to connect.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WantedReceiver {
    /// Receiver IP.
    pub host: String,
    /// Receiver control TCP port (`welcome` handshake).
    pub port: u16,
    /// `host:port`, ready for `startSender`.
    pub address: String,
}

/// Owns the beacon thread. Wrapped in a Rust-side type (not a raw
/// `hb_net::SenderPresence`) so flutter_rust_bridge can hold it as an opaque
/// handle: `stop` needs `&mut` on the presence, which an `Arc` alone cannot
/// provide.
pub struct PresenceInner {
    presence: Mutex<Option<hb_net::SenderPresence>>,
}

impl PresenceInner {
    fn stop(&self) {
        if let Some(mut p) = self.presence.lock().unwrap().take() {
            p.stop();
        }
    }
}

impl Drop for PresenceInner {
    fn drop(&mut self) {
        if let Some(mut p) = self.presence.lock().unwrap().take() {
            p.stop();
        }
    }
}

/// Sender-side presence: beacons this device and collects invitations.
#[derive(Clone)]
pub struct PresenceSession(pub(crate) RustAutoOpaque<Arc<PresenceInner>>);

impl PresenceSession {
    /// Start beaconing `name` in `group` (`""` = 默认群组).
    ///
    /// Fails only when the UDP socket cannot be created; a device that cannot
    /// beacon can still send to a typed address, so the UI treats this as a
    /// warning rather than a fatal error.
    pub fn start(name: String, group: String) -> Result<PresenceSession> {
        let presence =
            hb_net::SenderPresence::start(&name, (!group.is_empty()).then_some(group.as_str()))?;
        Ok(Self(RustAutoOpaque::new(Arc::new(PresenceInner {
            presence: Mutex::new(Some(presence)),
        }))))
    }

    /// Receivers that invited us recently, newest last.
    pub fn wanted(&self) -> Result<Vec<WantedReceiver>> {
        let inner = self.0.blocking_read();
        let guard = inner.presence.lock().unwrap();
        let Some(presence) = guard.as_ref() else {
            return Ok(Vec::new());
        };
        Ok(presence
            .wanted(INVITE_TTL)
            .into_iter()
            .map(|w| WantedReceiver {
                host: w.ctrl_addr.ip().to_string(),
                port: w.ctrl_addr.port(),
                address: w.ctrl_addr.to_string(),
            })
            .collect())
    }

    /// Stop beaconing (idempotent).
    pub fn stop(&self) -> Result<()> {
        self.0.blocking_read().stop();
        Ok(())
    }
}
