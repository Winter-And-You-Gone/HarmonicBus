//! TCP control server (receiver role). Behavior contract: docs/protocol.md §1.
//!
//! Owns: TCP accept, hello→welcome/busy session admission (source slots),
//! server-side keepalive (idle 10s → send ping; 30s without any inbound
//! message → kick), `meta_upd` push, `bye` handling, and the 5s post-disconnect
//! grace period during which a source slot is reserved for a reconnecting
//! client with the same display name (same `session_id` is re-granted).
//!
//! Threading: `bind` spawns an accept thread, one reader + one writer thread
//! per connection, and a housekeeping thread (grace expiry + shutdown). All
//! timing goes through the injected [`Clock`], so tests drive it with a
//! fake clock instead of sleeping.
//!
//! The server owns no audio sockets: the host creates its own
//! [`AudioSocket`](crate::AudioSocket) and passes its port to
//! [`ControlServer::bind`] so `welcome.udp_port` advertises it.

use std::collections::HashSet;
use std::io;
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use hb_core::control::{ControlMsg, PROTO_VERSION};
use hb_core::types::{MAX_SOURCES, SourceId};

use crate::clock::{Clock, SystemClock};
use crate::frame::{FrameReader, OutMsg, frame_control_msg, spawn_writer};
use crate::keepalive::{KeepaliveTracker, TickAction};

/// Why a source's TCP connection went away.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LeaveReason {
    /// The client sent `bye`.
    Bye,
    /// The host kicked the session via [`ControlServer::drop_session`].
    Kicked,
    /// Keepalive timeout (no inbound message for `idle_timeout`).
    Timeout,
    /// Clean EOF (client closed the socket).
    Closed,
    /// I/O or protocol error on the connection.
    Error,
}

/// Events delivered to the host (drain via [`ControlServer::poll_events`]).
///
/// Engine-side slot semantics the host should implement on top of these:
/// on `SourceLeft` keep the engine source alive but muted until either a
/// `SourceJoined { resumed: true, .. }` with the same id arrives (unmute) or
/// `SourceExpired` arrives (free the engine source).
#[derive(Debug, Clone, PartialEq)]
pub enum ServerEvent {
    /// A `hello` was accepted. `resumed == true` means the slot of a source
    /// that left within the grace period was re-granted to the same display
    /// name (same `session_id`; the sender continues its seq space).
    SourceJoined {
        /// Stream id granted to this source (may be a resumed one).
        session_id: SourceId,
        /// Display name from `hello`.
        name: String,
        /// True when an in-grace slot with the same name was resumed.
        resumed: bool,
        /// 对端 TCP 地址（2026-11-01 加：用于识别 A↔B 互推的回环链路）。
        peer: std::net::SocketAddr,
    },
    /// The client's TCP connection ended. The slot stays reserved for the
    /// grace period (resumable) regardless of the reason.
    SourceLeft {
        /// Stream id of the departed source.
        session_id: SourceId,
        /// Display name from `hello`.
        name: String,
        /// Why the connection ended.
        reason: LeaveReason,
    },
    /// The grace period elapsed; the slot is truly released and its
    /// `session_id` will never be reused.
    SourceExpired {
        /// Stream id whose grace expired.
        session_id: SourceId,
        /// Display name from `hello`.
        name: String,
    },
    /// A `hello` was refused (sources full / proto version mismatch).
    Rejected {
        /// Display name from `hello`.
        name: String,
        /// Human-readable refusal reason (also sent as `busy`).
        reason: String,
    },
    /// The client reported its `stats` (1 Hz, its own point of view).
    StatsReported {
        /// Stream id of the reporting source.
        session_id: SourceId,
        /// Client-measured RTT in ms.
        rtt_ms: f32,
        /// Client-side jitter estimate in ms.
        jitter_ms: f32,
        /// Client-side packet loss percentage.
        loss_pct: f32,
        /// Client-side buffered audio in ms.
        buffered_ms: f32,
    },
}

/// Per-device admission policy for the receiver (2026-11-01).
///
/// Defaults to [`AdmissionPolicy::All`] so behaviour is unchanged for callers
/// that never touch it (and for the host CLI).
#[derive(Debug, Clone, Default)]
pub enum AdmissionPolicy {
    /// 全部接收：admit every device in the served group, including ones that
    /// appear after the session started.
    #[default]
    All,
    /// Only the listed device names may join (接收端设备列表里被勾选的设备).
    Selected(HashSet<String>),
}

