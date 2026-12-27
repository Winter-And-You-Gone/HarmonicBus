//! TCP control server (receiver role). Behavior contract: docs/protocol.md §1.
//!
//! Owns: TCP accept, hello→welcome/busy session admission (source slots),
//! server-side keepalive (idle 10s → send ping; 15s without any inbound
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

use std::collections::{HashMap, HashSet};
use std::io;
use std::net::{IpAddr, SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use hb_core::control::{ControlMsg, PROTO_VERSION};
use hb_core::types::{MAX_SOURCES, SourceId};

use crate::clock::{Clock, SystemClock};
use crate::frame::{FrameReader, OutMsg, frame_control_msg};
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

/// Fixed window for per-IP password-auth failure rate limiting. A peer that
/// fails auth this many times inside the window gets `busy`("too many
/// attempts") without a challenge until the window expires.
const AUTH_FAIL_WINDOW: Duration = Duration::from_secs(60);
/// Auth failures per [`AUTH_FAIL_WINDOW`] tolerated per peer IP.
const AUTH_FAIL_LIMIT: u32 = 5;
/// Upper bound `shutdown` waits for the connection writers to flush queued
/// frames (e.g. a `bye` sent by `drop_session` right before shutdown). Real
/// wall clock: flushing is I/O, not fake-clock time.
const SHUTDOWN_FLUSH_CAP: Duration = Duration::from_millis(250);

/// Per-peer-IP auth failure bookkeeping (fixed window from the first failure).
struct AuthFailures {
    count: u32,
    window_start_ns: u64,
}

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
    /// Inbound silence after which the client is kicked. Contract: 15s
    /// (tightened from 30s for faster half-open TCP reclaim).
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
        stream: Arc<TcpStream>,
    },
    /// Slot reserved for a reconnecting client (same name resumes).
    Grace { left_ns: u64 },
}

struct AdmitOutcome {
    id: SourceId,
    generation: u64,
    resumed: bool,
    /// Preempted live connection to close outside the registry mutex.
    replaced: Option<(Sender<OutMsg>, Arc<TcpStream>)>,
}

struct Slot {
    id: SourceId,
    name: String,
    /// 最近一次 hello 的对端地址：加入事件要把它带给宿主（回环判定）。
    peer: Option<std::net::SocketAddr>,
    /// 连接代数：每次 admit 递增。读线程退出时只许结束「自己这一代」的
    /// 会话——防止 bye flush 窗口内同名重连的新会话被旧读线程的迟到
    /// leave 打回 Grace（误杀复用会话）。
    generation: u64,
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
    /// Per-peer-IP password-auth failures (rate limit, fixed 60s window).
    auth_failures: Mutex<HashMap<IpAddr, AuthFailures>>,
    /// Live connection-writer threads. `shutdown` bounded-waits on this so a
    /// `bye` queued right before shutdown is flushed, not truncated.
    writers_alive: AtomicU64,
    /// True while the TCP control listener is bound and accepting connections.
    /// Drops to false while rebuilding after a fatal accept error (e.g. IP
    /// change / OS socket teardown) or if the accept thread exits unexpectedly.
    listener_ready: AtomicBool,
    /// Number of times the TCP control listener was successfully rebound.
    listener_rebinds: AtomicU32,
    /// Current listener failure / rebuild reason (`None` when healthy).
    listener_error: Mutex<Option<String>>,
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

