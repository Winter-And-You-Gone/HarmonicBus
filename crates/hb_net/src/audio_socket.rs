//! UDP audio socket (docs/protocol.md §2 wire format lives in hb_core::packet).
//!
//! Sender side: `send_to` ships engine-produced packets to the receiver.
//! Receiver side: `recv_filtered` decodes the 24-byte header, drops anything
//! that is not a valid HarmonicBus packet or whose `stream_id` is not in the
//! host-maintained allow list, and hands the payload to the engine path.
//!
//! This type is not RT: call it from the network threads only.

use std::collections::HashSet;
use std::io;
use std::net::{SocketAddr, ToSocketAddrs, UdpSocket};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use hb_core::packet::PacketHeader;
use hb_core::types::SourceId;

/// Scratch datagram size: header 24B + 120 frames × 8B = 984B, well below
/// MTU; 2 KiB leaves headroom and still never fragments.
const DATAGRAM_CAP: usize = 2048;

/// Shared allow list of `stream_id`s that may reach the engine. The host
/// updates it from control-plane events (`SourceJoined` / `SourceExpired`…).
///
/// The lock is only taken by non-RT network/host threads, never by a path
/// that has already entered `recv_filtered`'s receive loop with data in hand.
#[derive(Debug, Default)]
pub struct StreamFilter {
    ids: Mutex<HashSet<SourceId>>,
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

    /// Stop allowing packets of `stream_id`.
    pub fn remove(&self, stream_id: SourceId) {
        self.ids.lock().unwrap().remove(&stream_id);
    }

    /// Whether packets of `stream_id` currently pass.
    pub fn contains(&self, stream_id: SourceId) -> bool {
        self.ids.lock().unwrap().contains(&stream_id)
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
        Ok(Self {
            sock,
            stop: AtomicBool::new(false),
            dropped: AtomicU64::new(0),
        })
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
