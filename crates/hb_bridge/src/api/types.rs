//! Dart-facing snapshot DTOs (mirrors of `hb_core::types` stats structs —
//! explicit mapping keeps foreign crate types out of the codegen surface).

use hb_core::types::SourceStats;

/// One mixed source's live statistics (1 Hz refresh).
#[derive(Debug, Clone, PartialEq)]
pub struct SourceSnapshot {
    pub stream_id: u32,
    pub name: String,
    pub gain_db: f32,
    pub muted: bool,
    pub level_dbfs: f32,
    pub buffered_ms: f32,
    pub jitter_ms: f32,
    /// 当前生效的目标水位（ms）。自适应时它会变，界面直接显示。
    pub target_ms: f32,
    pub rtt_ms: f32,
    pub loss_pct: f32,
    pub underruns: u64,
    pub overruns: u64,
    pub drift_ppm: f32,
    /// 该源的 TCP 对端 IP（空串 = 未知）。回环判定用：如果本机正准备向这个
    /// IP 推流，就是 A↔B 互推，必须拒绝（会啸叫）。
    pub host: String,
}

impl From<&SourceStats> for SourceSnapshot {
    fn from(s: &SourceStats) -> Self {
        Self {
            stream_id: s.stream_id,
            name: s.name.clone(),
            gain_db: s.gain_db,
            muted: s.muted,
            level_dbfs: s.level_dbfs,
            buffered_ms: s.buffered_ms,
            jitter_ms: s.jitter_ms,
            target_ms: s.target_ms,
            rtt_ms: s.rtt_ms,
            loss_pct: s.loss_pct,
            underruns: s.underruns,
            overruns: s.overruns,
            drift_ppm: s.drift_ppm,
            // 由 receiver 会话在组装快照时按 source_peers 填入；这里给空串。
            host: String::new(),
        }
    }
}

/// 1 Hz receiver snapshot: session liveness + every live source.
/// `running == false` is the final item a stream delivers after stop.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ReceiverSnapshot {
    pub running: bool,
    /// TCP 控制面监听是否就绪；false 表示监听已失效或正在重建，UI 不得假装
    /// 绿色「运行中」。
    pub listener_ready: bool,
    /// 监听失效/重建中的原因（正常时为 None）。
    pub listener_error: Option<String>,
    pub sources: Vec<SourceSnapshot>,
    /// 会话级逐包到达间隔（AudioRelay 式“延迟”指标）：max 量化链路断档，
    /// avg 反映常态抖动；单位毫秒。0 = 尚无数据。
    pub max_arrival_gap_ms: f32,
    pub avg_arrival_gap_ms: f32,
    /// 宿主导入延迟：从 socket 收到包到被引擎取出处理的最长时间（毫秒）。
    ///
    /// 与 `max_arrival_gap_ms` 一起看才能区分「网络断档」和「我们自己的接收
    /// 线程被卡住」：ping 干净而 arrival gap 很大时，就是这个值在报警。
    /// 0 = 尚无数据。
    pub max_ingress_ms: f32,
}

/// 1 Hz sender snapshot: connection/session view + own engine stats.
/// `session_id == 0` means not in a session (connecting / reconnecting);
/// `connected` drops to false on a lost TCP session while the id is kept
/// for the grace-window resume (docs/protocol.md §1).
#[derive(Debug, Clone, PartialEq)]
pub struct SenderSnapshot {
    pub running: bool,
    pub session_id: u32,
    pub connected: bool,
    pub rtt_ms: f32,
    pub sent_packets: u64,
    pub level_dbfs: f32,
    /// Last connection problem (user-facing), cleared on a successful
    /// connect. `None` while healthy / idle.
    pub last_error: Option<String>,
}

impl Default for SenderSnapshot {
    fn default() -> Self {
        Self {
            running: false,
            session_id: 0,
            connected: false,
            rtt_ms: 0.0,
            sent_packets: 0,
            level_dbfs: crate::session::snapshot::SILENCE_DBFS,
            last_error: None,
        }
    }
}
