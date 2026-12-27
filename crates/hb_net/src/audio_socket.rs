//! UDP audio socket (docs/protocol.md §2 wire format lives in hb_core::packet).
//!
//! Sender side: `send_to` ships engine-produced packets to the receiver.
//! Receiver side: `recv_filtered` decodes the 24-byte header, drops anything
//! that is not a valid HarmonicBus packet or whose `stream_id` is not in the
//! host-maintained allow list, and hands the payload to the engine path.
//!
//! This type is not RT: call it from the network threads only.

use std::collections::{HashMap, HashSet};
use std::io;
use std::net::{IpAddr, SocketAddr, ToSocketAddrs, UdpSocket};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use hb_core::packet::PacketHeader;
use hb_core::types::SourceId;

/// Scratch datagram size: header 24B + 120 frames × 8B = 984B, well below
/// MTU; 2 KiB leaves headroom and still never fragments.
const DATAGRAM_CAP: usize = 2048;

/// Receiver SO_RCVBUF target. The 64 KiB default holds ~270ms of one stream
/// but overflows under the compound burst: 8 sources × a preempted playback
/// thread (the same failure class that forced RING_PKTS 256→512, where the
/// app-level ring dropped 19.5%). 512 KiB ≈ 340ms of the full 12 Mbps load;
/// best-effort — the OS may clamp it, the actual value is exposed via
/// [`AudioSocket::recv_buffer`].
const RECV_BUF_TARGET: usize = 512 * 1024;

/// DSCP EF (46 << 2 = 0xB8) → WMM `AC_VO` voice queue on 5 GHz Wi-Fi APs.
const DSCP_EF_TOS: u32 = 0xB8;

/// Shared allow list of `stream_id`s that may reach the engine. The host
/// updates it from control-plane events (`SourceJoined` / `SourceExpired`…),
/// and may additionally pin each stream to its expected source IP via
/// [`StreamFilter::note_peer`] (cheap anti-spoof hardening, see there).
///
/// The locks are only taken by non-RT network/host threads, never by a path
/// that has already entered `recv_filtered`'s receive loop with data in hand.
#[derive(Debug, Default)]
pub struct StreamFilter {
    ids: Mutex<HashSet<SourceId>>,
    /// 每流已钉扎的预期源 IP：`recv_filtered` 丢弃「id 在白名单但源 IP 与记录
    /// 不符」的包（同 id 伪造源的最廉价加固）。只按 IP 钉，不按端口——TCP 控制
    /// 连接与 UDP 音频的临时端口本就不同。
    peers: Mutex<HashMap<SourceId, IpAddr>>,
}

impl StreamFilter {
    /// Empty allow list.
    pub fn new() -> Self {
        Self::default()
    }

    /// Allow packets of `stream_id`.
    pub fn insert(&self, stream_id: SourceId) {
        self.ids.lock().unwrap().insert(stream_id);
    }

    /// Stop allowing packets of `stream_id` (also clears its source-IP pin,
    /// if any — the next join re-pins via [`StreamFilter::note_peer`]).
    pub fn remove(&self, stream_id: SourceId) {
        self.ids.lock().unwrap().remove(&stream_id);
        self.peers.lock().unwrap().remove(&stream_id);
    }

    /// Whether packets of `stream_id` currently pass.
    pub fn contains(&self, stream_id: SourceId) -> bool {
        self.ids.lock().unwrap().contains(&stream_id)
    }

    /// Pin the expected source IP of `stream_id`. Once pinned,
    /// [`AudioSocket::recv_filtered`] drops packets of this id arriving from
    /// any other IP (counted in `dropped_packets`). Streams without a pin
    /// keep the old behavior: their source IP is not checked.
    pub fn note_peer(&self, stream_id: SourceId, ip: IpAddr) {
        self.peers.lock().unwrap().insert(stream_id, ip);
    }

    /// Replace the pinned source IP of `stream_id`, returning the previous pin
    /// if one was present. Does not modify the allow list itself: callers must
    /// still manage membership via [`StreamFilter::insert`] /
    /// [`StreamFilter::remove`].
    pub fn repin(&self, stream_id: SourceId, ip: IpAddr) -> Option<IpAddr> {
        self.peers.lock().unwrap().insert(stream_id, ip)
    }

    /// Clear the pinned source IP of `stream_id` without removing it from the
    /// allow list (the next join or [`StreamFilter::repin`] re-pins it).
    pub fn reset_peer(&self, stream_id: SourceId) {
        self.peers.lock().unwrap().remove(&stream_id);
    }

