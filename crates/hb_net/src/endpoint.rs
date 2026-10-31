//! The one shape both discovery channels produce.
//!
//! mDNS used to own this type; the channel is gone (2026-11-01, 现场裁定：
//! 网络里多播被 AP 过滤，mDNS 从来就没发现到过设备，留着只是白占一个 daemon
//! 线程和 5353 端口)。广播通道仍在用这个结构，所以单独放一个模块。

use std::net::SocketAddr;

use crate::auth::GID_LEN;

/// One discovered receiver: control TCP endpoint + display name + group.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceiverEndpoint {
    /// Stable identity for the UI selection. Broadcast-found receivers use
    /// `bcast-<ip>`; the field predates the mDNS removal and is kept so the
    /// Dart side (and its tests) need no change.
    pub instance: String,
    /// IP:port of the receiver's control channel (`welcome` handshake).
    pub addr: SocketAddr,
    /// Display name reported by the receiver.
    pub name: String,
    /// Group fingerprint; `None` = 默认群组 (or a v1 peer).
    pub gid: Option<[u8; GID_LEN]>,
}
