//! 会话引擎骨架。行为契约：docs/ffi.md——签名改动需总指挥批准。
//! 实质逻辑由第 1 期 Agent C 实现；骨架保证装配层可编译，且默认行为安全（静音、无发包）。

use crate::types::{EngineConfig, SenderStats, SourceStats};

pub struct ReceiverEngine {
    cfg: EngineConfig,
}

impl ReceiverEngine {
    pub fn new(cfg: EngineConfig) -> Self {
        Self { cfg }
    }

    pub fn cfg(&self) -> &EngineConfig {
        &self.cfg
    }

    /// 网络线程喂入收到的 UDP 包。TODO(phase1-C)
    pub fn on_udp_packet(&mut self, _buf: &[u8]) {}

    /// 播放回调拉取混音输出（RT 线程）。TODO(phase1-C)
    /// 骨架行为：不写入（调用方预清零 out 即得静音）。
    pub fn mix_into(&mut self, _out: &mut [f32]) {}

    pub fn set_source_gain(&mut self, _id: u32, _db: f32) {}

    pub fn set_source_mute(&mut self, _id: u32, _muted: bool) {}

    pub fn stats(&self) -> Vec<SourceStats> {
        Vec::new()
    }
}

pub struct SenderEngine {
    cfg: EngineConfig,
    stream_id: u32,
}

impl SenderEngine {
    pub fn new(cfg: EngineConfig, stream_id: u32) -> Self {
        Self { cfg, stream_id }
    }

    pub fn cfg(&self) -> &EngineConfig {
        &self.cfg
    }

    /// 喂采集 PCM（interleaved f32），返回待发送的完整 UDP 包。TODO(phase1-C)
    /// 骨架行为：丢弃输入、返回空（不发包）。
    pub fn push_pcm(&mut self, _pcm: &[f32], _ts_ns: u64) -> Vec<Box<[u8]>> {
        Vec::new()
    }

    pub fn on_pong(&mut self, _t1_ns: u64, _t4_ns: u64) {}

    pub fn stats(&self) -> SenderStats {
        SenderStats {
            stream_id: self.stream_id,
            rtt_ms: 0.0,
            sent_packets: 0,
            level_dbfs: -120.0,
        }
    }
}
