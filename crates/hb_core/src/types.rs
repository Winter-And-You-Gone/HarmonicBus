//! 全局类型。契约：docs/ffi.md。

/// 流标识，即 welcome.session_id。
pub type SourceId = u32;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AudioFormat {
    pub sample_rate: u32,
    pub channels: u16,
}

impl AudioFormat {
    /// 每帧字节数（f32le interleaved）。
    pub fn frame_bytes(&self) -> usize {
        self.channels as usize * 4
    }
}

/// v1 固定格式：48kHz / 立体声 / f32le。
pub const HB_FORMAT: AudioFormat = AudioFormat {
    sample_rate: 48_000,
    channels: 2,
};

/// 抖动缓冲目标水位（毫秒），档位见 docs/latency-budget.md。
pub const WIRED_TARGET_MS: f32 = 15.0;
pub const WIFI_TARGET_MS: f32 = 40.0;
pub const MAX_SOURCES: usize = 8;
pub const DEFAULT_NAME: &str = "HarmonicBus";

#[derive(Debug, Clone, PartialEq)]
pub struct SourceStats {
    pub stream_id: SourceId,
    pub name: String,
    pub gain_db: f32,
    pub muted: bool,
    pub level_dbfs: f32,
    pub buffered_ms: f32,
    /// 抖动（ms）。现在是网络侧到达间抖动（RFC 3550 式）。
    pub jitter_ms: f32,
    /// 当前生效的目标水位（ms）。自适应时它会变。
    pub target_ms: f32,
    pub rtt_ms: f32,
    pub loss_pct: f32,
    pub underruns: u64,
    pub overruns: u64,
    pub drift_ppm: f32,
    /// 诊断：PI 当前水位误差（ms，目标−实测）。
    pub ctrl_err_ms: f32,
    /// 诊断：PI 积分器值（KI×它 = 对比率的积分贡献）。
    pub ctrl_integ: f32,
    /// 诊断：播放回调次数。
    pub cb_count: u64,
    /// 诊断：最近一次回调要求的帧数。
    pub cb_frames: u32,
    /// 诊断：重采样器报错次数。
    pub res_err: u64,
    /// 诊断：`fill_ready` 迭代次数。
    pub fill_iters: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SenderStats {
    pub stream_id: SourceId,
    pub rtt_ms: f32,
    pub sent_packets: u64,
    pub level_dbfs: f32,
}

#[derive(Debug, Clone)]
pub struct EngineConfig {
    pub device_name: String,
    /// 抖动缓冲目标水位 ms（WIRED_TARGET_MS / WIFI_TARGET_MS）。
    ///
    /// `auto_target` 为真时这个值只是起点，会话中由控制器自适应调整。
    pub jitter_target_ms: f32,
    /// 是否启用连续自适应目标水位。
    ///
    /// 停用时行为与从前完全一致（固定档位），方便对比与回退。
    pub auto_target: bool,
    /// advisory only：引擎固定 `MAX_SOURCES` 个槽位，本字段不改变引擎行为；
    /// 源数准入由 TCP 层（hb_net ControlServer 的同名配置）把守。
    pub max_sources: usize,
}

impl Default for EngineConfig {
    fn default() -> Self {
        Self {
            device_name: DEFAULT_NAME.to_owned(),
            jitter_target_ms: WIFI_TARGET_MS,
            auto_target: false,
            max_sources: MAX_SOURCES,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum EngineEvent {
    SourceJoined { stream_id: SourceId, name: String },
    SourceLeft { stream_id: SourceId },
    UnderrunBurst { stream_id: SourceId, count: u32 },
}
