//! UDP-broadcast discovery (docs/protocol.md §0.1, 2026-10-27 裁定;
//! 群组隔离 2026-10-28 裁定; mDNS 移除 2026-11-01).
//!
//! This is now the **only** discovery channel. mDNS was tried first and
//! removed after field measurement showed it never resolved a single receiver
//! on the target networks: APs filter multicast, some phones need a
//! MulticastLock (and vendors ignore it), corporate Wi-Fi blocks 224.0.0.251
//! entirely. Broadcast on the local L2 segment survives all of that
//! (broadcast is flooded like ARP, not snooped like multicast), so the
//! receiver answers a one-shot discovery probe here:
//!
//! ```text
//! sender ── DISCOVER (UDP broadcast 255.255.255.255:46002) ──▶ receivers
//! sender ◀── ANNOUNCE (unicast to the sender's source address) ── receivers
//! ```
//!
//! The reply carries the receiver's control TCP port so the UI can connect
//! without any other channel. Senders additionally unicast the probe to
//! receivers they already know ([probe_with_unicast]): that keeps an
//! already-discovered device alive even when every broadcast round is lost.
//!
//! # Group isolation (docs/protocol.md §0.1「群组」)
//!
//! Every packet is either **v1** (the original layout, group = 默认群组) or
//! **v2** (adds a one-byte format tag + 8-byte group id, see [`crate::auth`]):
//!
//! * DISCOVER v1 = 8 B (`magic kind 000`); v2 = 14 B (`magic kind fmt=1 gid`).
//!   Unambiguous by length + the fmt byte (v1 reserved bytes are all zero).
//! * ANNOUNCE v1 = `magic kind port reserved00 name_len name`; v2 = `magic
//!   kind port fmt=1 gid name_len name` — the v2 format tag sits in the
//!   first reserved byte v1 requires to be zero, so both stay decodable.
//!
//! A responder answers **only same-group probes** and mirrors the probe
//! format (v1 probe → v1 announce, v2 probe → v2 announce); a prober accepts
//! **only announces matching the group it probed for**. Other groups'
//! devices are therefore invisible to each other on this channel even
//! without the sender-side filter.
//!
//! The wire format is little-endian integers. Unknown kinds/versions are
//! ignored, so v3 can extend in place.

use std::io;
use std::net::{IpAddr, SocketAddr, ToSocketAddrs, UdpSocket};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use crate::auth::{GID_LEN, gid_hex, optional_gid};

/// UDP port the receiver's responder binds and the sender's probe targets.
pub const BROADCAST_PORT: u16 = 46002;

const MAGIC: &[u8; 4] = b"HBD1";
const KIND_DISCOVER: u8 = 1;
const KIND_ANNOUNCE: u8 = 2;
/// Sender presence beacon (2026-11-01, 接收端设备列表): a sender broadcasts
/// "I can send here" so a receiver can list devices **before** any of them
/// connect. Same direction as the working path (sender → network), so it is
/// unaffected by the inbound-broadcast filtering that plagues receivers.
const KIND_SENDER_BEACON: u8 = 4;
/// Receiver→sender invitation ("connect to me now"), unicast to the source
/// address the sender's beacon came from.
///
/// This is what makes "点一下这台设备就开始收它的音频" possible without
/// reversing the audio path: the receiver only *asks*, and the sender still
/// opens the TCP control connection in the proven direction.
const KIND_RECEIVER_WANTED: u8 = 5;
/// Format tag carried in the first reserved byte: 0 = v1 (默认群组), 1 = v2.
const FMT_V1: u8 = 0;
const FMT_V2: u8 = 1;
/// Name longer than one DNS label is not useful (probe replies stay tiny).
const MAX_NAME_LEN: usize = 63;
/// One v2 announcement datagram bound: magic+kind+port+fmt+gid+len+name.
const MAX_PACKET: usize = 4 + 1 + 2 + 1 + GID_LEN + 1 + MAX_NAME_LEN;

/// A receiver that answered a discovery probe.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BroadcastEndpoint {
    /// Display name from the announce payload.
    pub name: String,
    /// Receiver control TCP address (`ip:ctrl_port`), ip taken from the UDP
    /// source address (never from the payload) so NAT/多网卡 stays sane.
    pub ctrl_addr: SocketAddr,
}

/// A sender that beacons its presence on this segment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SenderBeacon {
    /// Device display name (this is also the source identity after `hello`).
    pub name: String,
    /// Source IP of the beacon — the address the sender will connect from.
    pub ip: IpAddr,
    /// Full source address of the beacon (ip + its ephemeral port). The
    /// receiver unicasts its invitation here.
    pub from: SocketAddr,
    /// No beacon for a while: probably gone, show it greyed out.
    pub stale: bool,
}

/// Internal record of one beaconed sender.
#[derive(Debug, Clone)]
struct BeaconEntry {
    name: String,
    /// 播报的源地址（含端口）：接收端的邀请要单播回这个端口，
    /// 而不是 46002——那是接收端自己的端口。
    from: SocketAddr,
    seen_at: Instant,
}

/// One decoded discovery datagram. `gid == None` = 默认群组 (v1 packet).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DiscoveryPacket {
    /// "Any receivers here?" from a sender, asking for `gid`'s group.
    Discover {
        /// Probed group; `None` = 默认群组.
        gid: Option<[u8; GID_LEN]>,
    },
    /// Receiver answer: display name + control TCP port + announcing group.
    Announce {
        /// Announcing group; `None` = 默认群组.
        gid: Option<[u8; GID_LEN]>,
        /// Display name (TXT `name` equivalent).
        name: String,
        /// Control TCP port (46000 in v1).
        ctrl_port: u16,
    },
    /// Sender presence beacon: "this device can send audio in `gid`'s group".
    ///
    /// Broadcast repeatedly while the sender page is open, so a receiver can
    /// show a device list *before* anyone connects. Carries no address: the
    /// receiver takes the source IP, and the control port is the receiver's,
    /// not the sender's.
    SenderBeacon {
        /// Announcing group; `None` = 默认群组.
        gid: Option<[u8; GID_LEN]>,
        /// Device display name (also the source identity after `hello`).
        name: String,
    },
    /// Receiver invitation: "connect to me". Unicast to a beaconing sender.
    ReceiverWanted {
        /// Receiver's served group; `None` = 默认群组.
        gid: Option<[u8; GID_LEN]>,
        /// Receiver's control TCP port (the sender dials `source_ip:ctrl_port`).
        ctrl_port: u16,
    },
}

/// Encode a DISCOVER probe. `None` emits the legacy 8-byte v1 packet
/// (default group); `Some(gid)` emits the 14-byte v2 packet.
pub fn encode_discover(gid: Option<[u8; GID_LEN]>) -> Vec<u8> {
    let mut buf = Vec::with_capacity(4 + 1 + 1 + GID_LEN);
    buf.extend_from_slice(MAGIC);
    buf.push(KIND_DISCOVER);
    match gid {
        None => buf.extend_from_slice(&[FMT_V1, 0, 0]),
        Some(gid) => {
            buf.push(FMT_V2);
            buf.extend_from_slice(&gid);
        }
    }
    buf
}

/// Encode an ANNOUNCE reply (name truncated/DNS-safe by the caller if needed).
/// `None` = legacy v1 layout; `Some(gid)` = v2 layout with the group id.
pub fn encode_announce(name: &str, ctrl_port: u16, gid: Option<[u8; GID_LEN]>) -> Vec<u8> {
    let name = truncate_name(name);
    let mut buf = Vec::with_capacity(MAX_PACKET);
    buf.extend_from_slice(MAGIC);
    buf.push(KIND_ANNOUNCE);
    buf.extend_from_slice(&ctrl_port.to_le_bytes());
    match gid {
        None => {
            buf.extend_from_slice(&[FMT_V1, 0]);
            buf.push(name.len() as u8);
        }
        Some(gid) => {
            buf.push(FMT_V2);
            buf.extend_from_slice(&gid);
            buf.push(name.len() as u8);
        }
    }
    buf.extend_from_slice(name);
    buf
}