    /// Admission for one `hello`: resume a grace-period slot with the same
    /// name (same session id), preempt a still-live slot with the same name
    /// (half-open TCP / IP roam reconnect without hitting "sources full"),
    /// else take an empty slot, else report full.
    /// Returns an [`AdmitOutcome`]; the generation increments on **every**
    /// admit so a connection's reader thread can only end the session it was
    /// admitted into.
    fn admit(
        &self,
        name: &str,
        tx: Sender<OutMsg>,
        stream: Arc<TcpStream>,
        peer: std::net::SocketAddr,
    ) -> Result<AdmitOutcome, String> {
        let mut reg = self.registry.lock().unwrap();
        for slot in reg.slots.iter_mut().flatten() {
            if slot.name == name {
                slot.generation += 1;
                slot.peer = Some(peer);
                let prev = std::mem::replace(&mut slot.state, SlotState::Live { tx, stream });
                let replaced = match prev {
                    SlotState::Live { tx, stream } => Some((tx, stream)),
                    SlotState::Grace { .. } => None,
                };
                return Ok(AdmitOutcome {
                    id: slot.id,
                    generation: slot.generation,
                    resumed: true,
                    replaced,
                });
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
                    generation: 1,
                    state: SlotState::Live { tx, stream },
                });
                Ok(AdmitOutcome {
                    id,
                    generation: 1,
                    resumed: false,
                    replaced: None,
                })
            }
            None => Err("sources full".to_owned()),
        }
    }

    /// Transition the **given generation** of a live slot to grace and emit
    /// `SourceLeft`. No-op (and no event) if the slot already left (e.g. a
    /// kick got there first) — or if a newer generation took the slot over
    /// (same-name reconnect inside the bye-flush window): the stale reader's
    /// late exit must not push the resumed session back into grace.
    fn leave(&self, id: SourceId, reason: LeaveReason, generation: u64) {
        let mut reg = self.registry.lock().unwrap();
        for slot in reg.slots.iter_mut().flatten() {
            if slot.id == id {
                if slot.generation == generation
                    && let SlotState::Live { .. } = slot.state
                {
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

    /// Record one password-auth failure from `ip` (fixed window).
    fn note_auth_failure(&self, ip: IpAddr) {
        let now = self.cfg.clock.now_ns();
        let window_ns = AUTH_FAIL_WINDOW.as_nanos() as u64;
        let mut map = self.auth_failures.lock().unwrap();
        let entry = map.entry(ip).or_insert(AuthFailures {
            count: 0,
            window_start_ns: now,
        });
        if now.saturating_sub(entry.window_start_ns) >= window_ns {
            entry.count = 0;
            entry.window_start_ns = now;
        }
        entry.count += 1;
    }

    /// Whether `ip` has exhausted its auth-failure budget; a blocked peer is
    /// answered `busy`("too many attempts") without a challenge. Expired
    /// windows reset (deterministic, no sleeping).
    fn auth_blocked(&self, ip: IpAddr) -> bool {
        let now = self.cfg.clock.now_ns();
        let window_ns = AUTH_FAIL_WINDOW.as_nanos() as u64;
        let mut map = self.auth_failures.lock().unwrap();
        match map.get(&ip) {
            Some(entry) if now.saturating_sub(entry.window_start_ns) < window_ns => {
                entry.count >= AUTH_FAIL_LIMIT
            }
            // 无记录或窗口已过期：清掉旧账，放行。
            _ => {
                map.remove(&ip);
                false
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
        let _ = peer; // v1 不打日志；保留参数给宿主扩展（IP 已用于认证限速）
        let clock = &self.cfg.clock;
        let tick = self.cfg.tick;
        let mut ka = KeepaliveTracker::new(clock.now_ns());
        let mut fr = FrameReader::new();
        let (tx, rx) = mpsc::channel::<OutMsg>();
        // 写线程计数供 shutdown 的有界 flush 等待（server 侧专属；客户端走
        // frame::spawn_writer 即可）。
        self.writers_alive.fetch_add(1, Ordering::SeqCst);
        let conn_shared = Arc::clone(self);
        let writer_stream = Arc::clone(&stream);
        thread::spawn(move || {
            crate::frame::run_writer(writer_stream, rx);
            conn_shared.writers_alive.fetch_sub(1, Ordering::SeqCst);
        });

        // ---- 握手：群组校验 → (口令质询) → hello → welcome / busy ----
        let deadline = clock.now_ns() + self.cfg.handshake_timeout.as_nanos() as u64;
        let session_id: SourceId;
        let session_generation: u64;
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
                        // 线上统一只回 "group mismatch"：确切的群组名是本端配
                        // 置，不借 busy 文案外泄；细节只进宿主事件。
                        let _ = self.send_to(
                            &tx,
                            &ControlMsg::Busy {
                                reason: "group mismatch".to_owned(),
                            },
                        );
                        let detail = match served {
                            Some(g) => format!("group mismatch (this receiver serves \"{g}\")"),
                            None => {
                                "group mismatch (this receiver serves the default group)".to_owned()
                            }
                        };
                        self.emit(ServerEvent::Rejected {
                            name,
                            reason: detail,
                        });
                        return;
                    }
                    // 口令群组：发一次性 nonce，等 Auth；三次心跳周期内没等到就断开。
                    if let Some(key) = self.cfg.group.key() {
                        // 认证失败限速：本 IP 在窗口内失败次数用尽后不再发
                        // 质询（也不 sleep——直接回 busy 断开，保持确定性）。
                        if self.auth_blocked(peer.ip()) {
                            let reason = "too many attempts".to_owned();
                            let _ = self.send_to(&tx, &ControlMsg::Busy { reason });
                            self.emit(ServerEvent::Rejected {
                                name,
                                reason: "too many attempts".to_owned(),
                            });
                            return;
                        }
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
                                        self.note_auth_failure(peer.ip());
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
                                // 质询期间其他消息：忽略，但 deadline 不可被
                                // 持续供给的合法消息绕过。
                                Ok(Some(_)) => {
                                    if clock.now_ns() >= deadline {
                                        return;
                                    }
                                    continue;
                                }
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
                    match self.admit(&name, tx.clone(), Arc::clone(&stream), peer) {
                        Ok(outcome) => {
                            // 抢占了同名旧 Live 连接：锁外优雅关闭旧会话（通知
                            // 写线程退出并立即 shutdown 旧 socket，唤醒旧读线程；
                            // 旧读线程退出时因 generation 过期不会误杀新会话）。
                            if let Some((old_tx, old_stream)) = outcome.replaced {
                                let _ = old_tx.send(OutMsg::CloseAfterFlush);
                                let _ = old_stream.shutdown(std::net::Shutdown::Both);
                            }
                            let id = outcome.id;
                            let generation = outcome.generation;
                            let resumed = outcome.resumed;
                            let welcome = self.send_to(
                                &tx,
                                &ControlMsg::Welcome {
                                    session_id: id,
                                    udp_port: self.audio_port,
                                },
                            );
                            if welcome.is_err() {
                                // 客户端在握手期间消失：立即回收刚占的槽位。
                                self.leave(id, LeaveReason::Closed, generation);
                                return;
                            }
                            session_id = id;
                            session_generation = generation;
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
                // 握手前其他消息：忽略，继续等 hello——但 deadline 不可被
                // 持续供给的合法消息绕过（否则对端可以无限拖住连接）。
                Ok(Some(_)) => {
                    if clock.now_ns() >= deadline {
                        return;
                    }
                    continue;
                }
                Ok(None) => {
                    if clock.now_ns() >= deadline {
                        return; // 握手超时：静默断开（尚未入会，无事件）
                    }
                }
                Err(_) => return, // EOF/错误/坏帧：未入会即断，无事件
            }
        }

        let id = session_id;
        let my_generation = session_generation;

        // ---- 会话消息循环 ----
        loop {
            if self.stop.load(Ordering::SeqCst) {
                self.leave(id, LeaveReason::Closed, my_generation);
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
                            self.leave(id, LeaveReason::Bye, my_generation);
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
                            self.leave(id, LeaveReason::Timeout, my_generation);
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
                    self.leave(id, reason, my_generation);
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

/// RAII guard for the accept thread: if the thread unwinds or exits while
/// `stop` is still false, mark the listener unhealthy so the host/UI never
/// stays stuck in a fake "running" state.
struct AcceptThreadGuard {
    shared: Arc<ServerShared>,
}

impl Drop for AcceptThreadGuard {
    fn drop(&mut self) {
        if !self.shared.stop.load(Ordering::SeqCst) {
            self.shared.listener_ready.store(false, Ordering::SeqCst);
            let mut err = self.shared.listener_error.lock().unwrap();
            if err.is_none() {
                *err = Some("控制面监听线程异常退出".to_owned());
            }
            eprintln!("hb_net ctrl: accept thread exited unexpectedly");
        }
    }
}

/// Errors from `TcpListener::accept` that are normal / transient and do not
/// indicate a dead listener socket.
fn is_transient_accept_error(kind: io::ErrorKind) -> bool {
    matches!(
        kind,
        io::ErrorKind::WouldBlock
            | io::ErrorKind::Interrupted
            | io::ErrorKind::ConnectionAborted
            | io::ErrorKind::ConnectionReset
    )
}

/// Backoff schedule (ms) when rebuilding a dead TCP control listener.
const LISTENER_REBIND_BACKOFF_MS: [u64; 5] = [200, 500, 1000, 2000, 5000];

/// Sleep up to `dur` in `tick` slices, returning early if `stop` becomes true.
fn interruptible_sleep(stop: &AtomicBool, dur: Duration, tick: Duration) {
    let step = tick.max(Duration::from_millis(5));
    let mut remaining = dur;
    while remaining > Duration::ZERO && !stop.load(Ordering::SeqCst) {
        let slice = remaining.min(step);
        thread::sleep(slice);
        remaining = remaining.saturating_sub(slice);
    }
}

/// TCP control server (receiver role).
pub struct ControlServer {
    shared: Arc<ServerShared>,
    local_addr: SocketAddr,
    joiners: Mutex<Vec<JoinHandle<()>>>,
}

/// Bind a TCP listener with `SO_REUSEADDR` on Unix targets. 安卓上划掉应用
/// 杀死进程后，本端口上已建立的连接会在内核里停留 TIME_WAIT（约 60s），
/// 裸 rebind 报 `AddrInUse`——"没进程占用却端口被占用"的来源。Windows 保持
/// 裸 bind：其 `SO_REUSEADDR` 语义是允许静默共绑（端口劫持），不值得为
/// TIME_WAIT 开启。
pub fn bind_tcp_listener(addr: SocketAddr) -> io::Result<TcpListener> {
    #[cfg(unix)]
    {
        let sock = socket2::Socket::new(
            socket2::Domain::for_address(addr),
            socket2::Type::STREAM,
            Some(socket2::Protocol::TCP),
        )?;
        sock.set_reuse_address(true)?;
        sock.bind(&addr.into())?;
        sock.listen(128)?;
        Ok(sock.into())
    }
    #[cfg(not(unix))]
    {
        TcpListener::bind(addr)
    }
}

impl ControlServer {
    /// Bind the control listener and start serving. `audio_port` is echoed to
    /// clients in `welcome` so they know where to stream UDP audio; the host
    /// is responsible for having an [`crate::AudioSocket`] bound to it.
    pub fn bind(addr: SocketAddr, audio_port: u16, cfg: ServerConfig) -> io::Result<Self> {
        let listener = bind_tcp_listener(addr)?;
        listener.set_nonblocking(true)?;
        let local_addr = listener.local_addr()?;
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
            auth_failures: Mutex::new(HashMap::new()),
            writers_alive: AtomicU64::new(0),
            listener_ready: AtomicBool::new(true),
            listener_rebinds: AtomicU32::new(0),
            listener_error: Mutex::new(None),
        });

        let accept_handle = {
            let shared = Arc::clone(&shared);
            let bind_addr = local_addr;
            thread::spawn(move || {
                let _exit_guard = AcceptThreadGuard {
                    shared: Arc::clone(&shared),
                };
                let tick = shared.cfg.tick;
                // 并发连接上限（含握手中的未认证连接）：超限静默关闭——对方
                // 尚未证明自己值得一个帧，不给 busy，也不给它消耗写预算。
                let max_conns = shared.cfg.max_sources.max(1) * 4;
                let mut listener = Some(listener);
                let mut rebind_attempt: usize = 0;

                while !shared.stop.load(Ordering::SeqCst) {
                    if let Some(ref cur) = listener {
                        match cur.accept() {
                            Ok((stream, peer)) => {
                                let _ = stream.set_nodelay(true);
                                let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
                                enable_tcp_keepalive(&stream);
                                if shared.streams.lock().unwrap().len() >= max_conns {
                                    drop(stream);
                                    continue;
                                }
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
                            Err(e) if is_transient_accept_error(e.kind()) => {
                                thread::sleep(tick);
                            }
                            Err(e) => {
                                // 非瞬时错误（如 Android netd SOCK_DESTROY / 网卡切换
                                // 导致 listener 失效）：显式打日志、降级状态并重建监听，
                                // 绝不静默吞错空转。
                                eprintln!(
                                    "hb_net ctrl: listener accept failed on {bind_addr}: {e} (kind={:?}); rebuilding",
                                    e.kind()
                                );
                                shared.listener_ready.store(false, Ordering::SeqCst);
                                *shared.listener_error.lock().unwrap() =
                                    Some(format!("控制端口监听异常（{e}），正在自动恢复"));
                                listener = None;
                                rebind_attempt = 0;
                            }
                        }
                    } else {
                        let delay_ms = LISTENER_REBIND_BACKOFF_MS
                            [rebind_attempt.min(LISTENER_REBIND_BACKOFF_MS.len() - 1)];
                        interruptible_sleep(&shared.stop, Duration::from_millis(delay_ms), tick);
                        if shared.stop.load(Ordering::SeqCst) {
                            break;
                        }
                        // 若原绑定地址是具体 IP 且已失效，自动回退到 0.0.0.0:port。
                        let rebuilt = bind_tcp_listener(bind_addr).or_else(|e| {
                            if !bind_addr.ip().is_unspecified() {
                                let wildcard = SocketAddr::from(([0, 0, 0, 0], bind_addr.port()));
                                bind_tcp_listener(wildcard)
                            } else {
                                Err(e)
                            }
                        });
                        match rebuilt.and_then(|l| {
                            l.set_nonblocking(true)?;
                            Ok(l)
                        }) {
                            Ok(new_listener) => {
                                let new_addr = new_listener.local_addr().unwrap_or(bind_addr);
                                let rebinds =
                                    shared.listener_rebinds.fetch_add(1, Ordering::SeqCst) + 1;
                                shared.listener_ready.store(true, Ordering::SeqCst);
                                *shared.listener_error.lock().unwrap() = None;
                                eprintln!(
                                    "hb_net ctrl: listener rebuilt on {new_addr} (rebinds={rebinds})"
                                );
                                listener = Some(new_listener);
                                rebind_attempt = 0;
                            }
                            Err(e) => {
                                rebind_attempt = rebind_attempt.saturating_add(1);
                                eprintln!(
                                    "hb_net ctrl: listener rebuild failed on {bind_addr} (attempt {rebind_attempt}): {e}"
                                );
                                *shared.listener_error.lock().unwrap() =
                                    Some(format!("控制端口重建失败（{e}），持续重试中"));
                            }
                        }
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
            local_addr,
            joiners: Mutex::new(vec![accept_handle, housekeep_handle]),
        })
    }

    /// The bound control address (useful when bound with port 0 in tests).
    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    /// Whether the TCP control listener is currently bound and accepting.
    /// Returns `false` while rebuilding after a fatal accept error or after
    /// shutdown.
    pub fn is_listener_healthy(&self) -> bool {
        !self.shared.stop.load(Ordering::SeqCst)
            && self.shared.listener_ready.load(Ordering::SeqCst)
    }

    /// Current listener failure/rebuild reason, if unhealthy (`None` when healthy).
    pub fn listener_error(&self) -> Option<String> {
        self.shared.listener_error.lock().unwrap().clone()
    }

    /// Number of times the TCP control listener has been rebuilt since bind.
    pub fn listener_rebinds(&self) -> u32 {
        self.shared.listener_rebinds.load(Ordering::Relaxed)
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
                    state: SlotState::Live { tx, .. },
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
        let (tx, generation) = {
            let reg = self.shared.registry.lock().unwrap();
            match reg.slots.iter().flatten().find(|s| s.id == session_id) {
                Some(Slot {
                    state: SlotState::Live { tx, .. },
                    generation,
                    ..
                }) => (tx.clone(), *generation),
                _ => return Err(ServerSendError::NoSession),
            }
        };
        let sent = self.shared.send_to(
            &tx,
            &ControlMsg::Bye {
                reason: reason.to_owned(),
            },
        );
        // 槽位转宽限并发出 Kicked 事件；读线程随后退出时 leave() 只认自己那
        // 一代，宽限窗口内的同名重连不会被误杀。
        self.shared
            .leave(session_id, LeaveReason::Kicked, generation);
        // 请求写线程 flush 后关闭连接。
        tx.send(OutMsg::CloseAfterFlush)
            .map_err(|_| ServerSendError::Closed)?;
        sent
    }

    /// Stop accepting, close every connection, and join all threads.
    /// Idempotent.
    ///
    /// Teardown order (docs/protocol.md §1「v2 库内处理」): queued frames —
    /// in particular a `bye` sent by `drop_session` right before shutdown —
    /// get a bounded flush window first, then residual sockets are force-closed.
    pub fn shutdown(&self) {
        self.shared.stop.store(true, Ordering::SeqCst);
        // 1) 每个在会话中的写线程收到 CloseAfterFlush：把它前面排队的帧写完
        //    再全双工关闭（通道本身在槽位回收后也会 drain，这只是加速收敛）。
        for slot in self.shared.registry.lock().unwrap().slots.iter().flatten() {
            if let SlotState::Live { tx, .. } = &slot.state {
                let _ = tx.send(OutMsg::CloseAfterFlush);
            }
        }
        // 2) 有界等待写线程退出（真实墙钟）：正常回环亚毫秒；写线程卡死时
        //    至多吃掉这个上限，不会无限拖住宿主。
        let flush_deadline = Instant::now() + SHUTDOWN_FLUSH_CAP;
        while self.shared.writers_alive.load(Ordering::SeqCst) > 0
            && Instant::now() < flush_deadline
        {
            thread::sleep(Duration::from_millis(2));
        }
        // 3) 残余连接（握手中 / 卡死的 writer）强制中断。
        for s in self.shared.streams.lock().unwrap().drain(..) {
            let _ = s.shutdown(std::net::Shutdown::Both);
        }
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

/// Best-effort OS TCP SO_KEEPALIVE so half-open dead sockets are also probed
/// by the kernel stack even before the application-level keepalive fires.
fn enable_tcp_keepalive(stream: &TcpStream) {
    let sock = socket2::SockRef::from(stream);
    let ka = socket2::TcpKeepalive::new()
        .with_time(Duration::from_secs(crate::KEEPALIVE_SECS))
        .with_interval(Duration::from_secs(2));
    let _ = sock.set_tcp_keepalive(&ka);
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

    /// 同名重连抢占 Live 槽位：即使 max_sources 已满，也不会误报 "sources full"，
    /// 且复用原 session_id（resumed=true）、优雅关闭旧连接、更新 peer。
    #[test]
    fn same_name_reconnect_preempts_live_slot_even_when_full() {
        let cfg = ServerConfig {
            max_sources: 1,
            tick: Duration::from_millis(5),
            ..ServerConfig::default()
        };
        let server = ControlServer::bind(SocketAddr::from(([127, 0, 0, 1], 0)), 46001, cfg)
            .expect("bind ephemeral control port");
        let addr = server.local_addr();

        // 第一条连接占满唯一的槽位。
        let mut c1 = TcpStream::connect(addr).expect("connect c1");
        let hello = frame_control_msg(&ControlMsg::Hello {
            name: "phone-a".into(),
            proto: PROTO_VERSION,
            group: None,
        })
        .unwrap();
        c1.write_all(&hello).unwrap();
        let mut fr1 = FrameReader::new();
        let id1 = match fr1.read_frame(&c1, Duration::from_secs(2)).unwrap() {
            Some(ControlMsg::Welcome { session_id, .. }) => session_id,
            other => panic!("expected welcome for c1, got {other:?}"),
        };

        // 异名连接仍应被 "sources full" 拒绝。
        let mut other = TcpStream::connect(addr).expect("connect other");
        other
            .write_all(
                &frame_control_msg(&ControlMsg::Hello {
                    name: "phone-b".into(),
                    proto: PROTO_VERSION,
                    group: None,
                })
                .unwrap(),
            )
            .unwrap();
        let mut fr_other = FrameReader::new();
        match fr_other.read_frame(&other, Duration::from_secs(2)).unwrap() {
            Some(ControlMsg::Busy { reason }) => assert_eq!(reason, "sources full"),
            msg => panic!("expected busy(sources full), got {msg:?}"),
        }
        drop(other);

        // 同名新连接抢占旧 Live 槽位：必须复用 id1 且 resumed=true。
        let mut c2 = TcpStream::connect(addr).expect("connect c2");
        let c2_local = c2.local_addr().unwrap();
        c2.write_all(&hello).unwrap();
        let mut fr2 = FrameReader::new();
        let id2 = match fr2.read_frame(&c2, Duration::from_secs(2)).unwrap() {
            Some(ControlMsg::Welcome { session_id, .. }) => session_id,
            msg => panic!("expected welcome for preempting c2, got {msg:?}"),
        };
        assert_eq!(id2, id1, "同名抢占必须复用原 session_id");

        // 旧连接应被主动关闭（读返回 Err/EOF）。
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut c1_closed = false;
        while Instant::now() < deadline {
            if fr1.read_frame(&c1, Duration::from_millis(50)).is_err() {
                c1_closed = true;
                break;
            }
        }
        assert!(c1_closed, "被抢占的旧 Live 连接必须被优雅关闭");

        // 事件流中应出现 resumed=true 且带 c2 新 peer 的 SourceJoined，且不能因
        // 旧读线程迟到退出而发出 SourceLeft 把新会话打回 Grace。
        let mut saw_preempt_join = false;
        let mut saw_source_left = false;
        let deadline = Instant::now() + Duration::from_millis(500);
        while Instant::now() < deadline {
            for ev in server.poll_events() {
                match ev {
                    ServerEvent::SourceJoined {
                        session_id,
                        name,
                        resumed,
                        peer,
                    } if resumed && name == "phone-a" => {
                        assert_eq!(session_id, id1);
                        assert_eq!(peer, c2_local);
                        saw_preempt_join = true;
                    }
                    ServerEvent::SourceLeft { .. } => saw_source_left = true,
                    _ => {}
                }
            }
            if saw_preempt_join {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(saw_preempt_join, "必须发出 resumed=true 的 SourceJoined");
        assert!(
            !saw_source_left,
            "旧连接被抢占关闭不得发出 SourceLeft 误杀新会话"
        );

        // 新会话仍处于 Live，能正常接收 meta_upd。
        server
            .push_meta(id2, -3.0, false)
            .expect("new session must stay live");
        match fr2.read_frame(&c2, Duration::from_secs(2)).unwrap() {
            Some(ControlMsg::MetaUpd { gain_db, muted }) => {
                assert_eq!(gain_db, -3.0);
                assert!(!muted);
            }
            msg => panic!("expected MetaUpd on c2, got {msg:?}"),
        }

        drop(c2);
        drop(c1);
        server.shutdown();
    }

    /// 抢占后旧代读线程迟到调用 leave() 必须是空操作，不得误杀新代会话；
    /// 只有新代自己的 leave() 才能把槽位转入 Grace。
    #[test]
    fn stale_generation_leave_does_not_kill_preempted_session() {
        let server = ControlServer::bind(
            SocketAddr::from(([127, 0, 0, 1], 0)),
            46001,
            ServerConfig {
                max_sources: 1,
                tick: Duration::from_millis(5),
                ..ServerConfig::default()
            },
        )
        .expect("bind ephemeral control port");
        let addr = server.local_addr();

        let s1 = Arc::new(TcpStream::connect(addr).unwrap());
        let s2 = Arc::new(TcpStream::connect(addr).unwrap());
        let (tx1, _rx1) = mpsc::channel();
        let (tx2, _rx2) = mpsc::channel();
        let peer1 = SocketAddr::from(([192, 168, 1, 10], 50001));
        let peer2 = SocketAddr::from(([192, 168, 1, 20], 50002));

        let a1 = server
            .shared
            .admit("roam-dev", tx1, Arc::clone(&s1), peer1)
            .expect("admit gen1");
        assert!(!a1.resumed);
        assert_eq!(a1.generation, 1);
        assert!(a1.replaced.is_none());

        let a2 = server
            .shared
            .admit("roam-dev", tx2, Arc::clone(&s2), peer2)
            .expect("preempt gen2");
        assert!(a2.resumed);
        assert_eq!(a2.id, a1.id);
        assert_eq!(a2.generation, 2);
        assert!(a2.replaced.is_some(), "抢占 Live 槽位必须返回旧连接句柄");

        // 模拟旧代读线程迟到退出：必须无事件且槽位仍为 Live gen=2。
        server
            .shared
            .leave(a1.id, LeaveReason::Timeout, a1.generation);
        assert!(
            server
                .poll_events()
                .into_iter()
                .all(|e| !matches!(e, ServerEvent::SourceLeft { .. })),
            "旧代 leave 不得发出 SourceLeft"
        );
        {
            let reg = server.shared.registry.lock().unwrap();
            let slot = reg.slots[0].as_ref().expect("slot must remain occupied");
            assert_eq!(slot.generation, 2);
            assert_eq!(slot.peer, Some(peer2));
            assert!(matches!(slot.state, SlotState::Live { .. }));
        }

        // 新代自己的 leave：正常转 Grace 并发出 SourceLeft。
        server.shared.leave(a2.id, LeaveReason::Bye, a2.generation);
        let left = server
            .poll_events()
            .into_iter()
            .find(|e| matches!(e, ServerEvent::SourceLeft { .. }));
        assert_eq!(
            left,
            Some(ServerEvent::SourceLeft {
                session_id: a2.id,
                name: "roam-dev".to_owned(),
                reason: LeaveReason::Bye,
            })
        );
        {
            let reg = server.shared.registry.lock().unwrap();
            let slot = reg.slots[0].as_ref().expect("slot must be in grace");
            assert!(matches!(slot.state, SlotState::Grace { .. }));
        }

        server.shutdown();
    }

    /// 回归（安卓真机报告）：划掉应用杀死进程后，已建立连接在监听端口上进
    /// 入 TIME_WAIT（Linux ~60s），裸 rebind 报 AddrInUse，UI 显示"端口被占
    /// 用"却查无进程。用回环连接让服务端先关制造同样的 TIME_WAIT，证明裸
    /// bind 确实被挡（Linux 语义），再断言 [`bind_tcp_listener`] 立即成功。
    #[test]
    fn rebind_over_time_wait() {
        use std::io::Read;

        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let mut client = std::net::TcpStream::connect(addr).unwrap();
        let (server_conn, _) = listener.accept().unwrap();
        // 服务端先关（FIN #1），客户端读到 EOF 再关（FIN #2）——
        // 主动关闭方是服务端，TIME_WAIT 落在监听端口上。
        drop(server_conn);
        drop(listener);
        let mut buf = [0u8; 64];
        while matches!(client.read(&mut buf), Ok(n) if n > 0) {}
        drop(client);

        // 等 TIME_WAIT 真正挂上：Linux 上裸 bind 失败即为信号。本机实测
        // Windows 不拦 TIME_WAIT 上的裸 bind（探针恒成功），故探针仅限
        // Linux；Windows 走到这里的正题断言只验证不回归。
        #[cfg(target_os = "linux")]
        {
            let deadline = Instant::now() + Duration::from_secs(2);
            loop {
                match std::net::TcpListener::bind(addr) {
                    Err(_) => break,
                    Ok(probe) => {
                        drop(probe);
                        assert!(Instant::now() < deadline, "TIME_WAIT never materialized");
                        std::thread::sleep(Duration::from_millis(5));
                    }
                }
            }
        }

        let server = ControlServer::bind(addr, 46001, ServerConfig::default())
            .expect("SO_REUSEADDR listener must rebind immediately over TIME_WAIT");
        server.shutdown();
    }

    #[test]
    fn listener_health_reflects_bind_and_shutdown() {
        let server = ControlServer::bind(
            SocketAddr::from(([127, 0, 0, 1], 0)),
            46001,
            ServerConfig::default(),
        )
        .expect("bind ephemeral control port");
        assert!(server.is_listener_healthy());
        assert_eq!(server.listener_error(), None);
        assert_eq!(server.listener_rebinds(), 0);
        server.shutdown();
        assert!(!server.is_listener_healthy());
    }

    #[test]
    fn accept_error_classification_distinguishes_transient_and_fatal() {
        assert!(is_transient_accept_error(io::ErrorKind::WouldBlock));
        assert!(is_transient_accept_error(io::ErrorKind::Interrupted));
        assert!(is_transient_accept_error(io::ErrorKind::ConnectionAborted));
        assert!(is_transient_accept_error(io::ErrorKind::ConnectionReset));

        assert!(!is_transient_accept_error(io::ErrorKind::InvalidInput));
        assert!(!is_transient_accept_error(io::ErrorKind::NotConnected));
        assert!(!is_transient_accept_error(io::ErrorKind::BrokenPipe));
        assert!(!is_transient_accept_error(io::ErrorKind::Other));
    }
}
