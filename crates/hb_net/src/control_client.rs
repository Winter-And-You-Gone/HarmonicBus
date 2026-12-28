//! TCP control client (sender role). Behavior contract: docs/protocol.md §1.
//!
//! One connector thread owns the whole lifecycle: connect → handshake
//! (hello→welcome) → message loop (reply to server keepalive pings, send our
//! own 1 Hz ping, measure RTT from pong) → on loss, reconnect with
//! exponential backoff from `backoff_initial` up to `backoff_max` (doubling;
//! defaults 0.5s → 8s). The backoff resets to `backoff_initial` after every
//! established session ends and keeps doubling across failed attempts.
//!
//! Liveness: the client treats `idle_timeout` (30s default) without any
//! inbound server message as a dead connection — this also detects a
//! silently vanished server that TCP alone would not surface for minutes.
//!
//! All timing goes through the injected [`Clock`]; tests can shrink every
//! duration and drive the semantics deterministically.

use std::io::{self, Write};
use std::net::{SocketAddr, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU32, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use hb_core::control::{ControlMsg, PROTO_VERSION};
use hb_core::types::{DEFAULT_NAME, SourceId};

use crate::clock::{Clock, SystemClock};
use crate::frame::{FrameReader, OutMsg, frame_control_msg, spawn_writer};

/// Why the current session ended (reported via [`ClientEvent::Disconnected`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClientLossReason {
    /// The server sent `bye` (e.g. host kick).
    Bye,
    /// No inbound server message for `idle_timeout`.
    Timeout,
    /// Clean EOF on the control socket.
    Closed,
    /// I/O or protocol error.
    Error,
}

/// Why a TCP connect / handshake attempt failed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConnectFailReason {
    /// Peer host is online, but nothing is listening on the control port
    /// (TCP RST: Windows `WSAECONNREFUSED` 10061 / Unix `ECONNREFUSED`).
    Refused,
    /// Connect timed out, host/network unreachable, or handshake failed.
    Unreachable,
}

/// Events delivered to the host (drain via [`ControlClient::poll_events`]).
#[derive(Debug, Clone, PartialEq)]
pub enum ClientEvent {
    /// Handshake completed; audio can be streamed to `udp_port` on the peer.
    Connected {
        /// Our stream id on the receiver (= welcome.session_id).
        session_id: SourceId,
        /// Receiver's UDP audio port for this session.
        udp_port: u16,
    },
    /// An established session ended; the client keeps reconnecting with
    /// backoff (unless stopped).
    Disconnected {
        /// Why the session ended.
        reason: ClientLossReason,
    },
    /// A connect attempt failed (server refused or unreachable). Reconnect continues.
    ConnectFailed {
        /// Whether the target actively refused the port or did not respond.
        reason: ConnectFailReason,
    },
    /// The server answered `busy`; reconnect continues with backoff.
    Rejected {
        /// Busy reason text from the server.
        reason: String,
    },
    /// RTT sample measured from a pong (our receipt time minus our t1).
    RttSample {
        /// Round-trip estimate in milliseconds.
        rtt_ms: f32,
    },
    /// Receiver pushed this source's gain/mute (display-only).
    MetaUpd {
        /// Per-source gain in dB.
        gain_db: f32,
        /// Per-source mute flag.
        muted: bool,
    },
    /// The server sent its own `stats` (its point of view).
    Stats {
        /// Server-measured RTT in ms.
        rtt_ms: f32,
        /// Server-side jitter estimate in ms.
        jitter_ms: f32,
        /// Server-side packet loss percentage.
        loss_pct: f32,
        /// Server-side buffered audio in ms.
        buffered_ms: f32,
    },
}

/// Failure of a host-initiated send while connected.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClientSendError {
    /// Not in a session right now (connecting or backing off).
    NotConnected,
    /// The connection is closing.
    Closed,
}

impl std::fmt::Display for ClientSendError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ClientSendError::NotConnected => write!(f, "client is not connected"),
            ClientSendError::Closed => write!(f, "connection is closing"),
        }
    }
}

impl std::error::Error for ClientSendError {}