    /// Pinned source IP of `stream_id`, if any.
    pub fn peer_of(&self, stream_id: SourceId) -> Option<IpAddr> {
        self.peers.lock().unwrap().get(&stream_id).copied()
    }

    /// Number of allowed stream ids.
    pub fn len(&self) -> usize {
        self.ids.lock().unwrap().len()
    }

    /// Whether no stream is allowed.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

/// One accepted audio datagram. The full packet (header + payload) was
/// copied into the caller's buffer, ready to hand to
/// `ReceiverEngine::on_udp_packet(&buf[..packet_bytes])`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RecvAudio {
    /// Sender's UDP address (ephemeral port of the client's audio socket).
    pub addr: SocketAddr,
    /// Decoded 24-byte header (stream_id / seq / capture_ts_ns / flags…).
    pub header: PacketHeader,
    /// Number of packet bytes written into the caller's buffer.
    pub packet_bytes: usize,
}

/// Bound UDP socket for the audio plane.
pub struct AudioSocket {
    sock: UdpSocket,
    stop: AtomicBool,
    dropped: AtomicU64,
    /// SO_RCVBUF as the OS actually granted it (may differ from the target).
    recv_buf: usize,
    /// Best-effort IP_TOS / IPV6_TCLASS read back after requesting DSCP EF (0xB8).
    dscp_tos: Option<u32>,
}

impl AudioSocket {
    /// Bind `0.0.0.0:port` (the receiver's default: `AUDIO_PORT`).
    pub fn open(port: u16) -> io::Result<Self> {
        Self::bind_addr(format!("0.0.0.0:{port}").as_str())
    }

    /// Bind an explicit local address (tests use `127.0.0.1:0`).
    pub fn bind_addr<A: ToSocketAddrs>(addr: A) -> io::Result<Self> {
        let sock = UdpSocket::bind(addr)?;
        sock.set_read_timeout(Some(Duration::from_millis(100)))?;
        #[cfg(windows)]
        disable_udp_conn_reset(&sock);
        let recv_buf = tune_recv_buffer(&sock);
        let dscp_tos = tune_dscp_ef(&sock);
        Ok(Self {
            sock,
            stop: AtomicBool::new(false),
            dropped: AtomicU64::new(0),
            recv_buf,
            dscp_tos,
        })
    }

    /// SO_RCVBUF the OS granted at bind time (diagnostics: a value far below
    /// the target means the host clamped it — app-level bursts then rely on
    /// the engine ring alone).
    pub fn recv_buffer(&self) -> usize {
        self.recv_buf
    }

    /// IP_TOS / IPV6_TCLASS value read back after best-effort DSCP EF (`0xB8`)
    /// setup, or `None` if the platform rejected or did not report it.
    pub fn dscp_tos(&self) -> Option<u32> {
        self.dscp_tos
    }

    /// Local bound address (resolves the ephemeral port chosen by `:0`).
    pub fn local_addr(&self) -> io::Result<SocketAddr> {
        self.sock.local_addr()
    }

    /// Send one packet (header + payload, as produced by the sender engine).
    pub fn send_to(&self, remote: SocketAddr, packet: &[u8]) -> io::Result<()> {
        self.sock.send_to(packet, remote).map(|_| ())
    }

