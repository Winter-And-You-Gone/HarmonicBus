//! Bridged receiver session. Dart owns the handle; `stop` is deterministic
//! (Drop is only the backstop). Snapshot streams push at 1 Hz; each listener
//! runs on its own pusher thread.

use std::sync::atomic::Ordering;
use std::thread;
use std::time::Duration;

use anyhow::Result;

use crate::api::types::{ReceiverSnapshot, SourceSnapshot};
use crate::frb_generated::{RustAutoOpaque, StreamSink};
use crate::session;

/// 接收端会话：绑定 TCP 控制 + UDP 音频（mDNS 广播），混音播放走本机默认
/// 输出设备（音频数据不过桥）。
#[derive(Clone)]
pub struct ReceiverSession(pub(crate) RustAutoOpaque<session::ReceiverCore>);

impl ReceiverSession {
    /// Start a receiver: bind control 46000 + audio 46001, advertise mDNS,
    /// open the default output device. Fails synchronously on bind/device
    /// errors.
    pub fn start(name: String, jitter_ms: f32) -> Result<ReceiverSession> {
        let core =
            session::ReceiverCore::start(session::ReceiverOptions::production(name, jitter_ms))?;
        Ok(Self(RustAutoOpaque::new(core)))
    }

    /// Kick every live source (bye), flush, and tear down. Idempotent.
    pub fn stop(&self) -> Result<()> {
        self.0.blocking_read().stop();
        Ok(())
    }

    /// Set one source's gain in dB (applied by the engine; unknown ids are
    /// ignored, matching the engine contract).
    pub fn set_source_gain(&self, stream_id: u32, gain_db: f32) -> Result<()> {
        self.0.blocking_read().set_source_gain(stream_id, gain_db);
        Ok(())
    }

    /// Mute/unmute one source (unknown ids are ignored).
    pub fn set_source_mute(&self, stream_id: u32, muted: bool) -> Result<()> {
        self.0.blocking_read().set_source_mute(stream_id, muted);
        Ok(())
    }

    /// 1 Hz statistics snapshots (mixer view). Pushes immediately, then once
    /// per second; the final item carries `running == false` after stop
    /// (within one tick). Ends when the Dart side cancels the subscription.
    pub fn snapshot_stream(&self, sink: StreamSink<ReceiverSnapshot>) -> Result<()> {
        let shared = self.0.blocking_read().shared();
        thread::Builder::new()
            .name("hb-bridge-rx-snapshot".into())
            .spawn(move || {
                loop {
                    let snap = ReceiverSnapshot {
                        running: shared.running.load(Ordering::SeqCst),
                        sources: shared
                            .sources
                            .lock()
                            .unwrap()
                            .iter()
                            .map(SourceSnapshot::from)
                            .collect(),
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
