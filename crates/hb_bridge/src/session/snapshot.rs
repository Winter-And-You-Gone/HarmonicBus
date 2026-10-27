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
    /// Latest `ReceiverEngine::stats()` (1 Hz; empty before the first tick).
    pub sources: std::sync::Mutex<Vec<SourceStats>>,
    /// 逐包到达间隔统计（UDP 线程更新，AudioRelay 式“延迟”指标）：
    /// max 直接量化链路断档时长，avg 反映常态抖动。
    pub max_arrival_gap_us: AtomicU32,
    pub avg_arrival_gap_us: AtomicU32,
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