/// Encode a sender presence beacon: magic kind fmt [gid] name_len name.
///
/// No port field: the receiver already knows its own control port, and the
/// sender's UDP source address is what the receiver records.
pub fn encode_sender_beacon(name: &str, gid: Option<[u8; GID_LEN]>) -> Vec<u8> {
    let name = truncate_name(name);
    let mut buf = Vec::with_capacity(6 + GID_LEN + 1 + MAX_NAME_LEN);
    buf.extend_from_slice(MAGIC);
    buf.push(KIND_SENDER_BEACON);
    match gid {
        None => buf.push(FMT_V1),
        Some(gid) => {
            buf.push(FMT_V2);
            buf.extend_from_slice(&gid);
        }
    }
    buf.push(name.len() as u8);
    buf.extend_from_slice(name);
    buf
}

/// Encode a receiver invitation: magic kind fmt [gid] ctrl_port.
pub fn encode_receiver_wanted(ctrl_port: u16, gid: Option<[u8; GID_LEN]>) -> Vec<u8> {
    let mut buf = Vec::with_capacity(4 + 1 + 1 + GID_LEN + 2);
    buf.extend_from_slice(MAGIC);
    buf.push(KIND_RECEIVER_WANTED);
    match gid {
        None => buf.push(FMT_V1),
        Some(gid) => {
            buf.push(FMT_V2);
            buf.extend_from_slice(&gid);
        }
    }
    buf.extend_from_slice(&ctrl_port.to_le_bytes());
    buf
}

/// Decode one datagram; `None` for anything that is not a known discovery
/// version. v1/v2 are distinguished by the fmt byte that v1 requires to be
/// zero (DISCOVER additionally by length).
pub fn decode(buf: &[u8]) -> Option<DiscoveryPacket> {
    if buf.len() < 5 || &buf[..4] != MAGIC {
        return None;
    }
    match buf[4] {
        KIND_RECEIVER_WANTED => {
            let (gid, port_at) = match *buf.get(5)? {
                FMT_V1 => (None, 6),
                FMT_V2 => {
                    let gid: [u8; GID_LEN] = buf.get(6..6 + GID_LEN)?.try_into().ok()?;
                    (Some(gid), 6 + GID_LEN)
                }
                _ => return None,
            };
            let port = u16::from_le_bytes([*buf.get(port_at)?, *buf.get(port_at + 1)?]);
            Some(DiscoveryPacket::ReceiverWanted {
                gid,
                ctrl_port: port,
            })
        }
        KIND_SENDER_BEACON => {
            // fmt at 5; v2 adds the 8-byte gid; then name_len + name.
            let (gid, len_at) = match *buf.get(5)? {
                FMT_V1 => (None, 6),
                FMT_V2 => {
                    let gid: [u8; GID_LEN] = buf.get(6..6 + GID_LEN)?.try_into().ok()?;
                    (Some(gid), 6 + GID_LEN)
                }
                _ => return None,
            };
            let name_len = *buf.get(len_at)? as usize;
            let start = len_at + 1;
            let name = std::str::from_utf8(buf.get(start..start + name_len)?)
                .ok()?
                .to_owned();
            Some(DiscoveryPacket::SenderBeacon { gid, name })
        }
        KIND_DISCOVER => {
            if buf.len() == 8 {
                return Some(DiscoveryPacket::Discover { gid: None });
            }
            if buf.len() == 4 + 1 + 1 + GID_LEN && buf[5] == FMT_V2 {
                let gid: [u8; GID_LEN] = buf[6..6 + GID_LEN].try_into().ok()?;
                return Some(DiscoveryPacket::Discover { gid: Some(gid) });
            }
            None
        }
        KIND_ANNOUNCE => {
            // 入口只保 len>=5：port(2)+fmt(1) 的头部索引必须自证够长，否则
            // 一个 5–7 字节的 kind=2 噪声包就能把响应器线程打出越界 panic。
            if buf.len() < 8 {
                return None;
            }
            let ctrl_port = u16::from_le_bytes([buf[5], buf[6]]);
            match buf[7] {
                FMT_V1 => {
                    // magic 4 + kind 1 + port 2 + reserved 2 + name_len 1
                    if buf.len() < 10 {
                        return None;
                    }
                    let name_len = buf[9] as usize;
                    if buf.len() < 10 + name_len {
                        return None;
                    }
                    let name = std::str::from_utf8(&buf[10..10 + name_len])
                        .ok()?
                        .to_owned();
                    Some(DiscoveryPacket::Announce {
                        gid: None,
                        name,
                        ctrl_port,
                    })
                }
                FMT_V2 => {
                    // magic 4 + kind 1 + port 2 + fmt 1 + gid 8 + name_len 1
                    if buf.len() < 17 {
                        return None;
                    }
                    let gid: [u8; GID_LEN] = buf[8..8 + GID_LEN].try_into().ok()?;
                    let name_len = buf[16] as usize;
                    if buf.len() < 17 + name_len {
                        return None;
                    }
                    let name = std::str::from_utf8(&buf[17..17 + name_len])
                        .ok()?
                        .to_owned();
                    Some(DiscoveryPacket::Announce {
                        gid: Some(gid),
                        name,
                        ctrl_port,
                    })
                }
                _ => None,
            }
        }
        _ => None,
    }
}

/// Sender-side presence beacon: broadcasts "I can send audio in this group"
/// every [`BEACON_INTERVAL`] so receivers can list devices before any of them
/// connect (接收端设备列表), and listens on the **same ephemeral socket** for a
/// receiver's [`DiscoveryPacket::ReceiverWanted`] invitation.
///
/// Listening on the beacon socket (not on [`BROADCAST_PORT`]) is deliberate:
/// receivers own 46002, so a sender that bound it would collide with a
/// receiver running in the same process. The reply travels unicast back to
/// this socket's address, which the receiver learned from the beacon.
pub struct SenderPresence {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
    /// Bound beacon socket: also the address a receiver's invitation arrives at.
    local: SocketAddr,
    /// Receivers that asked us to connect, newest last.
    wanted: Arc<std::sync::Mutex<Vec<WantedInvite>>>,
}

/// One receiver invitation observed by [`SenderPresence`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WantedInvite {
    /// Receiver control address, ready for `ControlClient::start`.
    pub ctrl_addr: SocketAddr,
    /// When the invitation arrived (used to ignore stale ones).
    pub at: Instant,
}

/// How often a sender re-beacons. Two seconds: fast enough that a receiver's
/// list appears almost immediately, slow enough to be negligible traffic.
pub const BEACON_INTERVAL: Duration = Duration::from_secs(2);

impl SenderPresence {
    /// Start beaconing `name` for `group` (`None`/`""` = 默认群组).
    pub fn start(name: &str, group: Option<&str>) -> io::Result<Self> {
        let gid = group.and_then(optional_gid);
        let packet = encode_sender_beacon(name, gid);
        // Bind ephemeral so several senders can run on one machine.
        let socket = UdpSocket::bind((std::net::Ipv4Addr::UNSPECIFIED, 0))?;
        socket.set_broadcast(true)?;
        // Short read slice: the loop interleaves "send beacon" and "drain
        // invitations", so Ctrl-less drop stays responsive.
        socket.set_read_timeout(Some(Duration::from_millis(50)))?;
        // 先取地址再 move 进线程：这就是接收端邀请的目标地址。
        let local = socket.local_addr()?;
        let stop = Arc::new(AtomicBool::new(false));
        let wanted: Arc<std::sync::Mutex<Vec<WantedInvite>>> =
            Arc::new(std::sync::Mutex::new(Vec::new()));
        let thread = {
            let stop = Arc::clone(&stop);
            let wanted = Arc::clone(&wanted);
            std::thread::Builder::new()
                .name("hb-sender-beacon".into())
                .spawn(move || {
                    let target = SocketAddr::from(([255, 255, 255, 255], BROADCAST_PORT));
                    let mut buf = [0u8; MAX_PACKET];
                    let mut next_beacon = Instant::now();
                    while !stop.load(Ordering::SeqCst) {
                        if Instant::now() >= next_beacon {
                            // 广播 + 每个网段的定向广播：多网卡（VPN/虚拟网卡）
                            // 时只发全局广播会从错误的网卡出去。
                            for addr in probe_targets(target) {
                                let _ = socket.send_to(&packet, addr);
                            }
                            next_beacon = Instant::now() + BEACON_INTERVAL;
                        }
                        // 收邀请：接收端单播回来，告诉我们要连它的哪个端口。
                        match socket.recv_from(&mut buf) {
                            Ok((n, peer)) => {
                                if let Some(DiscoveryPacket::ReceiverWanted { gid: g, ctrl_port }) =
                                    decode(&buf[..n])
                                    && g == gid
                                {
                                    let ctrl_addr = SocketAddr::new(peer.ip(), ctrl_port);
                                    let mut list = wanted.lock().unwrap();
                                    list.retain(|w| w.ctrl_addr != ctrl_addr);
                                    list.push(WantedInvite {
                                        ctrl_addr,
                                        at: Instant::now(),
                                    });
                                }
                            }
                            Err(_) => { /* 读超时：继续循环 */ }
                        }
                    }
                })?
        };
        Ok(Self {
            stop,
            thread: Some(thread),
            wanted,
            local,
        })
    }