impl AdmissionPolicy {
    /// Whether `name` may join.
    pub fn permits(&self, name: &str) -> bool {
        match self {
            Self::All => true,
            Self::Selected(set) => set.contains(name),
        }
    }
}

/// `busy` reason sent when the receiver has not selected this device.
///
/// The sender matches this exact token to show a localized "接收端未接收本设备"
/// instead of a generic connection error. Keep it stable: it is wire-visible.
pub const NOT_SELECTED_REASON: &str = "not-selected";

/// Failure of a host-initiated send to one client.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServerSendError {
    /// No live (TCP-connected) session with this id.
    NoSession,
    /// The session's connection is closing (writer already gone).
    Closed,
}

impl std::fmt::Display for ServerSendError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ServerSendError::NoSession => write!(f, "no live session with this id"),
            ServerSendError::Closed => write!(f, "session connection is closing"),
        }
    }
}

impl std::error::Error for ServerSendError {}

/// Group admission policy for one server (docs/protocol.md §1「群组」).
///
/// `name` is the group this receiver serves: `None`/`""` = 默认群组. A
/// `hello` must declare exactly this group (`None` and `""` are the same
/// default group; a named group must match byte-for-byte). `password`
/// protects the group: when `Some`, admission is a challenge–response —
/// a captured `Auth` frame cannot be replayed on another connection.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GroupConfig {
    /// Group name served by this receiver (`None`/`""` = 默认群组).
    pub name: Option<String>,
    /// Group password; `None`/empty = no password required.
    pub password: Option<String>,
}

impl GroupConfig {
    /// Default group, no password (identical to v1 behavior).
    pub fn open() -> Self {
        Self::default()
    }

    /// Group name normalized for comparisons (`""` → `None`).
    pub fn normalized_name(&self) -> Option<&str> {
        self.name.as_deref().filter(|n| !n.is_empty())
    }

    /// Whether this group requires a password.
    pub fn requires_password(&self) -> bool {
        self.password.as_deref().is_some_and(|p| !p.is_empty())
    }

    /// Auth key for this group (`None` when no password is set).
    pub fn key(&self) -> Option<[u8; 32]> {
        let password = self.password.as_deref().filter(|p| !p.is_empty())?;
        Some(crate::auth::group_key(
            self.normalized_name().unwrap_or(""),
            password,
        ))
    }
}

/// Knobs for [`ControlServer::bind`]. Defaults follow docs/protocol.md §1.
pub struct ServerConfig {
    /// Source slot limit; `hello` beyond it is answered `busy`. Contract: 8.
    pub max_sources: usize,
    /// How long a departed source's slot stays reserved for a reconnect with
    /// the same name. Contract: 5s.
    pub grace: Duration,
    /// Idle duration before the server sends a keepalive ping. Contract: 10s.
    pub keepalive_idle: Duration,
    /// Inbound silence after which the client is kicked. Contract: 30s.
    pub idle_timeout: Duration,
    /// Max time a connection may spend between accept and `welcome`.
    pub handshake_timeout: Duration,
    /// Group this receiver serves (name + optional password).
    pub group: GroupConfig,
    /// Internal poll granularity (socket read timeout / housekeeping period).
    /// Smaller = more timely timeout detection, more wakeups. Default 50ms.
    pub tick: Duration,
    /// Time source (inject a fake clock in tests).
    pub clock: Arc<dyn Clock>,
}

impl Default for ServerConfig {
    fn default() -> Self {
        Self {
            max_sources: MAX_SOURCES,
            grace: Duration::from_secs(crate::GRACE_SECS),
            keepalive_idle: Duration::from_secs(crate::KEEPALIVE_SECS),
            idle_timeout: Duration::from_secs(crate::TIMEOUT_SECS),
            handshake_timeout: Duration::from_secs(3),
            group: GroupConfig::open(),
            tick: Duration::from_millis(50),
            clock: Arc::new(SystemClock),
        }
    }
}

enum SlotState {
    Live {
        tx: Sender<OutMsg>,
    },
    /// Slot reserved for a reconnecting client (same name resumes).
    Grace {
        left_ns: u64,
    },
}

struct Slot {
    id: SourceId,
    name: String,
    /// 最近一次 hello 的对端地址：加入事件要把它带给宿主（回环判定）。
    peer: Option<std::net::SocketAddr>,
    state: SlotState,
}