/// Knobs for [`ControlClient::start`]. Defaults follow docs/protocol.md §1.
pub struct ClientConfig {
    /// Display name sent in `hello`; also the identity the receiver's grace
    /// period uses to re-grant our `session_id` on reconnect.
    pub name: String,
    /// Group to join (`None`/`""` = 默认群组). The receiver refuses a
    /// `hello` declaring any other group.
    pub group: Option<String>,
    /// Password for a password-protected group (`None`/`""` = none). Only
    /// used to answer a server challenge; never sent on the wire.
    pub password: Option<String>,
    /// Keepalive ping period. Contract: 1s.
    pub ping_period: Duration,
    /// Inbound silence after which the server is considered dead and we
    /// reconnect. Contract: 30s.
    pub idle_timeout: Duration,
    /// First reconnect delay. Contract: 0.5s.
    pub backoff_initial: Duration,
    /// Backoff cap. Contract: 8s.
    pub backoff_max: Duration,
    /// Max time budget applied **separately** to the TCP connect and to the
    /// handshake wait — one attempt can take up to 2× this in the worst case.
    pub connect_timeout: Duration,
    /// Internal poll granularity (socket read timeout / backoff step).
    pub tick: Duration,
    /// Time source (inject a fake clock in tests).
    pub clock: Arc<dyn Clock>,
}

impl Default for ClientConfig {
    fn default() -> Self {
        Self {
            name: DEFAULT_NAME.to_owned(),
            group: None,
            password: None,
            ping_period: Duration::from_secs(1),
            idle_timeout: Duration::from_secs(crate::TIMEOUT_SECS),
            backoff_initial: Duration::from_millis(crate::BACKOFF_INITIAL_MS),
            backoff_max: Duration::from_secs(crate::BACKOFF_MAX_SECS),
            // 3s：Windows TCP 栈对关闭端口（WSAECONNREFUSED 10061）会重试 SYN
            // 约 2.0s 后才上报 ConnectionRefused；2s 超时会与之竞态误报超时。
            connect_timeout: Duration::from_secs(3),
            tick: Duration::from_millis(50),
            clock: Arc::new(SystemClock),
        }
    }
}

impl ClientConfig {
    /// Normalized group name (`""` → `None`).
    fn group_name(&self) -> Option<&str> {
        self.group.as_deref().filter(|g| !g.is_empty())
    }

    /// Auth key for a password-protected group; `None` when no password is
    /// configured (then any server challenge is answered with a proof that
    /// cannot verify, and the server refuses us — the correct outcome).
    fn auth_key(&self) -> Option<[u8; 32]> {
        let password = self.password.as_deref().filter(|p| !p.is_empty())?;
        Some(crate::auth::group_key(
            self.group_name().unwrap_or(""),
            password,
        ))
    }
}

struct ClientShared {
    peer: Mutex<SocketAddr>,
    peer_changed: AtomicBool,
    cfg: ClientConfig,
    event_tx: Sender<ClientEvent>,
    events_rx: Mutex<mpsc::Receiver<ClientEvent>>,
    /// 0 = not in a session.
    session_id: AtomicU32,
    udp_port: AtomicU16,
    out_tx: Mutex<Option<Sender<OutMsg>>>,
    cur_stream: Mutex<Option<Arc<TcpStream>>>,
    stop: AtomicBool,
}

enum ConnectOutcome {
    Joined,
    Busy(String),
    Failed(ConnectFailReason),
}

impl ClientShared {
    fn emit(&self, ev: ClientEvent) {
        let _ = self.event_tx.send(ev);
    }

    fn peer(&self) -> SocketAddr {
        *self.peer.lock().unwrap()
    }

    fn on_connected(
        &self,
        session_id: SourceId,
        udp_port: u16,
        tx: Sender<OutMsg>,
        stream: Arc<TcpStream>,
    ) {
        self.session_id.store(session_id, Ordering::SeqCst);
        self.udp_port.store(udp_port, Ordering::SeqCst);
        *self.out_tx.lock().unwrap() = Some(tx);
        *self.cur_stream.lock().unwrap() = Some(stream);
        self.emit(ClientEvent::Connected {
            session_id,
            udp_port,
        });
    }

    fn clear_conn(&self) {
        self.session_id.store(0, Ordering::SeqCst);
        self.udp_port.store(0, Ordering::SeqCst);
        *self.out_tx.lock().unwrap() = None;
        *self.cur_stream.lock().unwrap() = None;
    }

