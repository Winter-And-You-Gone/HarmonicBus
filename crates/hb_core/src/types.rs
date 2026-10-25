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
    pub jitter_ms: f32,
    pub rtt_ms: f32,
    pub loss_pct: f32,
    pub underruns: u64,
    pub overruns: u64,
    pub drift_ppm: f32,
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
    pub jitter_target_ms: f32,
    pub max_sources: usize,
}

impl Default for EngineConfig {
    fn default() -> Self {
        Self {
            device_name: DEFAULT_NAME.to_owned(),
            jitter_target_ms: WIFI_TARGET_MS,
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