struct Registry {
    slots: Vec<Option<Slot>>,
    next_id: SourceId,
}

struct ServerShared {
    cfg: ServerConfig,
    audio_port: u16,
    registry: Mutex<Registry>,
    event_tx: Sender<ServerEvent>,
    events_rx: Mutex<mpsc::Receiver<ServerEvent>>,
    stop: AtomicBool,
    /// Per-device admission policy (2026-11-01): `None` = 全部接收 (admit
    /// everyone in the group, including devices that appear later), `Some(set)`
    /// = only these device names. Shared so the UI can change it live without
    /// restarting the session.
    admission: Arc<Mutex<AdmissionPolicy>>,
    /// Every live connection stream, for shutdown interruption.
    streams: Mutex<Vec<Arc<TcpStream>>>,
    /// Connection reader/writer thread handles, drained+joined on shutdown.
    threads: Mutex<Vec<JoinHandle<()>>>,
}

impl ServerShared {
    fn emit(&self, ev: ServerEvent) {
        // Event channel is unbounded and only drained by the host; volume is
        // bounded by max_sources × low-rate control traffic.
        let _ = self.event_tx.send(ev);
    }

    fn send_to(&self, tx: &Sender<OutMsg>, msg: &ControlMsg) -> Result<(), ServerSendError> {
        let bytes = frame_control_msg(msg).map_err(|_| ServerSendError::Closed)?;
        tx.send(OutMsg::Frame(bytes))
            .map_err(|_| ServerSendError::Closed)
    }

    /// Admission for one `hello`: resume a grace-period slot with the same
    /// name (same session id), else take an empty slot, else report full.
    /// 当前策略是否接受这台设备。AdmissionPolicy::All = 全部接收。
    fn admission_permits(&self, name: &str) -> bool {
        self.admission.lock().unwrap().permits(name)
    }

    fn admit(
        &self,
        name: &str,
        tx: Sender<OutMsg>,
        peer: std::net::SocketAddr,
    ) -> Result<(SourceId, bool), String> {
        let mut reg = self.registry.lock().unwrap();
        for slot in reg.slots.iter_mut().flatten() {
            if let SlotState::Grace { .. } = slot.state
                && slot.name == name
            {
                slot.state = SlotState::Live { tx };
                slot.peer = Some(peer);
                return Ok((slot.id, true));
            }
        }
        match reg.slots.iter().position(Option::is_none) {
            Some(idx) => {
                let id = reg.next_id;
                reg.next_id = if reg.next_id == u32::MAX {
                    1
                } else {
                    reg.next_id + 1
                };
                reg.slots[idx] = Some(Slot {
                    id,
                    name: name.to_owned(),
                    peer: Some(peer),
                    state: SlotState::Live { tx },
                });
                Ok((id, false))
            }
            None => Err("sources full".to_owned()),
        }
    }

    /// Transition a live slot to grace and emit `SourceLeft`. No-op (and no
    /// event) if the slot already left (e.g. a kick got there first).
    fn leave(&self, id: SourceId, reason: LeaveReason) {
        let mut reg = self.registry.lock().unwrap();
        for slot in reg.slots.iter_mut().flatten() {
            if slot.id == id {
                if let SlotState::Live { .. } = slot.state {
                    slot.state = SlotState::Grace {
                        left_ns: self.cfg.clock.now_ns(),
                    };
                    self.emit(ServerEvent::SourceLeft {
                        session_id: id,
                        name: slot.name.clone(),
                        reason,
                    });
                }
                return;
            }
        }
    }

    /// Drop this connection's `Arc<TcpStream>` from the shutdown set. Called
    /// by the connection thread on exit so a long-lived receiver does not
    /// retain one socket handle per reconnect until shutdown.
    fn remove_stream(&self, stream: &Arc<TcpStream>) {
        self.streams
            .lock()
            .unwrap()
            .retain(|s| !Arc::ptr_eq(s, stream));
    }

    /// Join connection threads that already exited and drop their handles.
    /// Without this, one `JoinHandle` per accepted connection accumulates for
    /// the whole process lifetime (a flaky sender reconnecting for hours).
    fn reap_finished_threads(&self) {
        let finished: Vec<JoinHandle<()>> = {
            let mut threads = self.threads.lock().unwrap();
            let mut finished = Vec::new();
            let mut i = 0;
            while i < threads.len() {
                if threads[i].is_finished() {
                    finished.push(threads.swap_remove(i));
                } else {
                    i += 1;
                }
            }
            finished
        };
        for h in finished {
            let _ = h.join();
        }
    }