    /// One connect + handshake attempt. On success the writer thread and the
    /// shared connection state are up before this returns.
    fn connect_once(&self) -> ConnectOutcome {
        let cfg = &self.cfg;
        let peer = self.peer();
        let stream = match TcpStream::connect_timeout(&peer, cfg.connect_timeout) {
            Ok(s) => s,
            Err(e) if e.kind() == io::ErrorKind::ConnectionRefused => {
                return ConnectOutcome::Failed(ConnectFailReason::Refused);
            }
            Err(_) => return ConnectOutcome::Failed(ConnectFailReason::Unreachable),
        };
        let _ = stream.set_nodelay(true);
        let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
        let stream = Arc::new(stream);

        let hello = match frame_control_msg(&ControlMsg::Hello {
            name: cfg.name.clone(),
            proto: PROTO_VERSION,
            group: cfg.group_name().map(str::to_owned),
        }) {
            Ok(b) => b,
            Err(_) => return ConnectOutcome::Failed(ConnectFailReason::Unreachable),
        };
        if stream.as_ref().write_all(&hello).is_err() {
            return ConnectOutcome::Failed(ConnectFailReason::Unreachable);
        }

        let mut fr = FrameReader::new();
        let deadline = cfg.clock.now_ns() + cfg.connect_timeout.as_nanos() as u64;
        loop {
            if self.stop.load(Ordering::SeqCst) {
                return ConnectOutcome::Failed(ConnectFailReason::Unreachable);
            }
            match fr.read_frame(&stream, cfg.tick) {
                Ok(Some(ControlMsg::Welcome {
                    session_id,
                    udp_port,
                })) => {
                    let (tx, rx) = mpsc::channel::<OutMsg>();
                    spawn_writer(Arc::clone(&stream), rx);
                    self.on_connected(session_id, udp_port, tx, Arc::clone(&stream));
                    return ConnectOutcome::Joined;
                }
                Ok(Some(ControlMsg::Busy { reason })) => return ConnectOutcome::Busy(reason),
                Ok(Some(ControlMsg::Challenge { nonce })) => {
                    // 口令群组：用配置的密码（或空）计算应答。配置了密码才可能
                    // 通过；未配置时也照常应答，由服务端拒绝并给出 busy 理由。
                    let Some(nonce_bytes) = crate::auth::hex_decode(&nonce) else {
                        return ConnectOutcome::Failed(ConnectFailReason::Unreachable);
                    };
                    let key = cfg.auth_key().unwrap_or([0u8; 32]);
                    let proof = crate::auth::proof(&key, &nonce_bytes);
                    let auth = match frame_control_msg(&ControlMsg::Auth {
                        proof: crate::auth::hex_encode(&proof),
                    }) {
                        Ok(b) => b,
                        Err(_) => return ConnectOutcome::Failed(ConnectFailReason::Unreachable),
                    };
                    if stream.as_ref().write_all(&auth).is_err() {
                        return ConnectOutcome::Failed(ConnectFailReason::Unreachable);
                    }
                }
                // 其他消息（含质询后的中间帧）：忽略，但 deadline 不可被
                // 持续供给的合法消息绕过。
                Ok(Some(_)) => {
                    if cfg.clock.now_ns() >= deadline {
                        return ConnectOutcome::Failed(ConnectFailReason::Unreachable);
                    }
                    continue;
                }
                Ok(None) => {
                    if cfg.clock.now_ns() >= deadline {
                        return ConnectOutcome::Failed(ConnectFailReason::Unreachable);
                    }
                }
                Err(_) => return ConnectOutcome::Failed(ConnectFailReason::Unreachable),
            }
        }
    }

