//! TCP control framing: `u32 LE length + UTF-8 JSON` (docs/protocol.md §1),
//! plus the shared frame reader and the per-connection writer thread used by
//! both `ControlServer` and `ControlClient`.

use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpStream};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use hb_core::control::ControlMsg;

/// Upper bound for one control frame. Every legit message (hello/stats/…)
/// is far below this; a larger declared length is treated as a protocol
/// error so a hostile peer cannot grow our buffer without bound.
pub const MAX_FRAME_LEN: usize = 64 * 1024;

/// Serialize one control message into a frame.
pub fn frame_control_msg(msg: &ControlMsg) -> Result<Vec<u8>, serde_json::Error> {
    let json = serde_json::to_vec(msg)?;
    let mut out = Vec::with_capacity(4 + json.len());
    out.extend_from_slice(&(json.len() as u32).to_le_bytes());
    out.extend_from_slice(&json);
    Ok(out)
}

/// Parse one control frame from a buffer. Returns the message and the
/// remaining bytes; returns `None` while the buffer holds less than one
/// full frame — or while the declared length exceeds [`MAX_FRAME_LEN`]
/// (checked *before* the `4 + len` addition so a near-`u32::MAX` length
/// cannot wrap around on 32-bit targets and fake a complete frame).
pub fn parse_control_frame(buf: &[u8]) -> Option<Result<(ControlMsg, &[u8]), FrameError>> {
    if buf.len() < 4 {
        return None;
    }
    let len = u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
    if len > MAX_FRAME_LEN || buf.len() < 4 + len {
        return None;
    }
    let (json, rest) = buf[4..].split_at(len);
    Some(match serde_json::from_slice(json) {
        Ok(msg) => Ok((msg, rest)),
        Err(e) => Err(FrameError::BadJson(e.to_string())),
    })
}

/// Control-frame parse failure (the connection is treated as broken).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameError {
    /// The JSON payload did not deserialize into a `ControlMsg`.
    BadJson(String),
}

/// Buffered frame reader over a `TcpStream`.
///
/// The stream must have a read timeout configured by the caller; this type
/// re-applies it before every read. `Ok(None)` means "no full frame within
/// the timeout, connection still alive". Any error (including clean EOF)
/// means the connection is broken and the caller must stop using it.
pub struct FrameReader {
    buf: Vec<u8>,
}

impl Default for FrameReader {
    fn default() -> Self {
        Self::new()
    }
}

impl FrameReader {
    /// Empty reader buffer.
    pub fn new() -> Self {
        Self {
            buf: Vec::with_capacity(4096),
        }
    }

    /// Try to read one full frame within `timeout`.
    ///
    /// Errors: clean EOF maps to `UnexpectedEof`; a declared frame length
    /// over [`MAX_FRAME_LEN`] or undecodable JSON maps to `InvalidData`;
    /// anything else propagates from the socket.
    pub fn read_frame(
        &mut self,
        mut stream: &TcpStream,
        timeout: Duration,
    ) -> io::Result<Option<ControlMsg>> {
        stream.set_read_timeout(Some(timeout))?;
        let mut chunk = [0u8; 4096];
        loop {
            if let Some(res) = parse_control_frame(&self.buf) {
                match res {
                    Ok((msg, rest)) => {
                        let consumed = self.buf.len() - rest.len();
                        self.buf.drain(..consumed);
                        return Ok(Some(msg));
                    }
                    Err(FrameError::BadJson(s)) => {
                        return Err(io::Error::new(io::ErrorKind::InvalidData, s));
                    }
                }
            }
            if self.buf.len() >= 4 {
                let len = u32::from_le_bytes([self.buf[0], self.buf[1], self.buf[2], self.buf[3]])
                    as usize;
                if len > MAX_FRAME_LEN {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("control frame declares {len} bytes, cap is {MAX_FRAME_LEN}"),
                    ));
                }
            }
            match stream.read(&mut chunk) {
                Ok(0) => {
                    return Err(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "peer closed control connection",
                    ));
                }
                Ok(n) => self.buf.extend_from_slice(&chunk[..n]),
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                    ) =>
                {
                    return Ok(None);
                }
                Err(e) => return Err(e),
            }
        }
    }
}

/// Message for the writer thread. `CloseAfterFlush` performs a full-duplex
/// shutdown *after* every frame queued before it has been handed to the OS,
/// so a "send bye then close" sequence cannot drop the bye.
#[derive(Debug)]
pub enum OutMsg {
    /// One serialized control frame to write.
    Frame(Vec<u8>),
    /// Write everything queued before this, then shut the connection down.
    CloseAfterFlush,
}