    /// Reader thread for one connection: handshake, then message loop with
    /// keepalive tracking. Exits when the connection dies, times out, or the
    /// server shuts down.
    fn run_connection(self: &Arc<Self>, stream: Arc<TcpStream>, peer: SocketAddr) {
        let _ = peer; // v1 不打日志；保留参数给宿主扩展
        let clock = &self.cfg.clock;
        let tick = self.cfg.tick;
        let mut ka = KeepaliveTracker::new(clock.now_ns());
        let mut fr = FrameReader::new();
        let (tx, rx) = mpsc::channel::<OutMsg>();
        spawn_writer(Arc::clone(&stream), rx);

        // ---- 握手：群组校验 → (口令质询) → hello → welcome / busy ----
        let deadline = clock.now_ns() + self.cfg.handshake_timeout.as_nanos() as u64;
        let session_id: SourceId;
        loop {
            if self.stop.load(Ordering::SeqCst) {
                return;
            }
            match fr.read_frame(&stream, tick) {
                Ok(Some(ControlMsg::Hello { name, proto, group })) => {
                    if proto != PROTO_VERSION {
                        let _ = self.send_to(
                            &tx,
                            &ControlMsg::Busy {
                                reason: format!("unsupported proto {proto}, expected 1"),
                            },
                        );
                        self.emit(ServerEvent::Rejected {
                            name,
                            reason: "proto mismatch".to_owned(),
                        });
                        return;
                    }
                    // 群组隔离（docs/protocol.md §1「群组」）：声明的群组必须与
                    // 本接收端服务的群组完全一致；默认群组视为 ""。
                    let wanted = group.as_deref().filter(|g| !g.is_empty());
                    let served = self.cfg.group.normalized_name();
                    if wanted != served {
                        let reason = match served {
                            Some(g) => format!("group mismatch (this receiver serves \"{g}\")"),
                            None => {
                                "group mismatch (this receiver serves the default group)".to_owned()
                            }
                        };
                        let _ = self.send_to(
                            &tx,
                            &ControlMsg::Busy {
                                reason: reason.clone(),
                            },
                        );
                        self.emit(ServerEvent::Rejected { name, reason });
                        return;
                    }
                    // 口令群组：发一次性 nonce，等 Auth；三次心跳周期内没等到就断开。
                    if let Some(key) = self.cfg.group.key() {
                        let nonce = crate::auth::new_nonce();
                        if self
                            .send_to(
                                &tx,
                                &ControlMsg::Challenge {
                                    nonce: crate::auth::hex_encode(&nonce),
                                },
                            )
                            .is_err()
                        {
                            return;
                        }
                        // 质询不占用握手总超时之外的时间预算：沿用同一 deadline。
                        loop {
                            if self.stop.load(Ordering::SeqCst) {
                                return;
                            }
                            match fr.read_frame(&stream, tick) {
                                Ok(Some(ControlMsg::Auth { proof: proof_hex })) => {
                                    let ok = crate::auth::hex_decode(&proof_hex)
                                        .is_some_and(|p| crate::auth::verify(&key, &nonce, &p));
                                    if !ok {
                                        let reason = "wrong group password".to_owned();
                                        let _ = self.send_to(
                                            &tx,
                                            &ControlMsg::Busy {
                                                reason: reason.clone(),
                                            },
                                        );
                                        self.emit(ServerEvent::Rejected { name, reason });
                                        return;
                                    }
                                    break; // 认证通过 → 继续入会
                                }
                                Ok(Some(_)) => continue, // 质询期间其他消息：忽略
                                Ok(None) => {
                                    if clock.now_ns() >= deadline {
                                        return; // 认证超时：静默断开
                                    }
                                }
                                Err(_) => return,
                            }
                        }
                    }
                    // 设备准入（2026-11-01，接收端设备列表）：接收端只接受
                    // 被勾选的设备；`allow_all` 打开时接受所有设备（含新出现
                    // 的）。拒绝必须带原因——发送端要能显示"接收端未接收本
                    // 设备"，而不是让用户以为网络坏了。
                    if !self.admission_permits(&name) {
                        let reason = NOT_SELECTED_REASON.to_owned();
                        let _ = self.send_to(
                            &tx,
                            &ControlMsg::Busy {
                                reason: reason.clone(),
                            },
                        );
                        self.emit(ServerEvent::Rejected { name, reason });
                        return;
                    }
                    match self.admit(&name, tx.clone(), peer) {
                        Ok((id, resumed)) => {
                            let welcome = self.send_to(
                                &tx,
                                &ControlMsg::Welcome {
                                    session_id: id,
                                    udp_port: self.audio_port,
                                },
                            );
                            if welcome.is_err() {
                                // 客户端在握手期间消失：立即回收刚占的槽位。
                                self.leave(id, LeaveReason::Closed);
                                return;
                            }
                            session_id = id;
                            self.emit(ServerEvent::SourceJoined {
                                session_id: id,
                                name: name.clone(),
                                resumed,
                                peer,
                            });
                            break;
                        }
                        Err(reason) => {
                            let _ = self.send_to(
                                &tx,
                                &ControlMsg::Busy {
                                    reason: reason.clone(),
                                },
                            );
                            self.emit(ServerEvent::Rejected { name, reason });
                            return;
                        }
                    }
                }
                Ok(Some(_)) => continue, // 握手前其他消息：忽略，继续等 hello
                Ok(None) => {
                    if clock.now_ns() >= deadline {
                        return; // 握手超时：静默断开（尚未入会，无事件）
                    }
                }
                Err(_) => return, // EOF/错误/坏帧：未入会即断，无事件
            }
        }

        let id = session_id;

        // ---- 会话消息循环 ----
        loop {
            if self.stop.load(Ordering::SeqCst) {
                self.leave(id, LeaveReason::Closed);
                return;
            }
            match fr.read_frame(&stream, tick) {
                Ok(Some(msg)) => {
                    ka.on_recv(clock.now_ns());
                    match msg {
                        ControlMsg::Ping { t1_ns } => {
                            let _ = self.send_to(
                                &tx,
                                &ControlMsg::Pong {
                                    t1_ns,
                                    t4_ns: clock.now_ns(),
                                },
                            );
                        }
                        ControlMsg::Stats {
                            rtt_ms,
                            jitter_ms,
                            loss_pct,
                            buffered_ms,
                        } => self.emit(ServerEvent::StatsReported {
                            session_id: id,
                            rtt_ms,
                            jitter_ms,
                            loss_pct,
                            buffered_ms,
                        }),
                        ControlMsg::Bye { .. } => {
                            self.leave(id, LeaveReason::Bye);
                            let _ = stream.shutdown(std::net::Shutdown::Both);
                            return;
                        }
                        // Pong（对服务端保活 ping 的应答）：on_recv 已续命。
                        // MetaUpd/Welcome/Busy 方向相反或越权：忽略。
                        _ => {}
                    }
                }
                Ok(None) => {
                    let now = clock.now_ns();
                    match ka.tick(now, self.cfg.keepalive_idle, self.cfg.idle_timeout) {
                        TickAction::TimedOut => {
                            self.leave(id, LeaveReason::Timeout);
                            let _ = stream.shutdown(std::net::Shutdown::Both);
                            return;
                        }
                        TickAction::SendPing => {
                            let _ = self.send_to(&tx, &ControlMsg::Ping { t1_ns: now });
                            ka.on_ping_sent(now);
                        }
                        TickAction::Nothing => {}
                    }
                }
                Err(e) => {
                    let reason = if e.kind() == io::ErrorKind::UnexpectedEof {
                        LeaveReason::Closed
                    } else {
                        LeaveReason::Error
                    };
                    self.leave(id, reason);
                    return;
                }
            }
        }
    }

