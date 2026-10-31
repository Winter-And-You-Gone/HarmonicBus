//! Network I/O layer: TCP control, UDP audio, UDP-broadcast discovery, reconnection.
//! Contract: docs/protocol.md; engine state machines live in hb_core and are
//! only *fed* from here.
//!
//! # Roles
//!
//! * Receiver = server: [`ControlServer`] listens on TCP 46000
//!   ([`CTRL_PORT`]), [`AudioSocket`] binds UDP 46001 ([`AUDIO_PORT`]),
//!   [`BroadcastResponder`] answers UDP discovery probes on 46002.
//! * Sender = client: [`ControlClient`] connects (found via UDP broadcast
//!   probe or typed in), then streams UDP audio packets
//!   produced by `SenderEngine::push_pcm` with [`AudioSocket::send_to`].
//!
//! # Threading model
//!
//! All threads are spawned inside this crate; the host only creates the
//! objects and polls events.
//!
//! * [`ControlServer::bind`] spawns an accept thread, a housekeeping thread,
//!   and one reader + one writer thread per connection. Outbound frames of a
//!   connection are serialized through the writer thread (`frame::spawn_writer`)
//!   so host calls never interleave with keepalive/pong traffic.
//! * [`ControlClient::start`] spawns one connector thread (connect →
//!   handshake → I/O loop → reconnect with backoff) plus a per-connection
//!   writer thread.
//! * [`AudioSocket`] is unthreaded: the host calls `recv_filtered` from its
//!   receive thread and `send_to` from its send thread.
//! * [`BroadcastResponder`] runs one reply thread with a 100 ms poll slice
//!   (mDNS was removed 2026-11-01: the multicast path never worked on the
//!   target networks, so it only cost a daemon thread and port 5353).
//!
//! Everything here may block; nothing here may be called from an audio RT
//! callback (hb_audio_win discipline).
//!
//! # Event interfaces (host contract, phase1-B design)
//!
//! Both handles expose a non-blocking drain-style event queue; exactly one
//! consumer per object, polled at the host's cadence (e.g. UI 1 Hz or a
//! dedicated loop):
//!
//! * [`ControlServer::poll_events`] → [`ServerEvent`]: admission
//!   ([`ServerEvent::SourceJoined`], with `resumed = true` when a
//!   disconnected source's slot was re-granted to the same display name and
//!   the same `session_id`), loss ([`ServerEvent::SourceLeft`] + reason),
//!   true release after grace ([`ServerEvent::SourceExpired`]), refusals
//!   ([`ServerEvent::Rejected`]) and per-source client stats
//!   ([`ServerEvent::StatsReported`]).
//! * [`ControlClient::poll_events`] → [`ClientEvent`]: session lifecycle
//!   ([`ClientEvent::Connected`] / [`ClientEvent::Disconnected`] /
//!   [`ClientEvent::ConnectFailed`] / [`ClientEvent::Rejected`]), RTT samples
//!   and server-pushed meta.
//!
//! ## Grace-period semantics (protocol.md §1)
//!
//! When a source's TCP connection ends — for *any* reason, including `bye`
//! and keepalive timeout — its slot is kept reserved for [`GRACE_SECS`] (5s)
//! and its `session_id` is not re-assignable. A `hello` with the same display
//! name inside the window resumes the same `session_id`
//! (`SourceJoined { resumed: true }`), so the receiver's engine slot and
//! jitter buffer survive a sender hiccup. Host-side engine guidance: mute the
//! engine source on `SourceLeft`, unmute on resumed `SourceJoined`, free it
//! on `SourceExpired`. A different name during the grace window is refused if
//! no other slot is free.
//!
//! # Clock injection
//!
//! [`ServerConfig`] and [`ClientConfig`] take an `Arc<dyn Clock>`. The real
//! clock is [`SystemClock`]; tests inject [`FakeClock`] and advance it
//! manually, which makes keepalive (idle [`KEEPALIVE_SECS`] → ping,
//! silence [`TIMEOUT_SECS`] → kick), handshake timeouts, 5s grace and the
//! 0.5s→8s reconnect backoff deterministic without sleeping.
//!
//! # Keepalive direction note
//!
//! protocol.md §1 lists `ping` as C→S (the sender's 1 Hz liveness/RTT
//! probe) and `pong` as S→C. This crate additionally uses the same pair
//! symmetrically for the *server-side* keepalive required by the task
//! (idle 10s → server sends `Ping`, client replies `Pong`); the receiving
//! side of either direction refreshes the peer's liveness deadline. Any
//! inbound frame counts as a sign of life, not just pongs.
//!
//! # Control-plane / audio-plane wiring
//!
//! The server does not own the UDP socket. The host binds its own
//! [`AudioSocket`] and passes the port to [`ControlServer::bind`]; clients
//! learn it from `welcome.udp_port` and stream there. On the receiver, the
//! host mirrors control events into an [`StreamFilter`] (allow on
//! `SourceJoined`, remove on `SourceExpired`) so
//! [`AudioSocket::recv_filtered`] only forwards packets of live sessions.
//!
//! # Error handling
//!
//! Transport errors surface as events (`SourceLeft`/`Disconnected` with a
//! reason) rather than panics. Host-initiated sends return
//! [`ServerSendError`] / [`ClientSendError`]. Malformed frames and oversized
//! declared lengths are protocol errors that close the offending connection.