/// Run the writer loop on the **calling** thread: drain `rx`, write each
/// frame, and after `CloseAfterFlush` shut the connection down. Returns when
/// every `Sender` is dropped, on a write error, or after `CloseAfterFlush`.
/// Exposed so embedders can wrap the loop with their own bookkeeping (the
/// server tracks writer liveness for its bounded shutdown flush); all
/// outbound frames of a connection must still go through one single thread.
pub fn run_writer(stream: Arc<TcpStream>, rx: std::sync::mpsc::Receiver<OutMsg>) {
    while let Ok(msg) = rx.recv() {
        match msg {
            OutMsg::Frame(bytes) => {
                // Write 对 &TcpStream 也有实现；Arc 内层只需共享引用即可写。
                if stream.as_ref().write_all(&bytes).is_err() {
                    break;
                }
            }
            OutMsg::CloseAfterFlush => {
                let _ = stream.shutdown(Shutdown::Both);
                break;
            }
        }
    }
}

/// Spawn the dedicated writer thread for one connection. It exits when every
/// `Sender` is dropped, on a write error, or after `CloseAfterFlush`. All
/// outbound frames of a connection must go through this single thread to
/// keep the byte stream interleaving-free.
pub fn spawn_writer(stream: Arc<TcpStream>, rx: std::sync::mpsc::Receiver<OutMsg>) {
    thread::spawn(move || run_writer(stream, rx));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn frame_roundtrip_and_partial() {
        let msg = ControlMsg::Hello {
            name: "desk-a".into(),
            proto: 1,
            group: None,
        };
        let framed = frame_control_msg(&msg).unwrap();
        let json_len = serde_json::to_vec(&msg).unwrap().len();
        assert_eq!(framed[..4], (json_len as u32).to_le_bytes());
        let parsed = parse_control_frame(&framed).unwrap().unwrap();
        assert_eq!(parsed.0, msg);
        assert!(parsed.1.is_empty());
        // 半包不解析。
        assert!(parse_control_frame(&framed[..framed.len() - 1]).is_none());
        assert!(parse_control_frame(&framed[..3]).is_none());
    }

    #[test]
    fn extra_bytes_are_returned() {
        let framed = frame_control_msg(&ControlMsg::Ping { t1_ns: 5 }).unwrap();
        let mut with_extra = framed.clone();
        with_extra.extend_from_slice(&framed); // 两帧粘包
        let (_, rest) = parse_control_frame(&with_extra).unwrap().unwrap();
        assert_eq!(rest, framed.as_slice());
    }

    /// 回归（2026-11-08 审查）：声明的长度接近 u32::MAX 时 `4 + len` 在 32 位
    /// 目标上会回绕成一个小数，让残缺包被当成完整帧解析。长度上限必须先于
    /// 加法判定。
    #[test]
    fn near_u32_max_declared_length_is_not_parsed_as_a_frame() {
        // 4 + (u32::MAX - 3) 在 32 位 usize 上回绕为 0。
        let mut buf = Vec::from((u32::MAX - 3).to_le_bytes());
        buf.extend_from_slice(&[0u8; 16]);
        assert_eq!(parse_control_frame(&buf), None);
        // 刚好超过上限一个字节：同样不算帧。
        let mut cap = Vec::from((MAX_FRAME_LEN as u32 + 1).to_le_bytes());
        cap.extend_from_slice(&[0u8; 16]);
        assert_eq!(parse_control_frame(&cap), None);
    }

    #[test]
    fn oversize_length_is_rejected_before_buffering() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            // 服务端什么都不发，客户端应靠长度判定立即失败。
            std::thread::sleep(Duration::from_millis(200));
            drop(s);
        });
        let stream = TcpStream::connect(addr).unwrap();
        let mut fr = FrameReader::new();
        // 一条声明 100MB 的帧头：必须立刻报协议错误，而不是等数据。
        fr.buf
            .extend_from_slice(&(100u32 * 1024 * 1024).to_le_bytes());
        let err = fr
            .read_frame(&stream, Duration::from_millis(50))
            .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
        server.join().unwrap();
    }

    #[test]
    fn eof_maps_to_unexpected_eof() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            drop(s); // 立刻关连接
        });
        let stream = TcpStream::connect(addr).unwrap();
        let mut fr = FrameReader::new();
        let err = fr
            .read_frame(&stream, Duration::from_millis(500))
            .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::UnexpectedEof);
        server.join().unwrap();
    }
}