    /// Housekeeping: expire grace-period slots; on stop, release everything
    /// so connection writers exit through their closed channels.
    fn run_housekeeping(self: &Arc<Self>) {
        let tick = self.cfg.tick;
        let grace_ns = self.cfg.grace.as_nanos() as u64;
        loop {
            if self.stop.load(Ordering::SeqCst) {
                self.registry.lock().unwrap().slots.clear();
                return;
            }
            let now = self.cfg.clock.now_ns();
            let mut expired: Vec<(SourceId, String)> = Vec::new();
            {
                let mut reg = self.registry.lock().unwrap();
                for slot in reg.slots.iter_mut().flatten() {
                    if let SlotState::Grace { left_ns } = slot.state
                        && now.saturating_sub(left_ns) >= grace_ns
                    {
                        expired.push((slot.id, slot.name.clone()));
                    }
                }
                for (id, _) in &expired {
                    for entry in reg.slots.iter_mut() {
                        if entry.as_ref().is_some_and(|slot| slot.id == *id) {
                            *entry = None;
                        }
                    }
                }
            }
            for (id, name) in expired {
                self.emit(ServerEvent::SourceExpired {
                    session_id: id,
                    name,
                });
            }
            // Bounded bookkeeping for a long-lived receiver: reconnecting
            // senders must not grow the stream/thread lists without bound.
            self.reap_finished_threads();
            thread::sleep(tick);
        }
    }
}

