//! UDP 音频包线格式。契约：docs/protocol.md §2，改动需总指挥批准。

use crate::types::HB_FORMAT;

pub const MAGIC: u16 = 0x4842;
pub const VERSION: u8 = 1;
pub const HEADER_LEN: usize = 24;
/// 延迟基准脉冲标记：载荷首帧全 1.0，供接收端互相关测量用。
pub const FLAG_PROBE: u8 = 0x01;
/// 静音省电保活标记（DTX）：发送端连续静音进入省电态后以低频（1Hz）发送的
/// 1 帧静音包。旧端按普通 1 帧静音包正常解码（向后兼容）；新端据此保持槽位
/// 存活且不计欠载/丢包/抖动/漂移样本。
pub const FLAG_DTX_SILENCE: u8 = 0x02;
/// 单包帧数上限（2.5ms × 48k = 120 帧 = 960B 载荷，保证 < MTU 1500，禁 IP 分片）。
pub const MAX_FRAMES_PER_PACKET: u16 = 120;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PacketHeader {
    pub flags: u8,
    pub stream_id: u32,
    pub seq: u32,
    pub capture_ts_ns: u64,
    pub frames: u16,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PacketError {
    TooShort,
    BadMagic,
    BadVersion,
    ReservedNotZero,
    BadFrameCount,
    PayloadLenMismatch,
}

impl PacketHeader {
    pub fn encode_into(&self, buf: &mut [u8; HEADER_LEN]) {
        buf[0..2].copy_from_slice(&MAGIC.to_le_bytes());
        buf[2] = VERSION;
        buf[3] = self.flags;
        buf[4..8].copy_from_slice(&self.stream_id.to_le_bytes());
        buf[8..12].copy_from_slice(&self.seq.to_le_bytes());
        buf[12..20].copy_from_slice(&self.capture_ts_ns.to_le_bytes());
        buf[20..22].copy_from_slice(&self.frames.to_le_bytes());
        buf[22..24].fill(0);
    }

    /// 校验并解出整包。返回头与载荷切片（interleaved f32le）。
    pub fn decode_packet(buf: &[u8]) -> Result<(PacketHeader, &[u8]), PacketError> {
        if buf.len() < HEADER_LEN {
            return Err(PacketError::TooShort);
        }
        if u16::from_le_bytes([buf[0], buf[1]]) != MAGIC {
            return Err(PacketError::BadMagic);
        }
        if buf[2] != VERSION {
            return Err(PacketError::BadVersion);
        }
        if buf[22] != 0 || buf[23] != 0 {
            return Err(PacketError::ReservedNotZero);
        }
        let frames = u16::from_le_bytes([buf[20], buf[21]]);
        if frames == 0 || frames > MAX_FRAMES_PER_PACKET {
            return Err(PacketError::BadFrameCount);
        }
        let payload = &buf[HEADER_LEN..];
        if payload.len() != frames as usize * HB_FORMAT.frame_bytes() {
            return Err(PacketError::PayloadLenMismatch);
        }
        Ok((
            PacketHeader {
                flags: buf[3],
                stream_id: u32::from_le_bytes([buf[4], buf[5], buf[6], buf[7]]),
                seq: u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]),
                capture_ts_ns: u64::from_le_bytes(buf[12..20].try_into().unwrap()),
                frames,
            },
            payload,
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_packet(frames: u16, payload_len: usize) -> Vec<u8> {
        let h = PacketHeader {
            flags: FLAG_PROBE,
            stream_id: 7,
            seq: 42,
            capture_ts_ns: 1_770_000_000_000_000_000,
            frames,
        };
        let mut buf = vec![0u8; HEADER_LEN + payload_len];
        h.encode_into((&mut buf[..HEADER_LEN]).try_into().unwrap());
        for v in &mut buf[HEADER_LEN..] {
            *v = 0x3f;
        }
        buf
    }

    #[test]
    fn roundtrip_max_packet() {
        let frames = MAX_FRAMES_PER_PACKET;
        let buf = sample_packet(frames, frames as usize * HB_FORMAT.frame_bytes());
        let (h, payload) = PacketHeader::decode_packet(&buf).unwrap();
        assert_eq!(h.flags, FLAG_PROBE);
        assert_eq!(h.stream_id, 7);
        assert_eq!(h.seq, 42);
        assert_eq!(h.frames, frames);
        assert_eq!(payload.len(), 960);
    }

    #[test]
    fn rejects_bad_magic_version_reserved() {
        let mut buf = sample_packet(120, 960);
        buf[0] = 0;
        assert_eq!(
            PacketHeader::decode_packet(&buf),
            Err(PacketError::BadMagic)
        );
        let mut buf = sample_packet(120, 960);
        buf[2] = 2;
        assert_eq!(
            PacketHeader::decode_packet(&buf),
            Err(PacketError::BadVersion)
        );
        let mut buf = sample_packet(120, 960);
        buf[23] = 1;
        assert_eq!(
            PacketHeader::decode_packet(&buf),
            Err(PacketError::ReservedNotZero)
        );
    }

    #[test]
    fn rejects_short_and_len_mismatch() {
        assert_eq!(
            PacketHeader::decode_packet(&[0; 8]),
            Err(PacketError::TooShort)
        );
        let bad = sample_packet(120, 4);
        assert_eq!(
            PacketHeader::decode_packet(&bad),
            Err(PacketError::PayloadLenMismatch)
        );
        let zero = sample_packet(0, 0);
        assert_eq!(
            PacketHeader::decode_packet(&zero),
            Err(PacketError::BadFrameCount)
        );
    }
}