    /// Address this presence listens on. A receiver unicasts its invitation
    /// here (it learned the address from the beacon's source); exposing it also
    /// lets tests drive the invitation path end to end.
    pub fn local_addr(&self) -> SocketAddr {
        self.local
    }

    /// Invitations younger than `ttl`, newest last.
    ///
    /// The sender calls this on its own cadence; an expired invitation is
    /// dropped so a receiver that stopped asking does not keep pulling.
    pub fn wanted(&self, ttl: Duration) -> Vec<WantedInvite> {
        let now = Instant::now();
        let mut list = self.wanted.lock().unwrap();
        list.retain(|w| now.duration_since(w.at) < ttl);
        list.clone()
    }

    /// Stop beaconing (idempotent; also runs on `Drop`).
    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

impl Drop for SenderPresence {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Receiver-side inviter: unicasts [`DiscoveryPacket::ReceiverWanted`] to
/// beaconing senders the user has selected, so pressing a device in the
/// receiver's list actually starts its stream.
///
/// The target list is shared with the caller and re-read every tick: the
/// receiver session updates it whenever the selection or the discovered
/// devices change.
pub struct ReceiverInviter {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl ReceiverInviter {
    /// Start inviting `targets` (sender beacon source addresses) to connect.
    pub fn start(
        ctrl_port: u16,
        group: Option<&str>,
        targets: Arc<std::sync::Mutex<Vec<SocketAddr>>>,
    ) -> io::Result<Self> {
        let gid = group.and_then(optional_gid);
        let packet = encode_receiver_wanted(ctrl_port, gid);
        let socket = UdpSocket::bind((std::net::Ipv4Addr::UNSPECIFIED, 0))?;
        let stop = Arc::new(AtomicBool::new(false));
        let thread = {
            let stop = Arc::clone(&stop);
            std::thread::Builder::new()
                .name("hb-receiver-inviter".into())
                .spawn(move || {
                    while !stop.load(Ordering::SeqCst) {
                        // 目标是「发送端播报的源地址」（ip + 它的临时端口），
                        // 不是 46002——那是接收端自己的端口，发过去只会自己收到。
                        let targets = targets.lock().unwrap().clone();
                        for addr in targets {
                            let _ = socket.send_to(&packet, addr);
                        }
                        let until = Instant::now() + BEACON_INTERVAL;
                        while !stop.load(Ordering::SeqCst) && Instant::now() < until {
                            std::thread::sleep(Duration::from_millis(50));
                        }
                    }
                })?
        };
        Ok(Self {
            stop,
            thread: Some(thread),
        })
    }

    /// Stop inviting (idempotent; also runs on `Drop`).
    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

impl Drop for ReceiverInviter {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Receiver-side responder: replies to DISCOVER with the receiver's name and
/// control port. Binds `0.0.0.0:BROADCAST_PORT`; bind failure is degraded by
/// the caller. The announce name is fixed per session, matching
/// the engine's per-session device name.
///
/// Group isolation: `group = None`/`""` (默认群组) answers only legacy v1
/// probes; a named group answers only v2 probes carrying its own gid — and
/// always replies in the probe's format.
pub struct BroadcastResponder {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
    /// Senders observed via presence beacons, keyed by source IP.
    ///
    /// The same socket that answers probes also listens for
    /// [`DiscoveryPacket::SenderBeacon`], so a receiver can list the devices
    /// that *could* send before any of them connect — the device list on the
    /// receiver page. Group-filtered exactly like the probe replies.
    senders: Arc<std::sync::Mutex<std::collections::BTreeMap<IpAddr, BeaconEntry>>>,
    /// Reply source IP configured via [`BroadcastResponder::with_reply_source`]
    /// (shared with the reply thread so the builder works after `bind`).
    reply_source: Arc<std::sync::Mutex<Option<IpAddr>>>,
}

impl BroadcastResponder {
    /// Bind and spawn the reply thread. The socket read timeout bounds each
    /// poll so `stop` is honoured within ~100 ms.
    pub fn bind(name: String, ctrl_port: u16, group: Option<&str>) -> io::Result<Self> {
        Self::start(
            (std::net::Ipv4Addr::UNSPECIFIED, BROADCAST_PORT),
            &name,
            ctrl_port,
            group,
        )
        .map(|(responder, _)| responder)
    }

    /// Shared constructor for `bind` and the test seam. Returns the bound
    /// address (tests need it; `bind` ignores it).
    fn start(
        bind: impl ToSocketAddrs,
        name: &str,
        ctrl_port: u16,
        group: Option<&str>,
    ) -> io::Result<(Self, SocketAddr)> {
        let own_gid = group.and_then(optional_gid);
        let socket = Arc::new(UdpSocket::bind(bind)?);
        let addr = socket.local_addr()?;
        socket.set_read_timeout(Some(Duration::from_millis(100)))?;
        let stop = Arc::new(AtomicBool::new(false));
        let senders: Arc<std::sync::Mutex<std::collections::BTreeMap<IpAddr, BeaconEntry>>> =
            Arc::new(std::sync::Mutex::new(std::collections::BTreeMap::new()));
        let reply_source: Arc<std::sync::Mutex<Option<IpAddr>>> =
            Arc::new(std::sync::Mutex::new(None));
        let thread = {
            let socket = Arc::clone(&socket);
            let stop = Arc::clone(&stop);
            let senders = Arc::clone(&senders);
            let reply_source = Arc::clone(&reply_source);
            // Both announce layouts pre-encoded; the probe decides which goes out.
            let announce_v1 = encode_announce(name, ctrl_port, None);
            let announce_v2 = own_gid.map(|gid| encode_announce(name, ctrl_port, Some(gid)));
            std::thread::Builder::new()
                .name("hb-bcast-responder".into())
                .spawn(move || {
                    responder_loop(
                        socket,
                        stop,
                        own_gid,
                        announce_v1,
                        announce_v2,
                        senders,
                        reply_source,
                    );
                })?
        };
        Ok((
            Self {
                stop,
                thread: Some(thread),
                senders,
                reply_source,
            },
            addr,
        ))
    }

    /// Builder-style setter: announce replies are unicasted from a socket
    /// bound to `ip` (ephemeral port), so the reply's **source IP** equals
    /// `ip`. Multi-homed hosts set this to the ctrl listener's IP: senders
    /// assemble `ip:ctrl_port` from the reply's source address, and a reply
    /// leaving through the "wrong" NIC is then unroutable for the sender.
    ///
    /// The main socket keeps receiving probes/beacons; a bind or send failure
    /// on the reply socket (e.g. no route) falls back to the main socket for
    /// that reply. Default `None` keeps the historical behavior (reply from
    /// the main socket, source IP chosen by the kernel). Takes effect on
    /// subsequent replies — it may be called any time after `bind`.
    pub fn with_reply_source(self, ip: IpAddr) -> Self {
        *self.reply_source.lock().unwrap() = Some(ip);
        self
    }