    /// Connected message loop until the session dies. Replies to server
    /// keepalive pings, sends our own ping every `ping_period`, samples RTT
    /// from pongs. Any inbound message refreshes the liveness deadline.
    fn io_loop(&self) -> ClientLossReason {
        let cfg = &self.cfg;
        let clock = &cfg.clock;
        let stream = match self.cur_stream.lock().unwrap().as_ref() {
            Some(s) => Arc::clone(s),
            None => return ClientLossReason::Error,
        };
        let tx = match self.out_tx.lock().unwrap().as_ref() {
            Some(t) => t.clone(),
            None => return ClientLossReason::Error,
        };
        let reply = |msg: &ControlMsg| -> bool {
            match frame_control_msg(msg) {
                Ok(bytes) => tx.send(OutMsg::Frame(bytes)).is_ok(),
                Err(_) => false,
            }
        };

        let mut fr = FrameReader::new();
        let mut last_recv_ns = clock.now_ns();
        let mut next_ping_ns = last_recv_ns + cfg.ping_period.as_nanos() as u64;
        loop {
            if self.stop.load(Ordering::SeqCst) {
                return ClientLossReason::Closed;
            }
            match fr.read_frame(&stream, cfg.tick) {
                Ok(Some(msg)) => {
                    last_recv_ns = clock.now_ns();
                    match msg {
                        ControlMsg::Ping { t1_ns } => {
                            // 服务端保活 ping：回 pong 续命（对称用法，见 crate 文档）。
                            if !reply(&ControlMsg::Pong {
                                t1_ns,
                                t4_ns: clock.now_ns(),
                            }) {
                                return ClientLossReason::Error;
                            }
                        }
                        ControlMsg::Pong { t1_ns, .. } => {
                            let rtt_ms = clock.now_ns().saturating_sub(t1_ns) as f32 / 1e6;
                            self.emit(ClientEvent::RttSample { rtt_ms });
                        }
                        ControlMsg::MetaUpd { gain_db, muted } => {
                            self.emit(ClientEvent::MetaUpd { gain_db, muted });
                        }
                        ControlMsg::Stats {
                            rtt_ms,
                            jitter_ms,
                            loss_pct,
                            buffered_ms,
                        } => self.emit(ClientEvent::Stats {
                            rtt_ms,
                            jitter_ms,
                            loss_pct,
                            buffered_ms,
                        }),
                        ControlMsg::Bye { .. } => return ClientLossReason::Bye,
                        // Hello/Welcome/Busy 越权或重复：忽略。
                        _ => {}
                    }
                }
                Ok(None) => {
                    let now = clock.now_ns();
                    if now.saturating_sub(last_recv_ns) >= cfg.idle_timeout.as_nanos() as u64 {
                        return ClientLossReason::Timeout;
                    }
                    if now >= next_ping_ns {
                        if !reply(&ControlMsg::Ping { t1_ns: now }) {
                            return ClientLossReason::Error;
                        }
                        next_ping_ns = now + cfg.ping_period.as_nanos() as u64;
                    }
                }
                Err(e) => {
                    return if e.kind() == io::ErrorKind::UnexpectedEof {
                        ClientLossReason::Closed
                    } else {
                        ClientLossReason::Error
                    };
                }
            }
        }
    }

    fn next_backoff(cur: Duration, cfg: &ClientConfig) -> Duration {
        let doubled = cur.checked_mul(2).unwrap_or(cfg.backoff_max);
        doubled.min(cfg.backoff_max)
    }

    fn run(self: &Arc<Self>) {
        let cfg = &self.cfg;
        let mut backoff = cfg.backoff_initial;
        while !self.stop.load(Ordering::SeqCst) {
            self.peer_changed.store(false, Ordering::SeqCst);
            match self.connect_once() {
                ConnectOutcome::Joined => {
                    let reason = self.io_loop();
                    self.clear_conn();
                    if self.stop.load(Ordering::SeqCst) {
                        break;
                    }
                    self.emit(ClientEvent::Disconnected { reason });
                    // 契约：断线后从 initial 重新退避。
                    backoff = cfg.backoff_initial;
                }
                ConnectOutcome::Busy(reason) => {
                    self.emit(ClientEvent::Rejected { reason });
                    backoff = Self::next_backoff(backoff, cfg);
                }
                ConnectOutcome::Failed(reason) => {
                    self.emit(ClientEvent::ConnectFailed { reason });
                    backoff = Self::next_backoff(backoff, cfg);
                }
            }
            // 退避等待：分片休眠以便及时响应 stop 或目标地址更新。
            let mut remaining = backoff;
            while remaining > Duration::ZERO && !self.stop.load(Ordering::SeqCst) {
                if self.peer_changed.swap(false, Ordering::SeqCst) {
                    backoff = cfg.backoff_initial;
                    break;
                }
                let step = remaining.min(cfg.tick);
                thread::sleep(step);
                remaining -= step;
            }
        }
    }
}

/// TCP control client (sender role) with automatic reconnect.
pub struct ControlClient {
    shared: Arc<ClientShared>,
    handle: Mutex<Option<JoinHandle<()>>>,
}

