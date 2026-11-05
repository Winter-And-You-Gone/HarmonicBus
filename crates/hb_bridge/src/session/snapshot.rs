//! Shared snapshot state between session worker threads and the FRB stream
//! pushers / tests. Non-RT paths only (1 Hz cadence on both sides).

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64};

use hb_core::types::SourceStats;

/// Receiver-side published state: latest per-source stats + liveness.
#[derive(Default)]
pub(crate) struct RxShared {
    /// False until `start` finishes, false again after stop / owner exit.
    pub running: AtomicBool,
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
}

/// Sender-side published state. Atomic mirrors of the sender thread's 1 Hz
/// `SenderEngine::stats()` and the monitor thread's connection view.
#[derive(Default)]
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
    /// f32 bits: capture level EWMA (dBFS).
    pub level_dbfs_bits: AtomicU32,
    /// Last connection problem (user-facing): connect failure, disconnect
    /// reason or busy rejection. Cleared on a successful connect. Read by the
    /// sender-page hint and the diagnostics panel.
    pub last_error: Mutex<Option<String>>,
}