    /// Senders seen within `ttl`, newest first by IP order (stable for the UI).
    pub fn senders(&self, ttl: Duration) -> Vec<SenderBeacon> {
        let now = Instant::now();
        let map = self.senders.lock().unwrap();
        map.iter()
            .filter(|(_, e)| now.duration_since(e.seen_at) < ttl)
            .map(|(ip, e)| SenderBeacon {
                name: e.name.clone(),
                ip: *ip,
                from: e.from,
                stale: now.duration_since(e.seen_at) >= ttl / 3,
            })
            .collect()
    }

    /// Test seam: respond on an explicit loopback socket (no broadcast).
    #[cfg(test)]
    fn bind_for_test(
        name: &str,
        ctrl_port: u16,
        group: Option<&str>,
    ) -> io::Result<(Self, SocketAddr)> {
        Self::bind_on_for_test("127.0.0.1:0", name, ctrl_port, group, None)
    }

    /// Test seam with an explicit bind address and reply source.
    #[cfg(test)]
    fn bind_on_for_test(
        bind: &str,
        name: &str,
        ctrl_port: u16,
        group: Option<&str>,
        reply_source: Option<IpAddr>,
    ) -> io::Result<(Self, SocketAddr)> {
        let (responder, addr) = Self::start(bind, name, ctrl_port, group)?;
        let responder = match reply_source {
            Some(ip) => responder.with_reply_source(ip),
            None => responder,
        };
        Ok((responder, addr))
    }

