//! UDP-broadcast discovery fallback (docs/protocol.md §0.1, 2026-10-27 裁定).
//!
//! mDNS covers standard networks, but real LANs vary: APs filter multicast,
//! some phones need a MulticastLock (and vendors ignore it), and corporate
//! Wi-Fi often blocks 224.0.0.251 entirely. Broadcast on the local L2 segment
//! survives all of that (broadcast is flooded like ARP, not snooped like
//! multicast), so the receiver ALSO answers a one-shot discovery probe here:
//!
//! ```text
//! sender ── DISCOVER (UDP broadcast 255.255.255.255:46002) ──▶ receivers
//! sender ◀── ANNOUNCE (unicast to the sender's source address) ── receivers
//! ```
//!
//! Deterministic and traffic-free while idle: nothing is broadcast unless a
//! sender asks. The reply carries the receiver's control TCP port so the UI
//! can connect without any other discovery channel. mDNS results stay
//! authoritative — the host merges both sources and dedups by address.
//!
//! The wire format is 4-byte magic + 1-byte kind, little-endian integers:
//! DISCOVER is 8 bytes (magic + kind + 3 reserved zero bytes); ANNOUNCE is
//! magic + kind + 2 reserved + u16 ctrl_port + u8 name_len + UTF-8 name.
//! Unknown kinds/versions are ignored, so v2 can extend in place.

use std::io;
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// UDP port the receiver's responder binds and the sender's probe targets.
pub const BROADCAST_PORT: u16 = 46002;

const MAGIC: &[u8; 4] = b"HBD1";
const KIND_DISCOVER: u8 = 1;
const KIND_ANNOUNCE: u8 = 2;
/// Name longer than one DNS label is not useful; matches mDNS host_label.
const MAX_NAME_LEN: usize = 63;
/// One announcement datagram bound: magic+kind+reserved+port+len+name.
const MAX_PACKET: usize = 4 + 1 + 2 + 2 + 1 + MAX_NAME_LEN;

/// A receiver that answered a discovery probe.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BroadcastEndpoint {
    /// Display name from the announce payload.
    pub name: String,
    /// Receiver control TCP address (`ip:ctrl_port`), ip taken from the UDP
    /// source address (never from the payload) so NAT/多网卡 stays sane.
    pub ctrl_addr: SocketAddr,
}

/// One decoded discovery datagram.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DiscoveryPacket {
    /// "Any receivers here?" from a sender.
    Discover,
    /// Receiver answer: display name + control TCP port.
    Announce {
        /// Display name (TXT `name` equivalent).
        name: String,
        /// Control TCP port (46000 in v1).
        ctrl_port: u16,
    },
}

/// Encode a DISCOVER probe.
pub fn encode_discover() -> [u8; 8] {
    let mut buf = [0u8; 8];
    buf[..4].copy_from_slice(MAGIC);
    buf[4] = KIND_DISCOVER;
    buf
}

/// Encode an ANNOUNCE reply (name truncated/DNS-safe by the caller if needed).
pub fn encode_announce(name: &str, ctrl_port: u16) -> Vec<u8> {
    let name = &name.as_bytes()[..name.len().min(MAX_NAME_LEN)];
    let mut buf = Vec::with_capacity(4 + 1 + 2 + 2 + 1 + name.len());
    buf.extend_from_slice(MAGIC);
    buf.push(KIND_ANNOUNCE);
    buf.extend_from_slice(&ctrl_port.to_le_bytes());
    // name_len u8 after 2 reserved bytes, mirroring the audio header layout.
    buf.extend_from_slice(&[0, 0]);
    buf.push(name.len() as u8);
    buf.extend_from_slice(name);
    buf
}

/// Decode one datagram; `None` for anything that is not v1 discovery.
pub fn decode(buf: &[u8]) -> Option<DiscoveryPacket> {
    if buf.len() < 5 || &buf[..4] != MAGIC {
        return None;
    }
    match buf[4] {
        KIND_DISCOVER => Some(DiscoveryPacket::Discover),
        KIND_ANNOUNCE => {
            // magic 4 + kind 1 + ctrl_port 2 + reserved 2 + name_len 1
            if buf.len() < 10 {
                return None;
            }
            let ctrl_port = u16::from_le_bytes([buf[5], buf[6]]);
            let name_len = buf[9] as usize;
            if buf.len() < 10 + name_len {
                return None;
            }
            let name = std::str::from_utf8(&buf[10..10 + name_len])
                .ok()?
                .to_owned();
            Some(DiscoveryPacket::Announce { name, ctrl_port })
        }
        _ => None,
    }
}

/// Receiver-side responder: replies to DISCOVER with the receiver's name and
/// control port. Binds `0.0.0.0:BROADCAST_PORT`; bind failure is degraded by
/// the caller (mDNS remains). The announce name is fixed per session, matching
/// the engine's per-session device name.
pub struct BroadcastResponder {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl BroadcastResponder {
    /// Bind and spawn the reply thread. The socket read timeout bounds each
    /// poll so `stop` is honoured within ~100 ms.
    pub fn bind(name: String, ctrl_port: u16) -> io::Result<Self> {
        let socket = Arc::new(UdpSocket::bind((
            std::net::Ipv4Addr::UNSPECIFIED,
            BROADCAST_PORT,
        ))?);
        socket.set_read_timeout(Some(Duration::from_millis(100)))?;
        let stop = Arc::new(AtomicBool::new(false));
        let thread = {
            let socket = Arc::clone(&socket);
            let stop = Arc::clone(&stop);
            let announce = encode_announce(&name, ctrl_port);
            std::thread::Builder::new()
                .name("hb-bcast-responder".into())
                .spawn(move || {
                    let mut buf = [0u8; MAX_PACKET];
                    while !stop.load(Ordering::SeqCst) {
                        // Timeout slice re-checks `stop`; replies are best effort.
                        if let Ok((n, peer)) = socket.recv_from(&mut buf)
                            && matches!(decode(&buf[..n]), Some(DiscoveryPacket::Discover))
                        {
                            let _ = socket.send_to(&announce, peer);
                        }
                    }
                })?
        };
        Ok(Self {
            stop,
            thread: Some(thread),
        })
    }