/// RAII cleanup for one accepted connection: removes its socket from the
/// shutdown set on normal return *and* on unwind, so even a panicking reader
/// cannot leak one handle per reconnect.
struct ConnectionGuard {
    shared: Arc<ServerShared>,
    stream: Arc<TcpStream>,
}

impl Drop for ConnectionGuard {
    fn drop(&mut self) {
        self.shared.remove_stream(&self.stream);
    }
}

/// TCP control server (receiver role).
pub struct ControlServer {
    shared: Arc<ServerShared>,
    listener: Arc<TcpListener>,
    local_addr: SocketAddr,
    joiners: Mutex<Vec<JoinHandle<()>>>,
}

impl ControlServer {
    /// Bind the control listener and start serving. `audio_port` is echoed to
    /// clients in `welcome` so they know where to stream UDP audio; the host
    /// is responsible for having an [`crate::AudioSocket`] bound to it.
    pub fn bind(addr: SocketAddr, audio_port: u16, cfg: ServerConfig) -> io::Result<Self> {
        let listener = TcpListener::bind(addr)?;
        listener.set_nonblocking(true)?;
        let local_addr = listener.local_addr()?;
        let listener = Arc::new(listener);
        let (event_tx, events_rx) = mpsc::channel();
        let max_sources = cfg.max_sources.max(1);
        let shared = Arc::new(ServerShared {
            cfg,
            audio_port,
            registry: Mutex::new(Registry {
                slots: (0..max_sources).map(|_| None).collect(),
                next_id: 1,
            }),
            event_tx,
            events_rx: Mutex::new(events_rx),
            stop: AtomicBool::new(false),
            admission: Arc::new(Mutex::new(AdmissionPolicy::All)),
            streams: Mutex::new(Vec::new()),
            threads: Mutex::new(Vec::new()),
        });

        let accept_handle = {
            let shared = Arc::clone(&shared);
            let listener = Arc::clone(&listener);
            thread::spawn(move || {
                let tick = shared.cfg.tick;
                while !shared.stop.load(Ordering::SeqCst) {
                    match listener.accept() {
                        Ok((stream, peer)) => {
                            let _ = stream.set_nodelay(true);
                            let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
                            let stream = Arc::new(stream);
                            shared.streams.lock().unwrap().push(Arc::clone(&stream));
                            let shared2 = Arc::clone(&shared);
                            let handle = thread::spawn(move || {
                                let _guard = ConnectionGuard {
                                    shared: Arc::clone(&shared2),
                                    stream: Arc::clone(&stream),
                                };
                                shared2.run_connection(stream, peer);
                            });
                            shared.threads.lock().unwrap().push(handle);
                        }
                        Err(_) => thread::sleep(tick), // WouldBlock 或瞬时错误：下个 tick 重试
                    }
                }
            })
        };
        let housekeep_handle = {
            let shared = Arc::clone(&shared);
            thread::spawn(move || shared.run_housekeeping())
        };

        Ok(Self {
            shared,
            listener,
            local_addr,
            joiners: Mutex::new(vec![accept_handle, housekeep_handle]),
        })
    }

    /// The bound control address (useful when bound with port 0 in tests).
    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    /// Replace the per-device admission policy (接收端设备列表的勾选状态).
    ///
    /// Takes effect on the **next** `hello`: already-connected devices are not
    /// kicked, so unchecking a device stops new joins while its current stream
    /// keeps playing until the user disconnects it explicitly.
    pub fn set_admission(&self, policy: AdmissionPolicy) {
        *self.shared.admission.lock().unwrap() = policy;
    }

