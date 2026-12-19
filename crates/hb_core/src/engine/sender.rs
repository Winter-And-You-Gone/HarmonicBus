//! Sender engine: packetizes interleaved f32 frames with optional PROBE pulses.

use super::{CHUNK_FRAMES, LEVEL_FLOOR_POWER};
use crate::packet::{FLAG_PROBE, HEADER_LEN, MAX_FRAMES_PER_PACKET, PacketHeader};
use crate::types::{EngineConfig, HB_FORMAT, SenderStats, SourceId};

/// 发送端引擎（采集回调后的发送线程调用；非 RT，允许分配）。
pub struct SenderEngine {
    cfg: EngineConfig,
    stream_id: SourceId,
    seq: u32,
    probe_every: u32,
    pkts_since_probe: u32,
    /// 上一轮 push 的落单半帧（奇数样本数时暂存，凑下一帧）。
    carry: Option<f32>,
    sent_packets: u64,
    rtt_ms: f32,
    rtt_seen: bool,
    sq_ewma: f64,
    sq_seen: bool,
}

impl SenderEngine {
    pub fn new(cfg: EngineConfig, stream_id: SourceId) -> Self {
        Self {
            cfg,
            stream_id,
            seq: 0,
            probe_every: 0,
            pkts_since_probe: 0,
            carry: None,
            sent_packets: 0,
            rtt_ms: 0.0,
            rtt_seen: false,
            sq_ewma: 0.0,
            sq_seen: false,
        }
    }

    pub fn cfg(&self) -> &EngineConfig {
        &self.cfg
    }

    /// PROBE 注入：每 `every_packets` 个音频包后插入一个探测包；0=关闭。
    pub fn set_probe_interval(&mut self, every_packets: u32) {
        self.probe_every = every_packets;
        self.pkts_since_probe = 0;
    }

    /// 喂 PCM（f32 交错）+ 本块起始单调钟时间戳；返回切好的完整 UDP 包（含头）。
    /// 按 120 帧切块（协议 §2 默认分包）；奇数落单样本暂存到下次凑帧。
    pub fn push_pcm(&mut self, pcm: &[f32], ts_ns: u64) -> Vec<Box<[u8]>> {
        let mut packets = Vec::new();
        let mut payload: Vec<u8> = Vec::with_capacity(CHUNK_FRAMES * HB_FORMAT.frame_bytes());
        let mut chunk_frames: u16 = 0;
        let mut offset_frames: u64 = 0;
        let mut samples = self.carry.take().into_iter().chain(pcm.iter().copied());
        while let Some(l) = samples.next() {
            let Some(r) = samples.next() else {
                self.carry = Some(l);
                break;
            };
            payload.extend_from_slice(&l.to_le_bytes());
            payload.extend_from_slice(&r.to_le_bytes());
            chunk_frames += 1;
            if chunk_frames == MAX_FRAMES_PER_PACKET {
                let ts = ts_ns + offset_frames * 1_000_000_000 / 48_000;
                packets.push(self.build_packet(0, chunk_frames, ts, &payload));
                payload.clear();
                offset_frames += CHUNK_FRAMES as u64;
                chunk_frames = 0;
                self.pkts_since_probe += 1;
                self.maybe_emit_probe(&mut packets, ts_ns, offset_frames);
            }
        }
        if chunk_frames > 0 {
            let ts = ts_ns + offset_frames * 1_000_000_000 / 48_000;
            packets.push(self.build_packet(0, chunk_frames, ts, &payload));
            offset_frames += chunk_frames as u64;
            self.pkts_since_probe += 1;
            self.maybe_emit_probe(&mut packets, ts_ns, offset_frames);
        }
        if !pcm.is_empty() {
            let sumsq: f64 = pcm
                .iter()
                .map(|&x| {
                    let v = x as f64;
                    v * v
                })
                .sum();
            let mean_sq = sumsq / pcm.len() as f64;
            self.sq_ewma = if self.sq_seen {
                self.sq_ewma + 0.2 * (mean_sq - self.sq_ewma)
            } else {
                self.sq_seen = true;
                mean_sq
            };
            // 同接收端：静音期不让 EWMA 滑进次正规数（dBFS 会变成 -3000）。
            if self.sq_ewma < LEVEL_FLOOR_POWER {
                self.sq_ewma = 0.0;
            }
        }
        packets
    }

    /// pong：RTT=(t4−t1)（协议 §1）。调用方须保证 t4 与 t1 同钟域且 ≥ t1；
    /// 非法样本（倒退）忽略。
    pub fn on_pong(&mut self, t1_ns: u64, t4_ns: u64) {
        if t4_ns < t1_ns {
            return;
        }
        let rtt_ms = (t4_ns - t1_ns) as f32 / 1e6;
        self.rtt_ms = if self.rtt_seen {
            self.rtt_ms + 0.25 * (rtt_ms - self.rtt_ms)
        } else {
            self.rtt_seen = true;
            rtt_ms
        };
    }

    pub fn stats(&self) -> SenderStats {
        let level_dbfs = if self.sq_seen && self.sq_ewma > 0.0 {
            (10.0 * self.sq_ewma.log10()) as f32
        } else {
            -120.0
        };
        SenderStats {
            stream_id: self.stream_id,
            rtt_ms: self.rtt_ms,
            sent_packets: self.sent_packets,
            level_dbfs,
        }
    }

    fn build_packet(&mut self, flags: u8, frames: u16, ts_ns: u64, payload: &[u8]) -> Box<[u8]> {
        let mut hdr = [0u8; HEADER_LEN];
        PacketHeader {
            flags,
            stream_id: self.stream_id,
            seq: self.seq,
            capture_ts_ns: ts_ns,
            frames,
        }
        .encode_into(&mut hdr);
        let mut buf = Vec::with_capacity(HEADER_LEN + payload.len());
        buf.extend_from_slice(&hdr);
        buf.extend_from_slice(payload);
        self.seq = self.seq.wrapping_add(1);
        self.sent_packets += 1;
        buf.into_boxed_slice()
    }

    fn maybe_emit_probe(&mut self, packets: &mut Vec<Box<[u8]>>, ts_ns: u64, offset_frames: u64) {
        if self.probe_every == 0 || self.pkts_since_probe < self.probe_every {
            return;
        }
        let ts = ts_ns + offset_frames * 1_000_000_000 / 48_000;
        let pulse: [f32; 2] = [1.0, 1.0];
        let mut payload = [0u8; 8];
        payload[0..4].copy_from_slice(&pulse[0].to_le_bytes());
        payload[4..8].copy_from_slice(&pulse[1].to_le_bytes());
        packets.push(self.build_packet(FLAG_PROBE, 1, ts, &payload));
        self.pkts_since_probe = 0;
    }
}