    /// Blocking receive that keeps only packets whose `stream_id` is allowed.
    /// Invalid packets (bad magic/version/length) and filtered-out streams
    /// are counted in [`AudioSocket::dropped_packets`] and never returned.
    ///
    /// Returns `Ok(None)` once [`AudioSocket::stop`] was called, `Err` on a
    /// real socket error. `buf` must hold a whole datagram (max
    /// `HEADER_LEN + 120*8` = 984 bytes); the packet (header included) is
    /// copied there.
    pub fn recv_filtered(
        &self,
        buf: &mut [u8],
        filter: &StreamFilter,
    ) -> io::Result<Option<RecvAudio>> {
        let mut scratch = [0u8; DATAGRAM_CAP];
        loop {
            if self.stop.load(Ordering::SeqCst) {
                return Ok(None);
            }
            let (n, addr) = match self.sock.recv_from(&mut scratch) {
                Ok(v) => v,
                // Windows: UDP recv fails with ConnectionReset after an ICMP
                // port-unreachable from an earlier send — never a real error.
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock
                            | io::ErrorKind::TimedOut
                            | io::ErrorKind::ConnectionReset
                            | io::ErrorKind::Interrupted
                    ) =>
                {
                    continue;
                }
                Err(e) => return Err(e),
            };
            let Ok((header, _payload)) = PacketHeader::decode_packet(&scratch[..n]) else {
                self.dropped.fetch_add(1, Ordering::Relaxed);
                continue;
            };
            if !filter.contains(header.stream_id) {
                self.dropped.fetch_add(1, Ordering::Relaxed);
                continue;
            }
            // 同 id 但换了源 IP：按伪造丢弃（廉价加固；未钉扎 IP 的流不拦，
            // 兼容旧行为）。只比 IP 不比端口——UDP 音频与 TCP 控制的临时端口
            // 本就不同。
            if filter
                .peer_of(header.stream_id)
                .is_some_and(|expected| expected != addr.ip())
            {
                self.dropped.fetch_add(1, Ordering::Relaxed);
                continue;
            }
            if n > buf.len() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("packet buffer too small: need {n} bytes"),
                ));
            }
            buf[..n].copy_from_slice(&scratch[..n]);
            return Ok(Some(RecvAudio {
                addr,
                header,
                packet_bytes: n,
            }));
        }
    }

    /// Make pending/future `recv_filtered` calls return `Ok(None)`. This does
    /// not close the socket; `send_to` keeps working.
    pub fn stop(&self) {
        self.stop.store(true, Ordering::SeqCst);
    }

    /// Number of datagrams dropped so far (bad format or filtered stream).
    pub fn dropped_packets(&self) -> u64 {
        self.dropped.load(Ordering::Relaxed)
    }

    /// Override the internal recv timeout (default 100ms; bounds how long
    /// `stop()` takes to be observed by a blocked receive loop).
    pub fn set_tick(&mut self, tick: Duration) {
        let _ = self.sock.set_read_timeout(Some(tick));
    }
}

/// Best-effort SO_RCVBUF bump; returns what the OS granted (0 = query failed).
fn tune_recv_buffer(sock: &UdpSocket) -> usize {
    let s2: socket2::SockRef = sock.into();
    let _ = s2.set_recv_buffer_size(RECV_BUF_TARGET);
    s2.recv_buffer_size().unwrap_or(0)
}

/// Best-effort DSCP EF (`0xB8`, WMM `AC_VO`) on the UDP audio socket.
///
/// Windows silently ignores or rejects `IP_TOS` depending on policy, so errors
/// never fail socket binding. On Unix/Android/HarmonyOS, emits one concise
/// diagnostic line so field verification can confirm whether the kernel accepted
/// the marking.
fn tune_dscp_ef(sock: &UdpSocket) -> Option<u32> {
    let s2: socket2::SockRef = sock.into();
    let is_v6 = sock.local_addr().is_ok_and(|a| a.is_ipv6());

    let (set_res, read_back) = if is_v6 {
        #[cfg(unix)]
        {
            let v6_res = s2.set_tclass_v6(DSCP_EF_TOS);
            // Dual-stack IPv6 sockets also carry IPv4-mapped datagrams.
            let _ = s2.set_tos_v4(DSCP_EF_TOS);
            let actual = s2.tclass_v6().ok();
            (v6_res, actual)
        }
        #[cfg(not(unix))]
        {
            let v4_res = s2.set_tos_v4(DSCP_EF_TOS);
            let actual = s2.tos_v4().ok();
            (v4_res, actual)
        }
    } else {
        let v4_res = s2.set_tos_v4(DSCP_EF_TOS);
        let actual = s2.tos_v4().ok();
        (v4_res, actual)
    };

    #[cfg(not(windows))]
    {
        let status = match (&set_res, read_back) {
            (Ok(()), Some(v)) => format!("ok actual=0x{v:02x}"),
            (Ok(()), None) => "ok actual=unknown".to_owned(),
            (Err(e), _) => format!("err({e})"),
        };
        let msg = format!("hb_net: audio_socket dscp_ef(0x{DSCP_EF_TOS:02x}) v6={is_v6} {status}");
        eprintln!("{msg}");
        #[cfg(target_env = "ohos")]
        ohos_hilog_info(&msg);
    }

    #[cfg(windows)]
    let _ = &set_res;

    set_res.ok().and(read_back)
}

