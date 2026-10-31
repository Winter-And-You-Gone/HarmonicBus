//! Bridged receiver session. Dart owns the handle; `stop` is deterministic
//! (Drop is only the backstop). Snapshot streams push at 1 Hz; each listener
//! runs on its own pusher thread.

use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::thread;
use std::time::Duration;

use anyhow::{Result, anyhow};

use crate::api::types::{ReceiverSnapshot, SourceSnapshot};
use crate::frb_generated::{RustAutoOpaque, StreamSink};
use crate::session;

/// Process-wide jitter-target override (f32 bits; 0 = unset). Applied by
/// the next [`ReceiverSession::start`]; see [`set_jitter_target_now`].
static JITTER_TARGET_OVERRIDE: AtomicU32 = AtomicU32::new(0);

/// How long a beaconed sender stays listed without a fresh beacon.
///
/// Five beacon intervals: a device that misses two or three broadcasts stays
/// put. `stale` is reported at a third of this, so the row greys out well
/// before it disappears.
const SENDER_TTL: Duration = Duration::from_secs(10);

/// One device that could send audio to this receiver (接收端设备列表的一行).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DiscoveredSender {
    /// Device display name — also the identity the whitelist keys on, so a
    /// rename deliberately invalidates an old selection.
    pub name: String,
    /// Source IP of the beacon.
    pub host: String,
    /// No beacon for a while: probably gone, show it greyed out.
    pub stale: bool,
}

impl From<hb_net::SenderBeacon> for DiscoveredSender {
    fn from(s: hb_net::SenderBeacon) -> Self {
        Self {
            name: s.name,
            host: s.ip.to_string(),
            stale: s.stale,
        }
    }
}

/// Engine watermark limits (hb_core clamps to the same range).
const JITTER_MIN_MS: f32 = 2.0;
const JITTER_MAX_MS: f32 = 250.0;

/// Set the jitter-buffer target used by the **next** receiver start.
///
/// `hb_core` fixes each `ReceiverRt`'s watermark at construction
/// (`ReceiverEngine::new`), so a session that is already running keeps its
/// current target; the value is stored and applied when the UI next calls
/// [`ReceiverSession::start`]. This lets the settings page change the tier
/// without restarting the application. Values are clamped to 2..=250 ms;
/// non-finite input is rejected.
#[flutter_rust_bridge::frb(sync)]
pub fn set_jitter_target_now(jitter_ms: f32) -> Result<()> {
    if !jitter_ms.is_finite() {
        return Err(anyhow!("jitter target must be finite"));
    }
    JITTER_TARGET_OVERRIDE.store(
        jitter_ms.clamp(JITTER_MIN_MS, JITTER_MAX_MS).to_bits(),
        Ordering::SeqCst,
    );
    Ok(())
}

/// Current override, falling back to the caller's value.
fn jitter_override(fallback: f32) -> f32 {
    let bits = JITTER_TARGET_OVERRIDE.load(Ordering::SeqCst);
    if bits == 0 {
        fallback
    } else {
        f32::from_bits(bits)
    }
}

/// Mark the override as applied (only after a successful start).
fn clear_jitter_override() {
    JITTER_TARGET_OVERRIDE.store(0, Ordering::SeqCst);
}

/// 接收端会话：绑定 TCP 控制 + UDP 音频（UDP 广播应答发现），混音播放走本机默认
/// 输出设备（音频数据不过桥）。
#[derive(Clone)]
pub struct ReceiverSession(pub(crate) RustAutoOpaque<Arc<session::ReceiverCore>>);

impl ReceiverSession {
    /// Start a receiver: bind control 46000 + audio 46001, answer discovery probes,
    /// open the default output device. Fails synchronously on bind/device
    /// errors.
    ///
    /// `group`/`password` define the group this receiver serves: `""` for
    /// either means the default group / no password. Only senders declaring
    /// the same group are admitted; a non-empty password switches admission
    /// to a challenge–response the sender must answer with the same password.
    pub fn start(
        name: String,
        jitter_ms: f32,
        group: String,
        password: String,
    ) -> Result<ReceiverSession> {
        Self::start_with_output(name, jitter_ms, group, password, None)
    }