    /// Test seam: respond on an explicit loopback socket (no broadcast).
    #[cfg(test)]
    fn bind_for_test(name: &str, ctrl_port: u16) -> io::Result<(Self, SocketAddr)> {
        let socket = Arc::new(UdpSocket::bind("127.0.0.1:0")?);
        let addr = socket.local_addr()?;
        socket.set_read_timeout(Some(Duration::from_millis(100)))?;
        let stop = Arc::new(AtomicBool::new(false));
        let thread = {
            let socket = Arc::clone(&socket);
            let stop = Arc::clone(&stop);
            let announce = encode_announce(name, ctrl_port);
            std::thread::Builder::new()
                .name("hb-bcast-responder-test".into())
                .spawn(move || {
                    let mut buf = [0u8; MAX_PACKET];
                    while !stop.load(Ordering::SeqCst) {
                        if let Ok((n, peer)) = socket.recv_from(&mut buf)
                            && matches!(decode(&buf[..n]), Some(DiscoveryPacket::Discover))
                        {
                            let _ = socket.send_to(&announce, peer);
                        }
                    }
                })?
        };
        Ok((
            Self {
                stop,
                thread: Some(thread),
            },
            addr,
        ))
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

/// Send DISCOVER probes and collect ANNOUNCE replies until the deadline.
/// Targets: `255.255.255.255` plus every local interface's /24 directed
/// broadcast (`if-addrs`) — a machine with several adapters (VPN/Hyper-V/
/// VirtualBox) would otherwise send the global broadcast out the wrong one
/// and never reach the receiver's subnet. Dedups answers by source IP; the
/// control port comes from the payload. Errors on socket setup only — reply
/// timeouts yield an empty list, not an error.
pub fn probe(target: SocketAddr, timeout: Duration) -> io::Result<Vec<BroadcastEndpoint>> {
    let socket = UdpSocket::bind((std::net::Ipv4Addr::UNSPECIFIED, 0))?;
    socket.set_broadcast(true)?;
    socket.set_read_timeout(Some(Duration::from_millis(50)))?;
    let discover = encode_discover();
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
            && let Some(DiscoveryPacket::Announce { name, ctrl_port }) = decode(&buf[..n])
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codec_roundtrip() {
        let discover = encode_discover();
        assert_eq!(decode(&discover), Some(DiscoveryPacket::Discover));

        let announce = encode_announce("客厅接收端", 46000);
        assert_eq!(
            decode(&announce),
            Some(DiscoveryPacket::Announce {
                name: "客厅接收端".into(),
                ctrl_port: 46000,
            })
        );
    }

    #[test]
    fn decode_rejects_garbage() {
        assert_eq!(decode(b""), None);
        assert_eq!(decode(b"XXXX\x01"), None);
        assert_eq!(decode(&[b'H', b'B', b'D', b'1', 9]), None);
        // Truncated announce payload.
        let mut bad = encode_announce("abc", 46000);
        bad.truncate(8);
        assert_eq!(decode(&bad), None);
        // Name length beyond the buffer.
        let mut bad2 = encode_announce("abc", 46000);
        bad2[9] = 200;
        assert_eq!(decode(&bad2), None);
    }

    #[test]
    fn announce_name_is_truncated() {
        let long = "x".repeat(200);
        let announce = encode_announce(&long, 46000);
        assert_eq!(
            decode(&announce),
            Some(DiscoveryPacket::Announce {
                name: "x".repeat(MAX_NAME_LEN),
                ctrl_port: 46000,
            })
        );
    }

    #[test]
    fn responder_answers_discover_on_unicast() {
        let (mut responder, addr) = BroadcastResponder::bind_for_test("测试接收端", 46000).unwrap();
        let got = probe(addr, Duration::from_secs(2)).unwrap();
        responder.stop();
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].name, "测试接收端");
        assert_eq!(got[0].ctrl_addr, SocketAddr::from(([127, 0, 0, 1], 46000)));
    }

    /// Two receivers on one segment: both answers are collected, deduped by ip.
    #[test]
    fn probe_collects_multiple_receivers() {
        let (mut r1, a1) = BroadcastResponder::bind_for_test("一号", 46000).unwrap();
        let (mut r2, a2) = BroadcastResponder::bind_for_test("二号", 46000).unwrap();
        let mut got = probe(a1, Duration::from_millis(500)).unwrap();
        got.extend(probe(a2, Duration::from_millis(500)).unwrap());
        r1.stop();
        r2.stop();
        assert_eq!(got.len(), 2);
        let mut names: Vec<&str> = got.iter().map(|e| e.name.as_str()).collect();
        names.sort_unstable();
        assert_eq!(names, ["一号", "二号"]);
    }
}