#![deny(missing_docs)]

pub mod audio_socket;
pub mod auth;
pub mod clock;
pub mod control_client;
pub mod control_server;
pub mod discovery_broadcast;
pub mod endpoint;
pub mod frame;
pub mod keepalive;

pub use hb_core::types::MAX_SOURCES;

pub use crate::auth::{
    GID_LEN, NONCE_LEN, PROOF_LEN, gid_from_hex, gid_hex, group_gid, group_key, optional_gid,
    proof, verify,
};
pub use audio_socket::{AudioSocket, RecvAudio, StreamFilter};
pub use clock::{Clock, FakeClock, SystemClock};
pub use control_client::{
    ClientConfig, ClientEvent, ClientLossReason, ClientSendError, ControlClient,
};
pub use control_server::{
    AdmissionPolicy, ControlServer, GroupConfig, LeaveReason, NOT_SELECTED_REASON, ServerConfig,
    ServerEvent, ServerSendError,
};
pub use discovery_broadcast::{
    BEACON_INTERVAL, BROADCAST_PORT, BroadcastEndpoint, BroadcastResponder, DiscoveryPacket,
    ReceiverInviter, SenderBeacon, SenderPresence, WantedInvite, encode_receiver_wanted,
    local_ipv4_interfaces, probe, probe_group, probe_sweep, probe_with_unicast, subnet_hosts,
};
pub use endpoint::ReceiverEndpoint;
pub use frame::{FrameError, FrameReader, OutMsg, frame_control_msg, parse_control_frame};
pub use keepalive::{KeepaliveTracker, TickAction};

/// TCP control port (receiver listens).
pub const CTRL_PORT: u16 = 46000;
/// UDP audio port (receiver binds; sent to clients in `welcome`).
pub const AUDIO_PORT: u16 = 46001;

/// Idle seconds before a side sends a keepalive ping.
pub const KEEPALIVE_SECS: u64 = 10;
/// Seconds without any inbound message before the peer is declared dead.
pub const TIMEOUT_SECS: u64 = 30;
/// Seconds a departed source's slot stays reserved for its owner's reconnect.
pub const GRACE_SECS: u64 = 5;
/// Sender keepalive ping period (1 Hz).
pub const PING_PERIOD_MS: u64 = 1000;
/// First reconnect delay; doubles up to [`BACKOFF_MAX_SECS`].
pub const BACKOFF_INITIAL_MS: u64 = 500;
/// Reconnect backoff cap.
pub const BACKOFF_MAX_SECS: u64 = 8;
