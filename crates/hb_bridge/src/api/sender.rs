//! Bridged sender session. Connection setup is asynchronous: `start` binds
//! and spawns workers, then returns; connection progress arrives via the
//! snapshot stream (`connected` / `session_id`). Audio capture (WASAPI
//! loopback) runs inside the session — audio data never crosses the FFI.

use std::net::ToSocketAddrs;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::thread;
use std::time::Duration;

use anyhow::{Result, anyhow};

use crate::api::types::SenderSnapshot;
use crate::frb_generated::{RustAutoOpaque, StreamSink};
use crate::session;

/// 采集端会话：向接收端发起 TCP 控制握手并串流本机系统声音。Windows 上
/// WASAPI loopback 采集在 Rust 侧完成；Android 上会话只建网络/引擎（供源
/// 模式），PCM 由 Kotlin 采集宿主（AudioPlaybackCapture）经 JNI 缝直喂
/// `session::android_feed`（docs/ffi.md「Android JNI」），音频数据不过 Dart。
/// 内核以 `Arc` 共享：JNI 注册表持 `Weak`，Dart 侧仍是唯一生命期所有者。
#[derive(Clone)]
pub struct SenderSession(pub(crate) RustAutoOpaque<Arc<session::SenderCore>>);

impl SenderSession {
    /// Start a sender toward `peer` ("host:port"; resolved synchronously so
    /// malformed addresses fail fast). `device` selects a loopback capture
    /// device by friendly name (None = default) — Windows only; on Android
    /// it is ignored (platform-supplied capture).
    ///
    /// `group`/`password` select the group to join: `""` for either means
    /// the default group / no password. The receiver refuses a `hello` with
    /// a different group, and answers a `challenge` when the group is
    /// password-protected (the password itself never crosses the wire).
    /// Reconnects with backoff until `stop`.
    pub fn start(
        peer: String,
        name: String,
        device: Option<String>,
        group: String,
        password: String,
    ) -> Result<SenderSession> {
        let peer_ctrl = peer
            .to_socket_addrs()?
            .next()
            .ok_or_else(|| anyhow!("peer address {peer} did not resolve"))?;
        // Android has no WASAPI: run the network/engine side only and let
        // the Kotlin capture host supply PCM through the JNI seam.
        #[cfg(any(target_os = "android", target_env = "ohos"))]
        let capture = {
            let _ = &device;
            session::CaptureMode::None
        };
        #[cfg(not(any(target_os = "android", target_env = "ohos")))]
        let capture = session::CaptureMode::Device { device };
        let core = Arc::new(session::SenderCore::start(session::SenderOptions {
            peer_ctrl,
            name,
            group,
            password,
            capture,
        })?);
        #[cfg(target_os = "android")]
        session::android_feed::register(&core);
        #[cfg(target_env = "ohos")]
        session::ohos_feed::register(&core);
        // Diagnostics panel: process-wide current sender (Weak).
        session::sender::register_current(&core);
        Ok(Self(RustAutoOpaque::new(core)))
    }

    /// Switch the loopback capture endpoint while streaming continues.
    ///
    /// Only the platform capture worker is replaced: the sender thread, the
    /// engine, keepalive/reconnect and the UDP session are untouched.
    /// `None`/blank selects the default render device. A device that cannot
    /// be opened restores the previous endpoint and returns the error.
    /// Windows only — Android/HarmonyOS get their PCM from the platform host,
    /// so they report an error instead of silently ignoring the request.
    pub fn switch_capture_device(&self, device: Option<String>) -> Result<()> {
        self.0.blocking_read().switch_capture_device(device)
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
                    let last_error = shared.effective_error();
                    let snap = SenderSnapshot {
                        running: shared.running.load(Ordering::SeqCst),
                        session_id: shared.session_id.load(Ordering::SeqCst),
                        connected: shared.connected.load(Ordering::SeqCst),
                        rtt_ms: f32::from_bits(shared.rtt_bits.load(Ordering::Relaxed)),
                        sent_packets: shared.sent_packets.load(Ordering::Relaxed),
                        level_dbfs: f32::from_bits(shared.level_dbfs_bits.load(Ordering::Relaxed)),
                        last_error,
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