impl ControlClient {
    /// Start the connector thread. It keeps retrying (with backoff) until
    /// [`ControlClient::disconnect`] / [`ControlClient::shutdown`] / drop.
    pub fn start(peer: SocketAddr, cfg: ClientConfig) -> Self {
        let (event_tx, events_rx) = mpsc::channel();
        let shared = Arc::new(ClientShared {
            peer: Mutex::new(peer),
            peer_changed: AtomicBool::new(false),
            cfg,
            event_tx,
            events_rx: Mutex::new(events_rx),
            session_id: AtomicU32::new(0),
            udp_port: AtomicU16::new(0),
            out_tx: Mutex::new(None),
            cur_stream: Mutex::new(None),
            stop: AtomicBool::new(false),
        });
        let handle = {
            let shared = Arc::clone(&shared);
            thread::spawn(move || shared.run())
        };
        Self {
            shared,
            handle: Mutex::new(Some(handle)),
        }
    }

    /// Current target control endpoint.
    pub fn peer(&self) -> SocketAddr {
        self.shared.peer()
    }

    /// Update the target receiver control address for subsequent reconnect
    /// attempts. If the address changed while backing off, the reconnect sleep
    /// wakes early and backoff resets to `backoff_initial`. Returns `true` if
    /// the target actually changed.
    pub fn update_peer(&self, new_peer: SocketAddr) -> bool {
        let mut peer = self.shared.peer.lock().unwrap();
        if *peer == new_peer {
            return false;
        }
        *peer = new_peer;
        drop(peer);
        self.shared.peer_changed.store(true, Ordering::SeqCst);
        true
    }

    /// Drain events accumulated since the last call. Non-blocking; one
    /// consumer only.
    pub fn poll_events(&self) -> Vec<ClientEvent> {
        let rx = self.shared.events_rx.lock().unwrap();
        let mut out = Vec::new();
        while let Ok(ev) = rx.try_recv() {
            out.push(ev);
        }
        out
    }

    /// Current `session_id` while in a session.
    pub fn session_id(&self) -> Option<SourceId> {
        match self.shared.session_id.load(Ordering::SeqCst) {
            0 => None,
            id => Some(id),
        }
    }

    /// UDP port announced by the server for audio (valid while connected).
    pub fn server_udp_port(&self) -> Option<u16> {
        match self.shared.udp_port.load(Ordering::SeqCst) {
            0 => None,
            p => Some(p),
        }
    }

    /// Send our `stats` frame (1 Hz, sender's point of view) while connected.
    pub fn send_stats(
        &self,
        rtt_ms: f32,
        jitter_ms: f32,
        loss_pct: f32,
        buffered_ms: f32,
    ) -> Result<(), ClientSendError> {
        let tx = self
            .shared
            .out_tx
            .lock()
            .unwrap()
            .clone()
            .ok_or(ClientSendError::NotConnected)?;
        let bytes = frame_control_msg(&ControlMsg::Stats {
            rtt_ms,
            jitter_ms,
            loss_pct,
            buffered_ms,
        })
        .map_err(|_| ClientSendError::Closed)?;
        tx.send(OutMsg::Frame(bytes))
            .map_err(|_| ClientSendError::Closed)
    }

    /// Graceful stop: deliver `bye` (flushed) if in a session, then stop the
    /// reconnect loop and join the connector thread.
    pub fn disconnect(&self, reason: &str) {
        self.shared.stop.store(true, Ordering::SeqCst);
        let tx = self.shared.out_tx.lock().unwrap().take();
        if let Some(tx) = tx {
            if let Ok(bytes) = frame_control_msg(&ControlMsg::Bye {
                reason: reason.to_owned(),
            }) {
                let _ = tx.send(OutMsg::Frame(bytes));
            }
            let _ = tx.send(OutMsg::CloseAfterFlush);
        }
        self.join_connector();
    }

    /// Hard stop without `bye`.
    pub fn shutdown(&self) {
        self.shared.stop.store(true, Ordering::SeqCst);
        if let Some(s) = self.shared.cur_stream.lock().unwrap().take() {
            let _ = s.shutdown(std::net::Shutdown::Both);
        }
        *self.shared.out_tx.lock().unwrap() = None;
        self.join_connector();
    }

    fn join_connector(&self) {
        if let Some(h) = self.handle.lock().unwrap().take() {
            let _ = h.join();
        }
    }
}

impl Drop for ControlClient {
    fn drop(&mut self) {
        self.shutdown();
    }
}
