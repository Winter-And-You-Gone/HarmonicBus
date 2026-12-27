//! Shared snapshot state between session worker threads and the FRB stream
//! pushers / tests. Non-RT paths only (1 Hz cadence on both sides).

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

use hb_core::types::SourceStats;

/// 静音/未初始化默认电平（dBFS）。
/// `AtomicU32::default()` 的 0 bits 对应 `0.0 dBFS`（满格），未发包前会把电平条
/// 误画成满格红黄绿；因此 `TxShared` 必须显式以此值初始化并在断连时复位。
pub(crate) const SILENCE_DBFS: f32 = -120.0;

/// Receiver-side published state: latest per-source stats + liveness.
#[derive(Default)]
pub(crate) struct RxShared {
    /// False until `start` finishes, false again after stop / owner exit.
    pub running: AtomicBool,
    /// True while TCP control listener is bound and accepting connections.
    /// Drops to false while rebuilding after a fatal accept error or on stop.
    pub listener_ready: AtomicBool,
    /// Number of times TCP control listener was rebuilt during this session.
    pub listener_rebinds: AtomicU32,
    /// Current listener failure / rebuild reason (`None` when healthy).
    pub listener_error: Mutex<Option<String>>,
    /// Bound TCP control address (for diagnostics & logs).
    pub ctrl_addr: Mutex<String>,
    /// Bound UDP audio address (for diagnostics & logs).
    pub audio_addr: Mutex<String>,
    /// 每个源的 TCP 对端 IP（2026-11-01）：用于识别 A↔B 互推的回环链路。
    /// 由 `SourceJoined` 写入，源离开后保留（grace 期间还能对上）。
    pub source_peers:
        std::sync::Mutex<std::collections::HashMap<hb_core::types::SourceId, std::net::IpAddr>>,

    /// Latest `ReceiverEngine::stats()` (1 Hz; empty before the first tick).
    pub sources: std::sync::Mutex<Vec<SourceStats>>,
    /// 逐包到达间隔统计（UDP 线程更新，AudioRelay 式“延迟”指标）：
    /// max/avg 都是 **最近 1 秒窗口** 的值（不是会话累计），这样一次停顿
    /// 过去后能回落，折线图/CSV 才看得出一段时期内的变化。
    pub max_arrival_gap_us: AtomicU32,
    pub avg_arrival_gap_us: AtomicU32,
    /// 会话累计最大间隔（用于诊断“最坏情况”，不会回落）。
    pub worst_arrival_gap_us: AtomicU32,
    /// 突发投递包数：到达间隔 < 1ms 的包（正常 400pps 节拍为 2.5ms，
    /// 因此这种包只可能来自“攒包后一次性投递”，即 AP/驱动缓冲）。
    pub burst_pkts: AtomicU64,
    /// 收包线程 → 引擎线程的**出队延迟**会话最大值（µs）。
    ///
    /// socket 侧打戳、引擎侧排空，两者之差就是纯宿主开销（mpsc + 线程唤醒 +
    /// 批量处理）。这个值若接近毫秒级，说明抖动估计里混进了调度噪声；
    /// 正常情况下应当是几十微秒。
    pub ingress_max_us: AtomicU32,
    /// UDP 收包线程因真错误（ENETDOWN 等非超时类）退出时置位：owner 退场要
    /// 据此把 TCP server 一并 shutdown——否则会话"半死"，server 还在 accept
    /// 新连接、welcome 指向已死的音频端口。
    pub udp_dead: AtomicBool,
    /// 非 DTX 活跃音频包累计计数（UDP 线程每收到一个非静音保活包递增）。
    /// Android 接收端据此判断是否有活跃音频流，决定是否保持或释放低延迟 WifiLock。
    pub audio_packets: AtomicU64,
    /// 播放流累计重建次数（含调用层 watchdog 重建与后端内部重建）。
    pub playback_restarts: AtomicU32,
    /// 播放流是否正在退避重建中（流死亡尚未恢复时为 true）。
    pub playback_rebuilding: AtomicBool,
    /// 最近一次播放流死亡或重建失败的原因（重建成功后保留，便于事后取证）。
    pub playback_last_error: Mutex<Option<String>>,
}

