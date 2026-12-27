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
///
/// 负数是 auto 档哨兵（`JitterTier.auto.targetMs = -1`）：语义为"清除固定
/// 目标覆盖、回到档位/自适应解析"。曾被 clamp 成 2ms 存进 override，把下一次
/// auto 会话的起步水位毒化成 2ms——override 的 0 bits 即"未设置"。
#[flutter_rust_bridge::frb(sync)]
pub fn set_jitter_target_now(jitter_ms: f32) -> Result<()> {
    if !jitter_ms.is_finite() {
        return Err(anyhow!("jitter target must be finite"));
    }
    if jitter_ms < 0.0 {
        clear_jitter_override();
        return Ok(());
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
        // 0 = Wi-Fi 40ms 档（与 C ABI / HarmonyOS 契约一致），不是 2ms。
        // 语义统一在 `session::resolve_jitter_request`，别再各写一套。
        let (auto, requested) = session::resolve_jitter_request(jitter_ms);
        let jitter_ms = jitter_override(requested).clamp(JITTER_MIN_MS, JITTER_MAX_MS);
        let output_device = output_device.filter(|d| !d.trim().is_empty());
        let opts =
            session::ReceiverOptions::production(name, jitter_ms, group, password, output_device)
                .with_auto_target(auto);
        let core = Arc::new(session::ReceiverCore::start(opts)?);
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
    /// 当前正在向本机推流的源 IP（去重）。
    ///
    /// 回环守卫用：本机正在收某 IP 的音频时，向该 IP 推流会形成
    /// 正反馈哮叫。这里直接向 Rust 要当前值，而不靠 UI 订阅缓存 ——
    /// 页面是懒构建的，采集端页未打开时守卫也必须准确。
    pub fn source_hosts(&self) -> Result<Vec<String>> {
        Ok(self.0.blocking_read().source_hosts())
    }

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
                    // 回环判定需要源 IP：把桥层记录的对端地址取一次快照。
                    let peers = shared.source_peers.lock().unwrap().clone();
                    let listener_error = shared.listener_error.lock().unwrap().clone();
                    let snap = ReceiverSnapshot {
                        running: shared.running.load(Ordering::SeqCst),
                        listener_ready: shared.listener_ready.load(Ordering::SeqCst),
                        listener_error,
                        sources: shared
                            .sources
                            .lock()
                            .unwrap()
                            .iter()
                            .map(|s| source_snapshot_with_host(s, &peers))
                            .collect(),
                        max_arrival_gap_ms: shared.max_arrival_gap_us.load(Ordering::Relaxed)
                            as f32
                            / 1000.0,
                        avg_arrival_gap_ms: shared.avg_arrival_gap_us.load(Ordering::Relaxed)
                            as f32
                            / 1000.0,
                        max_ingress_ms: shared.ingress_max_us.load(Ordering::Relaxed) as f32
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

/// 把桥层记录的对端 IP 填进快照（回环守卫的唯一数据来源）。
///
/// 抽成纯函数是为了能单测：这一段一旦断掉，就会静默失效
/// （host 恒为空 → 永远不会被拦截）。
fn source_snapshot_with_host(
    s: &hb_core::types::SourceStats,
    peers: &std::collections::HashMap<hb_core::types::SourceId, std::net::IpAddr>,
) -> SourceSnapshot {
    let mut snap = SourceSnapshot::from(s);
    if let Some(ip) = peers.get(&s.stream_id) {
        snap.host = ip.to_string();
    }
    snap
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 有对端地址时必须填进快照 —— 回环守卫靠它判断。
    #[test]
    fn peer_ip_is_carried_into_the_snapshot() {
        let peers =
            std::collections::HashMap::from([(3u32, std::net::IpAddr::from([192, 168, 5, 16]))]);
        let snap = source_snapshot_with_host(&stats(3), &peers);
        assert_eq!(snap.host, "192.168.5.16");
    }

    /// 没有记录时保持空串：守卫对空 host 不拦截，不会误伤。
    #[test]
    fn unknown_peer_yields_empty_host() {
        let peers =
            std::collections::HashMap::from([(9u32, std::net::IpAddr::from([10, 0, 0, 1]))]);
        let snap = source_snapshot_with_host(&stats(3), &peers);
        assert_eq!(snap.host, "");
    }

    /// 负数 = auto 哨兵：清除 override 而不是被 clamp 成 2ms。
    /// 曾把 -1 钳成 2.0 存进 override，下一次 auto 会话起步水位被毒化成 2ms。
    /// override 是进程级全局量，测试共用一个函数串行覆盖两个场景（并行测试
    /// 会互相踩）。
    #[test]
    fn jitter_override_negative_clears_positive_clamps() {
        set_jitter_target_now(45.0).unwrap();
        assert_ne!(JITTER_TARGET_OVERRIDE.load(Ordering::SeqCst), 0);
        set_jitter_target_now(-1.0).unwrap();
        assert_eq!(
            JITTER_TARGET_OVERRIDE.load(Ordering::SeqCst),
            0,
            "负数必须清除 override（0 bits = 未设置），不得留下钳位值"
        );
        // 清除后 jitter_override 回退到调用方数值：resolve_jitter_request(-1)
        // 给 auto=true, requested=AUTO_START_MS_HINT，不再被 2.0 覆盖。
        assert_eq!(jitter_override(20.0), 20.0);
        // 正常区间仍照旧 clamp 存储。
        set_jitter_target_now(1_000.0).unwrap();
        assert_eq!(jitter_override(20.0), 250.0);
        set_jitter_target_now(15.0).unwrap();
        assert_eq!(jitter_override(20.0), 15.0);
        // 测试隔离：清掉本用例留下的 override。
        clear_jitter_override();
    }

    fn stats(id: u32) -> hb_core::types::SourceStats {
        hb_core::types::SourceStats {
            stream_id: id,
            name: format!("设备{id}"),
            gain_db: 0.0,
            muted: false,
            level_dbfs: -20.0,
            buffered_ms: 40.0,
            jitter_ms: 2.0,
            target_ms: 0.0,
            rtt_ms: 5.0,
            loss_pct: 0.0,
            underruns: 0,
            overruns: 0,
            drift_ppm: 0.0,
            ctrl_err_ms: 0.0,
            ctrl_integ: 0.0,
            cb_count: 0,
            cb_frames: 0,
            res_err: 0,
            fill_iters: 0,
        }
    }
}
