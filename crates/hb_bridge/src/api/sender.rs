//! Bridged sender session. Connection setup is asynchronous: `start` binds
//! and spawns workers, then returns; connection progress arrives via the
//! snapshot stream (`connected` / `session_id`). Audio capture (WASAPI
//! loopback) runs inside the session — audio data never crosses the FFI.

use std::net::ToSocketAddrs;
use std::sync::atomic::Ordering;
use std::thread;
use std::time::Duration;

use anyhow::{Result, anyhow};

use crate::api::types::SenderSnapshot;
use crate::frb_generated::{RustAutoOpaque, StreamSink};
use crate::session;

/// 采集端会话：向接收端发起 TCP 控制握手并串流本机系统声音（WASAPI
/// loopback 采集在 Rust 侧完成，音频数据不过桥）。
#[derive(Clone)]
pub struct SenderSession(pub(crate) RustAutoOpaque<session::SenderCore>);

impl SenderSession {
    /// Start a sender toward `peer` ("host:port"; resolved synchronously so
    /// malformed addresses fail fast). `device` selects a loopback capture
    /// device by friendly name (None = default). Reconnects with backoff
    /// until `stop`.
    pub fn start(peer: String, name: String, device: Option<String>) -> Result<SenderSession> {
        let peer_ctrl = peer
            .to_socket_addrs()?
            .next()
            .ok_or_else(|| anyhow!("peer address {peer} did not resolve"))?;
        let core = session::SenderCore::start(session::SenderOptions {
            peer_ctrl,
            name,
            capture: session::CaptureMode::Device { device },
        })?;
        Ok(Self(RustAutoOpaque::new(core)))
    }

    /// Send bye (flushed) and tear down workers. Idempotent.
    pub fn stop(&self) -> Result<()> {
        self.0.blocking_read().stop();
        Ok(())
    }

    /// 1 Hz statistics snapshots. Pushes immediately, then once per second;
    /// the final item carries `running == false` after stop (within one
    /// tick). Ends when the Dart side cancels the subscription.
    pub fn snapshot_stream(&self, sink: StreamSink<SenderSnapshot>) -> Result<()> {
        let shared = self.0.blocking_read().shared();
        thread::Builder::new()
            .name("hb-bridge-tx-snapshot".into())
            .spawn(move || {
                loop {
                    let snap = SenderSnapshot {
                        running: shared.running.load(Ordering::SeqCst),
                        session_id: shared.session_id.load(Ordering::SeqCst),
                        connected: shared.connected.load(Ordering::SeqCst),
                        rtt_ms: f32::from_bits(shared.rtt_bits.load(Ordering::Relaxed)),
                        sent_packets: shared.sent_packets.load(Ordering::Relaxed),
                        level_dbfs: f32::from_bits(shared.level_dbfs_bits.load(Ordering::Relaxed)),
                    };
                    if sink.add(snap).is_err() {
                        return; // Dart listener closed
                    }
                    if !shared.running.load(Ordering::SeqCst) {
                        return;
                    }
                    thread::sleep(Duration::from_secs(1));
                }
            })?;
        Ok(())
    }
}