/// Sender-side published state. Atomic mirrors of the sender thread's 1 Hz
/// `SenderEngine::stats()` and the monitor thread's connection view.
pub(crate) struct TxShared {
    pub running: AtomicBool,
    /// welcome.session_id; 0 = not in a session (yet).
    pub session_id: AtomicU32,
    /// TCP control session is live (drops to false on disconnect; the id is
    /// kept so a grace-window resume can flip it back).
    pub connected: AtomicBool,
    /// f32 bits: RTT measured locally from pongs (1 Hz ping period).
    pub rtt_bits: AtomicU32,
    pub sent_packets: AtomicU64,
    /// PCM chunks dropped because the capture→sender ring was full.
    pub pcm_drops: AtomicU64,
    /// Frames discarded as stale backlog after a sender-thread stall (live
    /// audio must not be replayed seconds late as a burst).
    pub stale_drops: AtomicU64,
    /// f32 bits: capture level EWMA (dBFS). Initialized to [`SILENCE_DBFS`]
    /// (`-120.0`) instead of `0` (`0.0 dBFS`).
    pub level_dbfs_bits: AtomicU32,
    /// Last connection problem (user-facing): connect failure, disconnect
    /// reason or busy rejection. Cleared on a successful connect. Read by the
    /// sender-page hint and the diagnostics panel.
    pub last_error: Mutex<Option<String>>,
    /// 音频管线停顿标志：运行中连续 [`STALL_SECS`] 没有收到任何 PCM。
    ///
    /// 采集层在设备静音时会合成静音块，所以"没有 PCM"只可能是管线断了
    /// （采集线程退出、设备被拔、驱动重置、JNI 喂数据停止）。
    /// 2026-11-08 现场：采集线程静默退出，界面仍显示"已连接"、发包为 0，
    /// 用户只看到"连上了但没声音"，日志里也没有任何错误。
    pub capture_stalled: AtomicBool,
    /// 距上一块 PCM 的毫秒数（诊断用；停顿解除后归零）。
    pub pcm_idle_ms: AtomicU32,
    /// 发送端是否处于静音省电态（DTX 1Hz 保活）。
    pub dtx_silent: AtomicBool,
}

impl Default for TxShared {
    fn default() -> Self {
        Self {
            running: AtomicBool::new(false),
            session_id: AtomicU32::new(0),
            connected: AtomicBool::new(false),
            rtt_bits: AtomicU32::new(0),
            sent_packets: AtomicU64::new(0),
            pcm_drops: AtomicU64::new(0),
            stale_drops: AtomicU64::new(0),
            level_dbfs_bits: AtomicU32::new(SILENCE_DBFS.to_bits()),
            last_error: Mutex::new(None),
            capture_stalled: AtomicBool::new(false),
            pcm_idle_ms: AtomicU32::new(0),
            dtx_silent: AtomicBool::new(false),
        }
    }
}

impl TxShared {
    /// 界面上要显示的发送端错误：**采集中断优先于连接类错误**。
    ///
    /// 采集中断时控制通道仍然连着（link=connected），界面若只显示连接类
    /// 错误，用户面对的就是"已连接但没声音"且看不到任何原因
    /// （2026-11-08 现场，sent 冻结在 25560）。
    pub fn effective_error(&self) -> Option<String> {
        if self.capture_stalled.load(Ordering::Relaxed) {
            let secs = self.pcm_idle_ms.load(Ordering::Relaxed).max(1000) / 1000;
            Some(format!(
                "音频采集中断（{secs} 秒无数据）：请重新选择采集设备或重开一次发送"
            ))
        } else {
            self.last_error.lock().map(|g| g.clone()).unwrap_or(None)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tx_shared_default_level_is_silence_not_zero_dbfs() {
        let shared = TxShared::default();
        let dbfs = f32::from_bits(shared.level_dbfs_bits.load(Ordering::Relaxed));
        assert_eq!(dbfs, SILENCE_DBFS);
        assert!(dbfs <= -90.0, "default level must be silence, got {dbfs}");
    }

    #[test]
    fn effective_error_prefers_capture_stall_over_connection_state() {
        let shared = TxShared::default();
        assert_eq!(shared.effective_error(), None);

        // 连接类错误：照常显示
        *shared.last_error.lock().unwrap() = Some("连接断开：Timeout".to_owned());
        assert_eq!(
            shared.effective_error().as_deref(),
            Some("连接断开：Timeout")
        );

        // 采集中断：即使 link=connected（没有连接类错误）也要报出来
        *shared.last_error.lock().unwrap() = None;
        shared.capture_stalled.store(true, Ordering::Relaxed);
        shared.pcm_idle_ms.store(3_400, Ordering::Relaxed);
        let msg = shared.effective_error().expect("停顿必须产生错误提示");
        assert!(msg.contains("音频采集中断"), "{msg}");
        assert!(msg.contains("3 秒"), "{msg}");

        // 恢复后回到连接类错误（此处为无）
        shared.capture_stalled.store(false, Ordering::Relaxed);
        assert_eq!(shared.effective_error(), None);
    }
}