    /// Stop the reply thread and release the port. `&mut` on purpose: the
    /// joined handle is taken out, so a stopped responder cannot be resumed.
    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl Drop for BroadcastResponder {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Shared responder loop of [`BroadcastResponder`] (probe/beacon receive +
/// announce reply routing). Kept in one place so `bind` and the test seam
/// cannot drift apart.
fn responder_loop(
    socket: Arc<UdpSocket>,
    stop: Arc<AtomicBool>,
    own_gid: Option<[u8; GID_LEN]>,
    announce_v1: Vec<u8>,
    announce_v2: Option<Vec<u8>>,
    senders: Arc<std::sync::Mutex<std::collections::BTreeMap<IpAddr, BeaconEntry>>>,
    reply_source: Arc<std::sync::Mutex<Option<IpAddr>>>,
) {
    let mut buf = [0u8; MAX_PACKET];
    // (ip, socket)：reply_source 变更即重绑；发送失败丢弃缓存，回退主 socket。
    let mut reply_socket: Option<(IpAddr, UdpSocket)> = None;
    while !stop.load(Ordering::SeqCst) {
        // Timeout slice re-checks `stop`; replies are best effort.
        let Ok((n, peer)) = socket.recv_from(&mut buf) else {
            continue;
        };
        // 每包读一次配置：builder 在 bind 之后也能设置/更换（低频路径，开销
        // 可忽略）。
        let wanted = *reply_source.lock().unwrap();
        if reply_socket.as_ref().map(|(ip, _)| *ip) != wanted {
            reply_socket = wanted.and_then(|ip| UdpSocket::bind((ip, 0)).ok().map(|s| (ip, s)));
        }
        match decode(&buf[..n]) {
            // 发送端存在播报：记下来供接收端页面展示设备列表。
            Some(DiscoveryPacket::SenderBeacon { gid, name }) => {
                if gid == own_gid {
                    senders.lock().unwrap().insert(
                        peer.ip(),
                        BeaconEntry {
                            name,
                            from: peer,
                            seen_at: Instant::now(),
                        },
                    );
                }
            }
            Some(DiscoveryPacket::Discover { gid }) => {
                let reply = match gid {
                    // v1 probe: only the 默认群组 answers, in v1 form.
                    None => (own_gid.is_none()).then_some(&announce_v1),
                    // v2 probe: only the matching group answers, in v2 form.
                    Some(g) => own_gid
                        .as_ref()
                        .filter(|own| **own == g)
                        .zip(announce_v2.as_ref())
                        .map(|(_, a)| a),
                };
                if let Some(reply) = reply {
                    let mut delivered = false;
                    if let Some((_, reply_sock)) = &reply_socket {
                        delivered = reply_sock.send_to(reply, peer).is_ok();
                        if !delivered {
                            // 该 socket 已不可用（如无路由）：丢弃缓存，本包
                            // 回退主 socket，下一包重试绑定。
                            reply_socket = None;
                        }
                    }
                    if !delivered {
                        let _ = socket.send_to(reply, peer);
                    }
                }
            }
            _ => {}
        }
    }
}

/// Send DISCOVER probes asking for `want_gid`'s group (`None` = 默认群组) and
/// collect ANNOUNCE replies until the deadline. Targets: `255.255.255.255`
/// plus every local interface's /24 directed broadcast (`if-addrs`) — a
/// machine with several adapters (VPN/Hyper-V/VirtualBox) would otherwise
/// send the global broadcast out the wrong one and never reach the receiver's
/// subnet. Dedups answers by source IP; the control port comes from the
/// payload. Only same-group answers are accepted (the responder enforces the
/// same rule, so cross-group receivers never answer at all). Errors on socket
/// setup only — reply timeouts yield an empty list, not an error.
pub fn probe(
    target: SocketAddr,
    timeout: Duration,
    want_gid: Option<[u8; GID_LEN]>,
) -> io::Result<Vec<BroadcastEndpoint>> {
    let socket = UdpSocket::bind((std::net::Ipv4Addr::UNSPECIFIED, 0))?;
    socket.set_broadcast(true)?;
    socket.set_read_timeout(Some(Duration::from_millis(50)))?;
    let discover = encode_discover(want_gid);
    for addr in probe_targets(target) {
        // A single unreachable directed-broadcast target must not abort the
        // remaining probes (WSAEHOSTUNREACH on adapters without a route).
        let _ = socket.send_to(&discover, addr);
    }

    let deadline = Instant::now() + timeout;
    let mut out = Vec::new();
    let mut buf = [0u8; MAX_PACKET];
    while Instant::now() < deadline {
        // Timeout slices loop until the deadline; undecodable datagrams are
        // other people's broadcast noise and are dropped.
        if let Ok((n, peer)) = socket.recv_from(&mut buf)
            && let Some(DiscoveryPacket::Announce {
                gid,
                name,
                ctrl_port,
            }) = decode(&buf[..n])
            && gid == want_gid
        {
            let ctrl_addr = SocketAddr::new(peer.ip(), ctrl_port);
            if !out
                .iter()
                .any(|e: &BroadcastEndpoint| e.ctrl_addr.ip() == peer.ip())
            {
                out.push(BroadcastEndpoint { name, ctrl_addr });
            }
        }
    }
    Ok(out)
}

/// 广播探测 + 对**已知设备**追加单播刷新（2026-10-31，列表闪烁修复）。
///
/// 动机：现场报告"设备一直在，但列表每隔几秒消失再出现"。根因是广播应答
/// 不可靠——手机/AP 会丢入站广播帧（也正是 [`probe_sweep`] 存在的原因）。
/// 只靠广播时，连续丢几轮就会超过 [`crate::discovery_broadcast`] 调用方的
/// TTL，条目被淘汰、列表变空；随后退化到 254 包全量扫描又重新找到，于是
/// 形成"消失几秒→出现→再消失"的循环。
///
/// 已知设备已经有 IP，直接对它单播 DISCOVER 即可：单播不经过广播过滤，
/// 一个包就能拿到应答。这样在册设备靠单播持续续命，列表不再抖；全量扫描
/// 只在真的一台都没有时才用得上。
pub fn probe_with_unicast(
    target: SocketAddr,
    timeout: Duration,
    want_gid: Option<[u8; GID_LEN]>,
    known: &[SocketAddr],
) -> io::Result<Vec<BroadcastEndpoint>> {
    let socket = UdpSocket::bind((std::net::Ipv4Addr::UNSPECIFIED, 0))?;
    socket.set_broadcast(true)?;
    socket.set_read_timeout(Some(Duration::from_millis(50)))?;
    let discover = encode_discover(want_gid);
    for addr in probe_targets(target) {
        let _ = socket.send_to(&discover, addr);
    }
    // 已知设备：单播续命（一个设备一个包，代价可忽略）。
    for addr in known {
        let _ = socket.send_to(&discover, *addr);
    }

    let deadline = Instant::now() + timeout;
    let mut out = Vec::new();
    let mut buf = [0u8; MAX_PACKET];
    while Instant::now() < deadline {
        if let Ok((n, peer)) = socket.recv_from(&mut buf)
            && let Some(DiscoveryPacket::Announce {
                gid,
                name,
                ctrl_port,
            }) = decode(&buf[..n])
            && gid == want_gid
        {
            let ctrl_addr = SocketAddr::new(peer.ip(), ctrl_port);
            if !out
                .iter()
                .any(|e: &BroadcastEndpoint| e.ctrl_addr.ip() == peer.ip())
            {
                out.push(BroadcastEndpoint { name, ctrl_addr });
            }
        }
    }
    Ok(out)
}

/// Convenience wrapper probing the group **by name** (`None`/`""` = 默认群组).
pub fn probe_group(
    target: SocketAddr,
    timeout: Duration,
    group: Option<&str>,
) -> io::Result<Vec<BroadcastEndpoint>> {
    probe(target, timeout, group.and_then(optional_gid))
}

/// 全量探测（2026-10-28 裁定）：广播之外，再对本机每个 /24 网段的**每一台
/// 主机**单播 DISCOVER。
///
/// 动机：部分手机（Android 省电态）会过滤**入站广播/组播帧**，但不会过滤
/// 指向自己的单播——现场实测正方向（手机采集→电脑接收）发现正常，反方向
/// （电脑采集→手机接收）收不到应答。单播扫描把"手机能否收广播"这个前提
/// 去掉，由软件适应链路，不要求用户改任何设置。
///
/// 成本：每网段 254 个 8 字节包，只在**当前一个接收端都没发现**时调用
/// （见 `DiscoveryCore::poll_broadcast`），一旦发现即退回普通广播探测。
pub fn probe_sweep(
    target: SocketAddr,
    timeout: Duration,
    want_gid: Option<[u8; GID_LEN]>,
) -> io::Result<Vec<BroadcastEndpoint>> {
    let socket = UdpSocket::bind((std::net::Ipv4Addr::UNSPECIFIED, 0))?;
    socket.set_broadcast(true)?;
    socket.set_read_timeout(Some(Duration::from_millis(50)))?;
    let discover = encode_discover(want_gid);
    for addr in probe_targets(target) {
        let _ = socket.send_to(&discover, addr);
    }
    for addr in subnet_hosts(target.port()) {
        // 逐台单播；单台不可达不影响其余（不做 ARP 等待，丢给内核）。
        let _ = socket.send_to(&discover, addr);
    }

    let deadline = Instant::now() + timeout;
    let mut out = Vec::new();
    let mut buf = [0u8; MAX_PACKET];
    while Instant::now() < deadline {
        if let Ok((n, peer)) = socket.recv_from(&mut buf)
            && let Some(DiscoveryPacket::Announce {
                gid,
                name,
                ctrl_port,
            }) = decode(&buf[..n])
            && gid == want_gid
        {
            let ctrl_addr = SocketAddr::new(peer.ip(), ctrl_port);
            if !out
                .iter()
                .any(|e: &BroadcastEndpoint| e.ctrl_addr.ip() == peer.ip())
            {
                out.push(BroadcastEndpoint { name, ctrl_addr });
            }
        }
    }
    Ok(out)
}

/// 本机每个 /24 网段内的全部主机地址（排除网络号、广播号与**所有**本机
/// IPv4）。网段掩码读不到，仍按 /24 假设（家庭网络的主流布局）；多个网卡
/// 落在同一 /24 时该网段只扫一遍（跨接口去重）。
pub fn subnet_hosts(port: u16) -> Vec<SocketAddr> {
    let ips: Vec<IpAddr> = local_ipv4_interfaces()
        .into_iter()
        .filter(|(ip, name)| !should_skip_sweep_interface(*ip, name))
        .map(|(ip, _)| ip)
        .collect();
    subnet_hosts_for(port, &ips)
}

/// Whether an interface should be skipped when blind-sweeping `/24` subnets in
/// [`probe_sweep`]. Keeps physical LAN discovery intact while avoiding Fake-IP
/// TUN ranges (`198.18.0.0/15`), APIPA (`169.254.0.0/16`), and common virtual
/// adapters (e.g. `vEthernet (WSL)`, Hyper-V, VirtualBox, Docker, TUN/TAP).
fn should_skip_sweep_interface(ip: IpAddr, iface_name: &str) -> bool {
    let IpAddr::V4(v4) = ip else {
        return true;
    };
    let o = v4.octets();
    // RFC 2544 / Fake-IP TUN (e.g. proxy TUN virtual interfaces): 198.18.0.0/15
    if o[0] == 198 && (o[1] == 18 || o[1] == 19) {
        return true;
    }
    // Link-local APIPA 169.254.0.0/16
    if o[0] == 169 && o[1] == 254 {
        return true;
    }
    let lower = iface_name.to_ascii_lowercase();
    const VIRTUAL_MARKERS: &[&str] = &[
        "vethernet",
        "wsl",
        "hyper-v",
        "virtualbox",
        "vboxnet",
        "vmware",
        "docker",
        "podman",
        "tailscale",
        "wireguard",
        "mihomo",
        "clash",
        "sing-box",
        "tun",
        "tap",
    ];
    VIRTUAL_MARKERS.iter().any(|m| lower.contains(m))
}

/// [`subnet_hosts`] 的纯逻辑核（候选可注入，供单测构造双网卡场景）。
fn subnet_hosts_for(port: u16, local_ips: &[IpAddr]) -> Vec<SocketAddr> {
    // 所有本机 IPv4 都不扫——不只「本接口的末字节」：同 /24 双网卡时旧实现
    // 每个接口只排自己的末字节，其余主机会被两个接口各扫一遍。
    let self_ips: std::collections::HashSet<std::net::Ipv4Addr> = local_ips
        .iter()
        .filter_map(|ip| match ip {
            IpAddr::V4(v4) => Some(*v4),
            IpAddr::V6(_) => None,
        })
        .collect();
    let mut seen_subnets: std::collections::HashSet<[u8; 3]> = std::collections::HashSet::new();
    let mut out = Vec::new();
    for ip in local_ips {
        let IpAddr::V4(v4) = ip else {
            continue;
        };
        let o = v4.octets();
        if !seen_subnets.insert([o[0], o[1], o[2]]) {
            continue; // 该 /24 已由另一个接口扫过
        }
        for host in 1u8..=254 {
            let cand = std::net::Ipv4Addr::new(o[0], o[1], o[2], host);
            if self_ips.contains(&cand) {
                continue; // 任何本机地址都不扫
            }
            out.push(SocketAddr::new(IpAddr::V4(cand), port));
        }
    }
    out
}

/// Discovery targets: the caller's `target` plus the /24 directed broadcast
/// of every local IPv4 (loopback and the global target itself deduped).
/// Subnet masks are not readable via std, so /24 is assumed — the dominant
/// home-LAN layout; a wrong guess sends one datagram nobody answers.
/// Local non-loopback IPv4 interfaces as `(address, adapter name)`, used for
/// directed-broadcast targets and the app's diagnostics panel. Empty when the
/// platform enumeration fails — callers treat that as "no extra targets".
pub fn local_ipv4_interfaces() -> Vec<(IpAddr, String)> {
    if_addrs::get_if_addrs()
        .unwrap_or_default()
        .into_iter()
        .filter_map(|iface| match iface.ip() {
            IpAddr::V4(v4) if !v4.is_loopback() => Some((IpAddr::V4(v4), iface.name)),
            _ => None,
        })
        .collect()
}

/// Clamp a display name to [`MAX_NAME_LEN`] bytes **without splitting a UTF-8
/// character**.
///
/// Slicing by raw bytes cuts a multi-byte Chinese character in half; the
/// receiver's `from_utf8` then rejects the whole datagram and drops it
/// silently, so that device never shows up — found in review 2026-11-01.
fn truncate_name(name: &str) -> &[u8] {
    if name.len() <= MAX_NAME_LEN {
        return name.as_bytes();
    }
    let mut end = MAX_NAME_LEN;
    while end > 0 && !name.is_char_boundary(end) {
        end -= 1;
    }
    &name.as_bytes()[..end]
}

fn probe_targets(target: SocketAddr) -> Vec<SocketAddr> {
    let mut out = vec![target];
    for (ip, _) in local_ipv4_interfaces() {
        let IpAddr::V4(v4) = ip else {
            continue;
        };
        let o = v4.octets();
        let directed = SocketAddr::new(
            IpAddr::V4(std::net::Ipv4Addr::new(o[0], o[1], o[2], 255)),
            target.port(),
        );
        if !out.contains(&directed) {
            out.push(directed);
        }
    }
    out
}

/// A group's gid rendered as 16 lowercase hex chars.
pub fn group_txt_gid(group: &str) -> Option<String> {
    optional_gid(group).map(|g| gid_hex(&g))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::auth::{group_gid, optional_gid};
    fn gid_of(group: &str) -> [u8; GID_LEN] {
        optional_gid(group).unwrap()
    }

    #[test]
    fn codec_roundtrip_default_group_is_v1_wire() {
        let discover = encode_discover(None);
        assert_eq!(discover.len(), 8);
        assert_eq!(
            decode(&discover),
            Some(DiscoveryPacket::Discover { gid: None })
        );

        let announce = encode_announce("客厅接收端", 46000, None);
        assert_eq!(announce.len(), 10 + "客厅接收端".len());
        assert_eq!(
            decode(&announce),
            Some(DiscoveryPacket::Announce {
                gid: None,
                name: "客厅接收端".into(),
                ctrl_port: 46000,
            })
        );
    }

    #[test]
    fn codec_roundtrip_named_group_is_v2_wire() {
        let g = gid_of("客厅");
        let discover = encode_discover(Some(g));
        assert_eq!(discover.len(), 14);
        assert_eq!(
            decode(&discover),
            Some(DiscoveryPacket::Discover { gid: Some(g) })
        );

        let announce = encode_announce("书房", 46000, Some(g));
        assert_eq!(
            decode(&announce),
            Some(DiscoveryPacket::Announce {
                gid: Some(g),
                name: "书房".into(),
                ctrl_port: 46000,
            })
        );
    }

    #[test]
    fn v1_and_v2_packets_never_confuse() {
        // v1 announce's reserved bytes stay zero even with odd ports.
        let announce = encode_announce("a", 0x0001, None);
        assert_eq!(
            decode(&announce),
            Some(DiscoveryPacket::Announce {
                gid: None,
                name: "a".into(),
                ctrl_port: 1,
            })
        );
    }

    #[test]
    fn decode_rejects_garbage() {
        assert_eq!(decode(b""), None);
        assert_eq!(decode(b"XXXX\x01"), None);
        assert_eq!(decode(&[b'H', b'B', b'D', b'1', 9]), None);
        // Truncated announce payload.
        let mut bad = encode_announce("abc", 46000, None);
        bad.truncate(8);
        assert_eq!(decode(&bad), None);
        // Name length beyond the buffer.
        let mut bad2 = encode_announce("abc", 46000, None);
        bad2[9] = 200;
        assert_eq!(decode(&bad2), None);
        // Truncated v2 discover.
        let mut bad3 = encode_discover(Some(gid_of("g")));
        bad3.truncate(13);
        assert_eq!(decode(&bad3), None);
        // v2 announce with a wrong-length name field.
        let mut bad4 = encode_announce("abc", 46000, Some(gid_of("g")));
        bad4[16] = 200;
        assert_eq!(decode(&bad4), None);
    }

    /// 回归（2026-11-08 审查）：decode() 入口只保 len>=5，KIND_ANNOUNCE 分支
    /// 曾裸索引 buf[5..7]——5–7 字节的 kind=2 噪声包能把响应器线程打出越界
    /// panic。截断的 announce 必须返回 None。
    #[test]
    fn truncated_announce_header_returns_none_not_panic() {
        for len in 5..=7usize {
            let mut pkt = Vec::with_capacity(len);
            pkt.extend_from_slice(MAGIC);
            pkt.push(KIND_ANNOUNCE);
            pkt.resize(len, 0);
            assert_eq!(decode(&pkt), None, "len={len} 的 announce 必须返回 None");
        }
        // 8 字节（port+fmt 恰好可读）但不足 v1 最短 10 字节：同样 None。
        let mut pkt = Vec::new();
        pkt.extend_from_slice(MAGIC);
        pkt.push(KIND_ANNOUNCE);
        pkt.extend_from_slice(&46000u16.to_le_bytes());
        pkt.push(FMT_V1);
        assert_eq!(decode(&pkt), None);
        // v2 同理（最短 17 字节）。
        let mut pkt2 = pkt.clone();
        pkt2[7] = FMT_V2;
        assert_eq!(decode(&pkt2), None);
    }

    /// 回归（2026-11-08 审查）：双网卡同 /24 时，旧实现按「本接口末字节」排
    /// 重且只排除各接口自己的地址——两轮扫描几乎全部重复。现在网段汇总去重
    /// + 排除所有本机 IPv4。
    #[test]
    fn subnet_hosts_dedups_dual_interfaces_in_the_same_slash24() {
        let ifaces = [
            IpAddr::from([192, 168, 1, 16]),
            IpAddr::from([192, 168, 1, 18]),
        ];
        let hosts = subnet_hosts_for(BROADCAST_PORT, &ifaces);
        // 1..=254 去掉两个本机地址。
        assert_eq!(hosts.len(), 252);
        let uniq: std::collections::HashSet<_> = hosts.iter().collect();
        assert_eq!(uniq.len(), hosts.len(), "同 /24 双网卡不得重复扫描");
        for own in ifaces {
            assert!(
                !hosts.iter().any(|h| h.ip() == own),
                "本机地址 {own} 不得被扫"
            );
        }
        assert!(hosts.contains(&SocketAddr::from(([192, 168, 1, 1], BROADCAST_PORT))));
        assert!(!hosts.contains(&SocketAddr::from(([192, 168, 1, 0], BROADCAST_PORT))));
        assert!(!hosts.contains(&SocketAddr::from(([192, 168, 1, 255], BROADCAST_PORT))));
    }

    /// 跨网段：两个接口各出一轮扫描，每轮都排除**所有**本机地址。
    #[test]
    fn subnet_hosts_exclude_every_local_ip_across_subnets() {
        let ifaces = [IpAddr::from([10, 0, 0, 5]), IpAddr::from([192, 168, 1, 16])];
        let hosts = subnet_hosts_for(BROADCAST_PORT, &ifaces);
        assert_eq!(hosts.len(), 253 + 253);
        assert!(hosts.contains(&SocketAddr::from(([10, 0, 0, 6], BROADCAST_PORT))));
        assert!(!hosts.iter().any(|h| h.ip() == IpAddr::from([10, 0, 0, 5])));
        assert!(
            !hosts
                .iter()
                .any(|h| h.ip() == IpAddr::from([192, 168, 1, 16]))
        );
    }

    #[test]
    fn should_skip_sweep_interface_filters_fake_ip_and_virtual_adapters() {
        // Fake-IP TUN (RFC 2544 benchmark range 198.18.0.0/15) & APIPA
        assert!(should_skip_sweep_interface(
            IpAddr::from([198, 18, 0, 1]),
            "Adapter"
        ));
        assert!(should_skip_sweep_interface(
            IpAddr::from([198, 19, 255, 1]),
            "Adapter"
        ));
        assert!(should_skip_sweep_interface(
            IpAddr::from([169, 254, 10, 2]),
            "Ethernet"
        ));
        // Virtual/TUN adapter names
        for name in [
            "vEthernet (WSL)",
            "vEthernet (Default Switch)",
            "DockerNAT",
            "Tailscale",
            "WireGuard",
            "Mihomo",
            "clash-verge",
            "tun0",
            "tap-win",
            "VirtualBox Host-Only Ethernet Adapter",
        ] {
            assert!(
                should_skip_sweep_interface(IpAddr::from([172, 22, 208, 1]), name),
                "virtual adapter '{name}' should be skipped"
            );
        }
        // Normal physical LAN interfaces stay enabled
        assert!(!should_skip_sweep_interface(
            IpAddr::from([192, 168, 1, 10]),
            "Ethernet"
        ));
        assert!(!should_skip_sweep_interface(
            IpAddr::from([192, 168, 1, 12]),
            "Wi-Fi"
        ));
        assert!(!should_skip_sweep_interface(
            IpAddr::from([10, 0, 0, 5]),
            "WLAN"
        ));
        assert!(!should_skip_sweep_interface(
            IpAddr::from([192, 0, 2, 10]),
            "LAN"
        ));
    }

    #[test]
    fn announce_name_is_truncated() {
        let long = "x".repeat(200);
        let announce = encode_announce(&long, 46000, None);
        assert_eq!(
            decode(&announce),
            Some(DiscoveryPacket::Announce {
                gid: None,
                name: "x".repeat(MAX_NAME_LEN),
                ctrl_port: 46000,
            })
        );
    }

    #[test]
    fn responder_answers_discover_on_unicast() {
        let (mut responder, addr) =
            BroadcastResponder::bind_for_test("测试接收端", 46000, None).unwrap();
        let got = probe_group(addr, Duration::from_secs(2), None).unwrap();
        responder.stop();
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].name, "测试接收端");
        assert_eq!(got[0].ctrl_addr, SocketAddr::from(([127, 0, 0, 1], 46000)));
    }

    /// 单播扫描路径：接收端只回单播（模拟过滤广播的手机）时，`probe_sweep`
    /// 仍必须发现它。这里直接用指向 loopback 的 sweep，验证"单播地址清单"
    /// 与 echo 路径都不依赖广播送达。
    #[test]
    fn sweep_finds_receiver_that_only_answers_unicast() {
        let (mut responder, addr) =
            BroadcastResponder::bind_for_test("手机接收端", 46000, None).unwrap();
        // 单播直投（等价于扫描命中的那一台主机）。
        let got = probe_sweep(addr, Duration::from_secs(2), None).unwrap();
        responder.stop();
        assert_eq!(got.len(), 1, "单播扫描必须命中只应答单播的接收端");
        assert_eq!(got[0].name, "手机接收端");
    }

    /// 列表闪烁回归（2026-10-31 现场）：设备一直在，但列表每隔几秒消失再出现。
    ///
    /// 场景就是这台只应答单播的手机：广播应答时有时无（AP 丢广播帧、手机
    /// 休眠）。若只发广播，连续丢几轮就会超过调用方 TTL 被淘汰；退化到全量
    /// 扫描又重新找到 → "消失几秒又出现"。
    ///
    /// [`probe_with_unicast`] 对**已知设备 IP** 追加单播，所以即使广播全部丢失，
    /// 在册设备也能持续续命。这里用「目标指向一段没有接收端的地址」模拟广播
    /// 完全失效，仅靠 known 里的单播命中。
    #[test]
    fn unicast_refresh_keeps_a_known_receiver_alive_when_broadcast_is_lost() {
        let (mut responder, addr) =
            BroadcastResponder::bind_for_test("Phone-A", 46000, None).unwrap();
        // 广播目标指向不可达地址：模拟广播帧被 AP 丢弃。
        let dead_target: SocketAddr = "127.0.0.1:1".parse().unwrap();
        let known = [addr];
        let got = probe_with_unicast(dead_target, Duration::from_secs(2), None, &known).unwrap();
        responder.stop();
        assert_eq!(
            got.len(),
            1,
            "广播不可达时，已知识别设备的单播续命必须仍收到应答"
        );
        assert_eq!(got[0].name, "Phone-A");
    }

    #[test]
    fn subnet_hosts_covers_slash_24_without_self_or_broadcast() {
        let hosts = subnet_hosts(BROADCAST_PORT);
        // 至少覆盖本机某个网段的 .1–.254（除非环境没有 IPv4 网卡）。
        if hosts.is_empty() {
            return; // 无网卡环境（CI 容器）跳过
        }
        assert!(hosts.iter().all(|h| h.port() == BROADCAST_PORT));
        let octets: Vec<u8> = hosts
            .iter()
            .filter_map(|h| match h.ip() {
                IpAddr::V4(v4) => Some(v4.octets()[3]),
                IpAddr::V6(_) => None,
            })
            .collect();
        assert!(!octets.contains(&0), "不能包含网络号 .0");
        assert!(!octets.contains(&255), "不能包含广播地址 .255");
    }

    /// Two receivers on one segment: both answers are collected, deduped by ip.
    #[test]
    fn probe_collects_multiple_receivers() {
        let (mut r1, a1) = BroadcastResponder::bind_for_test("一号", 46000, None).unwrap();
        let (mut r2, a2) = BroadcastResponder::bind_for_test("二号", 46000, None).unwrap();
        let mut got = probe_group(a1, Duration::from_millis(500), None).unwrap();
        got.extend(probe_group(a2, Duration::from_millis(500), None).unwrap());
        r1.stop();
        r2.stop();
        assert_eq!(got.len(), 2);
        let mut names: Vec<&str> = got.iter().map(|e| e.name.as_str()).collect();
        names.sort_unstable();
        assert_eq!(names, ["一号", "二号"]);
    }

    /// 发送端存在播报（接收端设备列表的基础）：接收端的响应器要能收到并
    /// 记住"这台设备可以发送音频"，且同样按群组过滤。
    #[test]
    fn responder_collects_sender_beacons_by_group() {
        let (mut responder, addr) =
            BroadcastResponder::bind_for_test("接收端", 46000, Some("客厅")).unwrap();
        let sender = UdpSocket::bind((std::net::Ipv4Addr::LOCALHOST, 0)).unwrap();

        // 同群组播报：应被收集。
        let mine = encode_sender_beacon("Phone-A", optional_gid("客厅"));
        sender.send_to(&mine, addr).unwrap();
        // 别的群组播报：不应出现在本接收端的列表里。
        let other = encode_sender_beacon("别人家", optional_gid("书房"));
        sender.send_to(&other, addr).unwrap();
        // 默认群组播报：同样不属于"客厅"。
        let default_group = encode_sender_beacon("默认组设备", None);
        sender.send_to(&default_group, addr).unwrap();

        // 等响应器线程处理（读超时 100ms 一片）。
        let mut got = Vec::new();
        for _ in 0..40 {
            got = responder.senders(Duration::from_secs(5));
            if !got.is_empty() {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        responder.stop();

        assert_eq!(got.len(), 1, "只应收集同群组的播报，实际 {got:?}");
        assert_eq!(got[0].name, "Phone-A");
        assert!(!got[0].stale, "刚收到的播报不该是 stale");
    }

    #[test]
    fn sender_beacon_codec_roundtrip() {
        let v1 = encode_sender_beacon("手机", None);
        assert_eq!(
            decode(&v1),
            Some(DiscoveryPacket::SenderBeacon {
                gid: None,
                name: "手机".into(),
            })
        );
        let g = optional_gid("客厅").unwrap();
        let v2 = encode_sender_beacon("手机", Some(g));
        assert_eq!(
            decode(&v2),
            Some(DiscoveryPacket::SenderBeacon {
                gid: Some(g),
                name: "手机".into(),
            })
        );
        // 截断的包不得 panic，只返回 None。
        assert_eq!(decode(&v2[..v2.len() - 1]), None);
        assert_eq!(decode(&v1[..5]), None);
    }

    /// 邀请链路（2026-11-01，接收端设备列表）：接收端按发送端播报的**源地址**
    /// 单播邀请，发送端在**同一个 socket** 上收到并记下接收端的控制地址。
    /// 这条链路是"点一下设备就开始收它音频"的关键，方向仍是发送端连接收端。
    #[test]
    fn sender_receives_unicast_invitation_on_its_beacon_socket() {
        let presence = SenderPresence::start("Phone-A", None).unwrap();
        let receiver = UdpSocket::bind((std::net::Ipv4Addr::LOCALHOST, 0)).unwrap();

        // 接收端单播邀请到"发送端播报的源地址"。
        let pack = encode_receiver_wanted(46000, None);
        // presence 绑的是 0.0.0.0（未指定），不能当目标；换成回环。
        let mut target = presence.local_addr();
        target.set_ip(std::net::Ipv4Addr::LOCALHOST.into());
        receiver.send_to(&pack, target).unwrap();

        // 发送端应在一个播报周期内收到并记下控制地址。
        let mut got = Vec::new();
        for _ in 0..60 {
            got = presence.wanted(Duration::from_secs(5));
            if !got.is_empty() {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(got.len(), 1, "发送端必须收到邀请，实际 {got:?}");
        assert_eq!(got[0].ctrl_addr.port(), 46000, "端口取自邀请包");
        assert_eq!(got[0].ctrl_addr.ip().to_string(), "127.0.0.1");

        // 别的群组的邀请不得被采信。
        let other = SenderPresence::start("另一台", Some("客厅")).unwrap();
        let wrong = encode_receiver_wanted(46000, None); // 默认群组的邀请
        let mut other_target = other.local_addr();
        other_target.set_ip(std::net::Ipv4Addr::LOCALHOST.into());
        receiver.send_to(&wrong, other_target).unwrap();
        std::thread::sleep(Duration::from_millis(300));
        assert!(
            other.wanted(Duration::from_secs(5)).is_empty(),
            "命名群组的发送端不得采信默认群组的邀请"
        );
    }

    #[test]
    fn receiver_wanted_codec_roundtrip() {
        let v1 = encode_receiver_wanted(46000, None);
        assert_eq!(
            decode(&v1),
            Some(DiscoveryPacket::ReceiverWanted {
                gid: None,
                ctrl_port: 46000,
            })
        );
        let g = optional_gid("客厅").unwrap();
        let v2 = encode_receiver_wanted(46123, Some(g));
        assert_eq!(
            decode(&v2),
            Some(DiscoveryPacket::ReceiverWanted {
                gid: Some(g),
                ctrl_port: 46123,
            })
        );
        // 截断：不能 panic。
        assert_eq!(decode(&v2[..v2.len() - 1]), None);
        assert_eq!(decode(&v1[..5]), None);
    }

    /// 回归（代码审查 2026-11-01 发现）：超长**中文**设备名曾按字节截断，
    /// 切在多字节字符中间 → 接收端 `from_utf8` 失败后整包丢弃，那台设备永远
    /// 不出现在列表里且无日志。截断必须落在字符边界上。
    #[test]
    fn long_chinese_name_is_truncated_on_a_char_boundary() {
        // 1 个 ASCII + 30 个汉字 = 1 + 90 字节。偏移 63 对应汉字内的
        // (63-1)=62，62 不是 3 的倍数 → 正好切在汉字中间，这正是旧实现
        // 产生非法 UTF-8 的情形。
        let name = format!("X{}", "客".repeat(30));
        assert!(name.len() > MAX_NAME_LEN);
        assert!(
            !name.is_char_boundary(MAX_NAME_LEN),
            "测试前提：截断点落在字符中间"
        );

        for packet in [
            encode_sender_beacon(&name, None),
            encode_announce(&name, 46000, None),
        ] {
            match decode(&packet) {
                Some(DiscoveryPacket::SenderBeacon { name: got, .. }) => {
                    assert!(!got.is_empty(), "截断后不能为空");
                    assert!(got.len() <= MAX_NAME_LEN);
                    // 能解码成合法 UTF-8 就说明没有切在字符中间。
                    assert!(name.starts_with(&got), "必须是原名的前缀");
                }
                Some(DiscoveryPacket::Announce { name: got, .. }) => {
                    assert!(!got.is_empty());
                    assert!(got.len() <= MAX_NAME_LEN);
                    assert!(name.starts_with(&got));
                }
                other => panic!("超长中文名必须仍可解码，实际 {other:?}"),
            }
        }
    }

    #[test]
    fn short_name_is_not_truncated() {
        assert_eq!(truncate_name("Phone-A"), b"Phone-A");
        assert_eq!(truncate_name("客厅"), "客厅".as_bytes());
    }

    /// 群组隔离契约：默认群组与命名群组互不回答、互不采信。
    #[test]
    fn groups_never_answer_or_accept_each_other() {
        let (mut default_rx, a_default) =
            BroadcastResponder::bind_for_test("默认", 46000, None).unwrap();
        let (mut g_rx, a_g) =
            BroadcastResponder::bind_for_test("客厅组", 46000, Some("客厅")).unwrap();
        let (mut h_rx, a_h) =
            BroadcastResponder::bind_for_test("书房组", 46000, Some("书房")).unwrap();

        // 默认群组 prober 只看到默认接收端。
        let got = probe_group(a_default, Duration::from_millis(400), None).unwrap();
        assert_eq!(
            got.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
            ["默认"]
        );
        // 客厅组 prober 只看到客厅组接收端（看不到默认和书房组）。
        let got = probe_group(a_g, Duration::from_millis(400), Some("客厅")).unwrap();
        assert_eq!(
            got.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
            ["客厅组"]
        );
        // 书房组 prober 只看到书房组接收端。
        let got = probe_group(a_h, Duration::from_millis(400), Some("书房")).unwrap();
        assert_eq!(
            got.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
            ["书房组"]
        );
        // 探测一个没有任何接收端的群组：空列表（不是错误）。
        let got = probe_group(a_h, Duration::from_millis(400), Some("不存在的组")).unwrap();
        assert!(got.is_empty());

        default_rx.stop();
        g_rx.stop();
        h_rx.stop();
    }

    /// 直接探一个 v2 群组 gid：返回端点，且 gid_hex 与群组指纹一致。
    #[test]
    fn probe_by_gid_matches_txt_hex() {
        let (mut responder, addr) =
            BroadcastResponder::bind_for_test("组内", 46000, Some("abc")).unwrap();
        let got = probe(addr, Duration::from_millis(400), Some(group_gid("abc"))).unwrap();
        responder.stop();
        assert_eq!(got.len(), 1);
        assert_eq!(
            group_txt_gid("abc").as_deref(),
            Some(gid_hex(&group_gid("abc")).as_str())
        );
    }

    /// 回归（2026-11-08 审查）：发送端按「应答源 IP + 载荷 ctrl_port」组装
    /// 控制地址。多网卡主机上，0.0.0.0 socket 发出的应答源 IP 由内核按路由
    /// 挑选，可能与 ctrl 监听 IP 不同网段，发送端照它连就永远连不上。
    /// `with_reply_source` 把应答钉在指定 IP 上：主 socket 绑 127.0.0.2、
    /// reply_source=127.0.0.1，应答必须从 127.0.0.1 出。
    /// 本机不支持绑定回环 /8 其他地址时跳过（等效于 #[ignore]，但能随环境
    /// 自动恢复覆盖）。
    #[test]
    fn reply_source_pins_the_announce_source_ip() {
        let (mut responder, addr) = match BroadcastResponder::bind_on_for_test(
            "127.0.0.2:0",
            "钉扎",
            46000,
            None,
            Some(IpAddr::from([127, 0, 0, 1])),
        ) {
            Ok(v) => v,
            Err(_) => return, // 平台不支持多回环地址，无法构造异源场景
        };
        let got = probe_group(addr, Duration::from_millis(500), None).unwrap();
        responder.stop();
        assert_eq!(got.len(), 1);
        assert_eq!(
            got[0].ctrl_addr.ip().to_string(),
            "127.0.0.1",
            "应答必须从 reply_source 出，而不是主 socket 的 127.0.0.2"
        );
        assert_eq!(got[0].ctrl_addr.port(), 46000);
    }

    /// reply_source 上的绑定/发送失败（地址非本机、无路由等）必须回退主
    /// socket：加固选项不得让设备彻底失联。
    #[test]
    fn reply_source_send_failure_falls_back_to_the_main_socket() {
        // 203.0.113.99（TEST-NET-3）不是本机地址：绑定或发送都会失败。
        let (mut responder, addr) = match BroadcastResponder::bind_on_for_test(
            "127.0.0.1:0",
            "回退",
            46000,
            None,
            Some(IpAddr::from([203, 0, 113, 99])),
        ) {
            Ok(v) => v,
            Err(_) => return,
        };
        let got = probe_group(addr, Duration::from_millis(500), None).unwrap();
        responder.stop();
        assert_eq!(
            got.len(),
            1,
            "reply socket 失败后必须回退主 socket，探测方仍要能发现该设备"
        );
    }
}