#[cfg(target_env = "ohos")]
fn ohos_hilog_info(msg: &str) {
    use std::ffi::CString;
    #[link(name = "hilog_ndk.z")]
    unsafe extern "C" {
        fn OH_LOG_Print(
            log_type: i32,
            level: i32,
            domain: u32,
            tag: *const core::ffi::c_char,
            fmt: *const core::ffi::c_char,
            ...
        ) -> i32;
    }
    const LOG_APP: i32 = 0;
    const LOG_INFO: i32 = 4;
    if let Ok(c_msg) = CString::new(msg) {
        unsafe {
            let _ = OH_LOG_Print(
                LOG_APP,
                LOG_INFO,
                0x0201,
                c"HarmonicBus".as_ptr(),
                c"%{public}s".as_ptr(),
                c_msg.as_ptr(),
            );
        }
    }
}

/// Windows: turn off the per-socket `WSAECONNRESET` behavior. An ICMP
/// port-unreachable from an earlier `send_to` otherwise (a) makes every
/// subsequent `recv_from` fail until the error is consumed and (b) keeps the
/// bound port reserved after stop+drop, breaking the immediate rebind the UI
/// depends on. The recv loop still tolerates ConnectionReset as belt-and-
/// braces for platforms/settings where the ioctl is unavailable.
#[cfg(windows)]
fn disable_udp_conn_reset(sock: &UdpSocket) {
    use std::os::windows::io::AsRawSocket;
    use windows_sys::Win32::Networking::WinSock::{SIO_UDP_CONNRESET, WSAIoctl};

    const FALSE: u32 = 0;
    let mut returned: u32 = 0;
    let _ = unsafe {
        WSAIoctl(
            sock.as_raw_socket() as usize,
            SIO_UDP_CONNRESET,
            &FALSE as *const u32 as *const core::ffi::c_void,
            core::mem::size_of::<u32>() as u32,
            core::ptr::null_mut(),
            0,
            &mut returned,
            core::ptr::null_mut(),
            None,
        )
    };
}

#[cfg(test)]
mod tests {
    use super::*;
    use hb_core::packet::{HEADER_LEN, MAX_FRAMES_PER_PACKET};
    use std::sync::Arc;
    use std::thread;

    fn make_packet(stream_id: u32, seq: u32, frames: u16) -> Vec<u8> {
        let h = PacketHeader {
            flags: 0,
            stream_id,
            seq,
            capture_ts_ns: 1234,
            frames,
        };
        let mut buf = vec![0u8; HEADER_LEN + frames as usize * 8];
        h.encode_into((&mut buf[..HEADER_LEN]).try_into().unwrap());
        buf
    }

    #[test]
    fn recv_filters_by_stream_id_and_counts_drops() {
        let srv = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let cli = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let srv_addr = srv.local_addr().unwrap();

        let filter = StreamFilter::new();
        filter.insert(5);

        // 坏包/未授权流先发：recv 循环在等合法包的过程中把它们丢掉并计数。
        cli.send_to(srv_addr, &make_packet(6, 1, 2)).unwrap(); // 未授权流
        cli.send_to(srv_addr, &[0u8; 40]).unwrap(); // 坏 magic
        cli.send_to(srv_addr, &make_packet(5, 0, 2)).unwrap(); // 合法包

        let mut buf = [0u8; 984];
        let got = srv.recv_filtered(&mut buf, &filter).unwrap().unwrap();
        assert_eq!(got.header.stream_id, 5);
        assert_eq!(got.header.seq, 0);
        assert_eq!(got.header.frames, 2);
        assert_eq!(got.packet_bytes, HEADER_LEN + 16);
        assert_eq!(got.addr.port(), cli.local_addr().unwrap().port());
        assert_eq!(srv.dropped_packets(), 2);
        assert!(filter.contains(5));
        assert!(!filter.contains(6));
    }

    /// 源 IP 钉扎的过滤表语义：note_peer 记录、peer_of 读回、repin 返回旧 IP
    /// 并切换钉扎、reset_peer 只清钉扎保留白名单、remove 连钉扎一起清。
    #[test]
    fn stream_filter_pins_and_clears_expected_peer() {
        let f = StreamFilter::new();
        assert_eq!(f.peer_of(5), None);
        let peer_a = IpAddr::from([192, 168, 1, 16]);
        let peer_b = IpAddr::from([192, 168, 1, 22]);
        f.insert(5);
        f.note_peer(5, peer_a);
        assert_eq!(f.peer_of(5), Some(peer_a));
        assert_eq!(f.repin(5, peer_b), Some(peer_a));
        assert_eq!(f.peer_of(5), Some(peer_b));
        assert!(f.contains(5), "repin 不应改变白名单成员状态");
        f.reset_peer(5);
        assert_eq!(f.peer_of(5), None, "reset_peer 必须清除钉扎");
        assert!(f.contains(5), "reset_peer 不应把流移出白名单");
        // repin 对尚未入白名单的流也不得擅自放行。
        assert_eq!(f.repin(99, peer_a), None);
        assert!(!f.contains(99), "repin 不得绕过白名单直接放行");
        assert_eq!(f.peer_of(99), Some(peer_a));
        f.remove(5);
        assert_eq!(f.peer_of(5), None, "remove 必须连钉扎一起清");
        assert!(!f.contains(5));
    }