    /// Drain all events accumulated since the last call. Non-blocking; call
    /// at the host's UI/poll cadence. Only one consumer is supported.
    pub fn poll_events(&self) -> Vec<ServerEvent> {
        let rx = self.shared.events_rx.lock().unwrap();
        let mut out = Vec::new();
        while let Ok(ev) = rx.try_recv() {
            out.push(ev);
        }
        out
    }

    /// Push a `meta_upd` for one source to its client (display-only gain/mute
    /// echo, docs/protocol.md §1).
    pub fn push_meta(
        &self,
        session_id: SourceId,
        gain_db: f32,
        muted: bool,
    ) -> Result<(), ServerSendError> {
        let tx = {
            let reg = self.shared.registry.lock().unwrap();
            match reg.slots.iter().flatten().find(|s| s.id == session_id) {
                Some(Slot {
                    state: SlotState::Live { tx },
                    ..
                }) => tx.clone(),
                _ => return Err(ServerSendError::NoSession),
            }
        };
        self.shared
            .send_to(&tx, &ControlMsg::MetaUpd { gain_db, muted })
    }

    /// Kick a session: deliver `bye`, close its TCP connection and start the
    /// grace period for its slot. The client may reconnect within the grace
    /// window and resume the same `session_id`.
    pub fn drop_session(&self, session_id: SourceId, reason: &str) -> Result<(), ServerSendError> {
        let tx = {
            let reg = self.shared.registry.lock().unwrap();
            match reg.slots.iter().flatten().find(|s| s.id == session_id) {
                Some(Slot {
                    state: SlotState::Live { tx },
                    ..
                }) => tx.clone(),
                _ => return Err(ServerSendError::NoSession),
            }
        };
        let sent = self.shared.send_to(
            &tx,
            &ControlMsg::Bye {
                reason: reason.to_owned(),
            },
        );
        // 槽位转宽限并发出 Kicked 事件；读线程随后退出时 leave() 幂等，不会重复发。
        self.shared.leave(session_id, LeaveReason::Kicked);
        // 请求写线程 flush 后关闭连接。
        tx.send(OutMsg::CloseAfterFlush)
            .map_err(|_| ServerSendError::Closed)?;
        sent
    }

    /// Stop accepting, close every connection, and join all threads. Idempotent.
    pub fn shutdown(&self) {
        self.shared.stop.store(true, Ordering::SeqCst);
        // 中断所有阻塞中的 socket I/O。
        for s in self.shared.streams.lock().unwrap().drain(..) {
            let _ = s.shutdown(std::net::Shutdown::Both);
        }
        let _ = self.listener.set_nonblocking(true);
        // 先停 accept/housekeeper：之后不会再有新连接线程句柄入列。
        let joiners: Vec<_> = self.joiners.lock().unwrap().drain(..).collect();
        for h in joiners {
            let _ = h.join();
        }
        loop {
            let handles: Vec<_> = self.shared.threads.lock().unwrap().drain(..).collect();
            if handles.is_empty() {
                break;
            }
            for h in handles {
                let _ = h.join();
            }
        }
    }
}

impl Drop for ControlServer {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::time::Instant;