    /// Same as [`Self::start`] but plays through a named render endpoint
    /// (Windows: a friendly name from [`crate::api::system::list_audio_devices`]).
    /// `None`/blank means the system default device. Non-Windows targets
    /// ignore it (the platform picks its own output).
    pub fn start_with_output(
        name: String,
        jitter_ms: f32,
        group: String,
        password: String,
        output_device: Option<String>,
    ) -> Result<ReceiverSession> {
        if !jitter_ms.is_finite() {
            return Err(anyhow!("jitter target must be finite"));
        }
        let jitter_ms = jitter_override(jitter_ms).clamp(JITTER_MIN_MS, JITTER_MAX_MS);
        let output_device = output_device.filter(|d| !d.trim().is_empty());
        let core = Arc::new(session::ReceiverCore::start(
            session::ReceiverOptions::production(name, jitter_ms, group, password, output_device),
        )?);
        // Android keep-alive service probes this registry (foreground
        // service + WifiLock while the receiver runs in the background).
        #[cfg(target_os = "android")]
        session::receiver_android::register(&core);
        // Diagnostics panel: process-wide current receiver (Weak).
        session::receiver::register_current(&core);
        clear_jitter_override();
        Ok(Self(RustAutoOpaque::new(core)))
    }

    /// Switch the playback endpoint while the session keeps running.
    ///
    /// Only the platform playback worker is replaced: sources, jitter
    /// buffers, RTT and the whole TCP/UDP session are preserved (a brief
    /// silence of a few tens of ms while the device reopens is expected).
    /// `None`/blank selects the system default device. If the new device
    /// cannot be opened, the previous endpoint is restored and the error is
    /// returned to the caller.
    pub fn switch_output_device(&self, device: Option<String>) -> Result<()> {
        self.0.blocking_read().switch_output_device(device)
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

    /// Devices currently beaconing on this segment (接收端设备列表).
    ///
    /// `stale` marks a device that stopped beaconing a while ago: still listed
    /// (so the row does not jump) but shown greyed out.
    pub fn senders(&self) -> Result<Vec<DiscoveredSender>> {
        Ok(self
            .0
            .blocking_read()
            .senders(SENDER_TTL)
            .into_iter()
            .map(DiscoveredSender::from)
            .collect())
    }

    /// Which devices may join: `None` = 全部接收, `Some(names)` = only these.
    ///
    /// `invite` lists the device names the receiver should actively ask to
    /// connect (单台勾选). Names not currently beaconing are ignored; passing
    /// an empty list (or 全部接收) relies on senders dialling in on their own.
    pub fn set_selection(
        &self,
        accept_all: bool,
        names: Vec<String>,
        invite: Vec<String>,
    ) -> Result<()> {
        let core = self.0.blocking_read();
        let policy = if accept_all {
            hb_net::AdmissionPolicy::All
        } else {
            hb_net::AdmissionPolicy::Selected(names.into_iter().collect())
        };
        core.set_admission(policy);
        // 邀请目标 = 被勾选设备的播报源地址；不是 46002，而是它自己的端口。
        let wanted: std::collections::HashSet<String> = invite.into_iter().collect();
        let targets: Vec<std::net::SocketAddr> = core
            .senders(SENDER_TTL)
            .into_iter()
            .filter(|s| wanted.contains(&s.name))
            .map(|s| s.from)
            .collect();
        core.set_invite_targets(targets);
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
                            .map(|s| {
                                let mut snap = SourceSnapshot::from(s);
                                // 回环判定需要源 IP：从桥层记录里补上。
                                if let Some(ip) =
                                    shared.source_peers.lock().unwrap().get(&s.stream_id)
                                {
                                    snap.host = ip.to_string();
                                }
                                snap
                            })
                            .collect(),
                        max_arrival_gap_ms: shared.max_arrival_gap_us.load(Ordering::Relaxed)
                            as f32
                            / 1000.0,
                        avg_arrival_gap_ms: shared.avg_arrival_gap_us.load(Ordering::Relaxed)
                            as f32
                            / 1000.0,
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    // The override is process-wide; serialize the test that mutates it.
    static JITTER_TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn jitter_override_clamps_and_is_cleared_after_start() {
        let _guard = JITTER_TEST_LOCK.lock().unwrap();
        set_jitter_target_now(500.0).unwrap();
        assert_eq!(jitter_override(15.0), 250.0);
        // Not consumed by a mere peek: a failed start can retry with it.
        assert_eq!(jitter_override(15.0), 250.0);
        clear_jitter_override();
        assert_eq!(jitter_override(15.0), 15.0);

        set_jitter_target_now(0.0).unwrap();
        assert_eq!(jitter_override(40.0), 2.0);
        clear_jitter_override();

        assert!(set_jitter_target_now(f32::NAN).is_err());
        assert_eq!(jitter_override(40.0), 40.0);
    }
}