    /// 漫游换 IP 重钉扎：repin 后新 IP 放行、旧 IP 按伪造丢弃并计数；
    /// reset_peer 后暂时解除钉扎，两者均可进入（保留防伪造语义）。
    #[test]
    fn recv_follows_repin_and_reset_peer() {
        let srv = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let srv_addr = srv.local_addr().unwrap();
        let cli_a = UdpSocket::bind("127.0.0.1:0").unwrap();
        let Ok(cli_b) = UdpSocket::bind("127.0.0.2:0") else {
            return;
        };
        let ip_a = cli_a.local_addr().unwrap().ip();
        let ip_b = cli_b.local_addr().unwrap().ip();
        let filter = StreamFilter::new();
        filter.insert(7);
        filter.note_peer(7, ip_a);
        let mut buf = [0u8; 984];

        // 漫游换 IP：repin 到 b 后，a 的迟到包被丢弃，b 的包放行。
        assert_eq!(filter.repin(7, ip_b), Some(ip_a));
        cli_a.send_to(&make_packet(7, 1, 2), srv_addr).unwrap();
        cli_b.send_to(&make_packet(7, 2, 2), srv_addr).unwrap();
        let got = srv.recv_filtered(&mut buf, &filter).unwrap().unwrap();
        assert_eq!(got.header.seq, 2, "repin 后的新 IP 必须放行");
        assert_eq!(got.addr.ip(), ip_b);
        assert_eq!(srv.dropped_packets(), 1, "repin 前的旧 IP 包必须丢弃");

        // reset_peer 清钉扎但保留白名单：a 的包恢复放行。
        filter.reset_peer(7);
        cli_a.send_to(&make_packet(7, 3, 2), srv_addr).unwrap();
        let got = srv.recv_filtered(&mut buf, &filter).unwrap().unwrap();
        assert_eq!(got.header.seq, 3);
        assert_eq!(got.addr.ip(), ip_a);
        assert_eq!(srv.dropped_packets(), 1);
    }

    /// 回归（2026-11-08 审查）：白名单里的 stream_id 换了一个源 IP 发包，
    /// 必须按伪造丢弃并计数；钉扎过的 IP 放行；未钉扎的流保持旧行为。
    /// 用回环 /8 的第二个地址（127.0.0.2）充当“另一台主机”。
    #[test]
    fn recv_drops_same_stream_id_from_a_different_source_ip() {
        let srv = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let srv_addr = srv.local_addr().unwrap();
        let cli_a = UdpSocket::bind("127.0.0.1:0").unwrap();
        let Ok(cli_b) = UdpSocket::bind("127.0.0.2:0") else {
            // 平台不支持绑定回环 /8 的其他地址：无法构造异源场景，跳过。
            return;
        };
        let filter = StreamFilter::new();
        filter.insert(5);
        let mut buf = [0u8; 984];

        // 未钉扎：谁的包都放行（旧行为，向后兼容）。
        cli_b.send_to(&make_packet(5, 0, 2), srv_addr).unwrap();
        let got = srv.recv_filtered(&mut buf, &filter).unwrap().unwrap();
        assert_eq!(got.addr.ip().to_string(), "127.0.0.2");

        // 钉扎到 a 之后：b 的同 id 包被丢并计数，a 的放行。
        filter.note_peer(5, cli_a.local_addr().unwrap().ip());
        cli_b.send_to(&make_packet(5, 1, 2), srv_addr).unwrap();
        cli_a.send_to(&make_packet(5, 2, 2), srv_addr).unwrap();
        let got = srv.recv_filtered(&mut buf, &filter).unwrap().unwrap();
        assert_eq!(got.header.seq, 2, "钉扎 IP 的包必须放行");
        assert_eq!(got.addr.ip().to_string(), "127.0.0.1");
        assert_eq!(srv.dropped_packets(), 1, "异源同 id 包必须计一次丢弃");

        // 白名单移除再恢复（模拟重连）：钉扎一并清除，b 又能发进来。
        filter.remove(5);
        filter.insert(5);
        cli_b.send_to(&make_packet(5, 3, 2), srv_addr).unwrap();
        let got = srv.recv_filtered(&mut buf, &filter).unwrap().unwrap();
        assert_eq!(got.header.seq, 3);
        assert_eq!(srv.dropped_packets(), 1);
    }