    /// 设备准入（2026-11-01，接收端设备列表）：只有被勾选的设备能入会，被拒的
    /// 连接必须收到带 `NOT_SELECTED_REASON` 的 busy，发送端据此显示"接收端未
    /// 接收本设备"；切回全部接收后，新设备又能进。
    #[test]
    fn admission_policy_rejects_unselected_devices_with_reason() {
        let cfg = ServerConfig {
            tick: Duration::from_millis(5),
            ..ServerConfig::default()
        };
        let server = ControlServer::bind(SocketAddr::from(([127, 0, 0, 1], 0)), 46001, cfg)
            .expect("bind ephemeral control port");
        let addr = server.local_addr();

        // 只允许 "客厅手机"。
        server.set_admission(AdmissionPolicy::Selected(
            ["客厅手机".to_owned()].into_iter().collect(),
        ));

        // 未勾选的设备：应被拒，且原因要能区分于"满了/口令错"。
        let mut c = TcpStream::connect(addr).expect("connect");
        c.write_all(
            &frame_control_msg(&ControlMsg::Hello {
                name: "陌生设备".into(),
                proto: PROTO_VERSION,
                group: None,
            })
            .unwrap(),
        )
        .unwrap();
        let mut fr = FrameReader::new();
        let msg = fr
            .read_frame(&c, Duration::from_secs(2))
            .expect("read reply");
        match msg {
            Some(ControlMsg::Busy { reason }) => {
                assert_eq!(reason, NOT_SELECTED_REASON, "拒绝原因必须是稳定 token")
            }
            other => panic!("expected busy(not-selected), got {other:?}"),
        }
        drop(c);

        // 已勾选的设备：应收到 welcome。
        let mut c = TcpStream::connect(addr).expect("connect");
        c.write_all(
            &frame_control_msg(&ControlMsg::Hello {
                name: "客厅手机".into(),
                proto: PROTO_VERSION,
                group: None,
            })
            .unwrap(),
        )
        .unwrap();
        let msg = fr
            .read_frame(&c, Duration::from_secs(2))
            .expect("read reply");
        assert!(
            matches!(msg, Some(ControlMsg::Welcome { .. })),
            "被勾选的设备必须能入会，实际 {msg:?}"
        );
        drop(c);

        // 切回全部接收：之前被拒的设备现在也能进。
        server.set_admission(AdmissionPolicy::All);
        let mut c = TcpStream::connect(addr).expect("connect");
        c.write_all(
            &frame_control_msg(&ControlMsg::Hello {
                name: "陌生设备".into(),
                proto: PROTO_VERSION,
                group: None,
            })
            .unwrap(),
        )
        .unwrap();
        let msg = fr
            .read_frame(&c, Duration::from_secs(2))
            .expect("read reply");
        assert!(
            matches!(msg, Some(ControlMsg::Welcome { .. })),
            "全部接收模式必须放行所有设备，实际 {msg:?}"
        );
        drop(c);
        server.shutdown();
    }

    #[test]
    fn admission_policy_semantics() {
        assert!(AdmissionPolicy::All.permits("任意设备"));
        let p = AdmissionPolicy::Selected(["A".to_owned()].into_iter().collect());
        assert!(p.permits("A"));
        assert!(!p.permits("B"));
    }

    /// A sender that reconnects for hours must not grow the server's socket
    /// and thread bookkeeping without bound, and the control port must be
    /// immediately rebindable after shutdown (UI stop → start).
    #[test]
    fn reconnect_storm_reaps_streams_threads_and_grace_slots() {
        let cfg = ServerConfig {
            tick: Duration::from_millis(5),
            grace: Duration::from_millis(50),
            ..ServerConfig::default()
        };
        let server = ControlServer::bind(SocketAddr::from(([127, 0, 0, 1], 0)), 46001, cfg)
            .expect("bind ephemeral control port");
        let addr = server.local_addr();

        for i in 0..30 {
            let mut c = TcpStream::connect(addr).expect("connect");
            let hello = frame_control_msg(&ControlMsg::Hello {
                name: format!("storm-{i}"),
                proto: PROTO_VERSION,
                group: None,
            })
            .unwrap();
            c.write_all(&hello).unwrap();
            let mut fr = FrameReader::new();
            let msg = fr
                .read_frame(&c, Duration::from_secs(2))
                .expect("read welcome");
            assert!(
                matches!(msg, Some(ControlMsg::Welcome { .. })),
                "cycle {i}: expected welcome, got {msg:?}"
            );
            drop(c);
            let _ = server.poll_events();

            let deadline = Instant::now() + Duration::from_secs(2);
            loop {
                let (streams, threads) = {
                    let s = server.shared.streams.lock().unwrap().len();
                    let t = server.shared.threads.lock().unwrap().len();
                    (s, t)
                };
                if streams == 0 && threads == 0 {
                    break;
                }
                assert!(
                    Instant::now() < deadline,
                    "cycle {i}: connection bookkeeping not reaped (streams={streams}, threads={threads})"
                );
                std::thread::sleep(Duration::from_millis(10));
            }
        }

        // Grace slots must be released by housekeeping, not linger forever.
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            let empty = server
                .shared
                .registry
                .lock()
                .unwrap()
                .slots
                .iter()
                .all(Option::is_none);
            if empty {
                break;
            }
            assert!(Instant::now() < deadline, "grace slots were never released");
            std::thread::sleep(Duration::from_millis(10));
        }
        let _ = server.poll_events();

        server.shutdown();
        drop(server);
        let reborn = ControlServer::bind(addr, 46001, ServerConfig::default())
            .expect("control port must be rebindable immediately after shutdown");
        reborn.shutdown();
    }
}