    #[test]
    fn recv_sees_every_allowed_packet_in_order() {
        let srv = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let cli = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let srv_addr = srv.local_addr().unwrap();
        let filter = StreamFilter::new();
        filter.insert(9);

        for seq in 0..4u32 {
            cli.send_to(srv_addr, &make_packet(9, seq, MAX_FRAMES_PER_PACKET))
                .unwrap();
        }
        let mut buf = vec![0u8; HEADER_LEN + MAX_FRAMES_PER_PACKET as usize * 8];
        for seq in 0..4u32 {
            let got = srv.recv_filtered(&mut buf, &filter).unwrap().unwrap();
            assert_eq!(got.header.seq, seq);
            assert_eq!(got.packet_bytes, buf.len());
        }
        assert_eq!(srv.dropped_packets(), 0);
    }

    #[test]
    fn bind_reports_a_granted_recv_buffer() {
        let srv = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        // Best-effort: the OS may clamp, but must grant something usable and
        // at least the historical default.
        assert!(
            srv.recv_buffer() >= 64 * 1024,
            "rcvbuf={}",
            srv.recv_buffer()
        );
    }

    #[test]
    fn bind_applies_dscp_ef_best_effort_without_failing() {
        let srv = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        // Best-effort: on Windows policy may ignore IP_TOS; on Unix/Linux/Android/OHOS
        // the kernel normally reflects 0xB8 (DSCP EF). Either way, bind must succeed
        // and any reported value must be a valid 8-bit TOS field.
        if let Some(tos) = srv.dscp_tos() {
            assert!(tos <= 0xFF, "unexpected tos={tos:#x}");
            #[cfg(unix)]
            assert_eq!(tos, DSCP_EF_TOS);
        }
    }

    #[test]
    fn stop_unblocks_recv() {
        let srv = Arc::new(AudioSocket::bind_addr("127.0.0.1:0").unwrap());
        let filter = StreamFilter::new();
        let handle = {
            let srv = Arc::clone(&srv);
            thread::spawn(move || {
                let mut buf = [0u8; 984];
                srv.recv_filtered(&mut buf, &filter)
            })
        };
        thread::sleep(Duration::from_millis(50));
        srv.stop();
        let res = handle.join().unwrap().unwrap();
        assert!(res.is_none());
    }

    #[test]
    fn too_small_packet_buffer_is_an_error() {
        let srv = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let cli = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let srv_addr = srv.local_addr().unwrap();
        let filter = StreamFilter::new();
        filter.insert(3);
        cli.send_to(srv_addr, &make_packet(3, 0, 4)).unwrap();
        let mut tiny = [0u8; 8]; // 需要 24+32 字节
        let err = srv.recv_filtered(&mut tiny, &filter).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }

    /// UI stop → start binds `AUDIO_PORT` again immediately. On Windows a
    /// datagram socket keeps the port reserved while a *failed* send lingers
    /// (ICMP port-unreachable), so the teardown order matters: `stop()` then
    /// drop, and the new socket must bind without a retry loop.
    #[test]
    fn audio_port_is_rebindable_immediately_after_stop_and_drop() {
        let srv = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let addr = srv.local_addr().unwrap();
        // A peer that sent one datagram, then a send into the void: the
        // receiver may get an ICMP reset queued on the socket.
        let cli = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        cli.send_to(addr, &make_packet(1, 0, 2)).unwrap();
        let filter = StreamFilter::new();
        filter.insert(1);
        let mut buf = [0u8; 984];
        assert!(srv.recv_filtered(&mut buf, &filter).unwrap().is_some());
        // Send to a port nobody listens on, so a reset can arrive late.
        let dead = AudioSocket::bind_addr("127.0.0.1:0").unwrap();
        let dead_addr = dead.local_addr().unwrap();
        drop(dead);
        let _ = cli.send_to(dead_addr, &make_packet(1, 1, 2));

        srv.stop();
        drop(srv);

        let reborn = AudioSocket::bind_addr(addr)
            .expect("audio port must be rebindable immediately after stop+drop");
        assert_eq!(reborn.local_addr().unwrap(), addr);
    }
}
