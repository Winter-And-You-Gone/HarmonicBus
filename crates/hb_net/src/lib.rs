//! 网络 I/O 层：TCP 控制 / UDP 音频 / mDNS / 重连。
//! 契约：docs/protocol.md；实质实现由第 1 期 Agent B 完成（不含引擎逻辑）。

use std::io;

use hb_core::control::ControlMsg;

pub const CTRL_PORT: u16 = 46000;
pub const AUDIO_PORT: u16 = 46001;
pub const MDNS_SERVICE: &str = "_harmonicbus._tcp";
pub const KEEPALIVE_SECS: u32 = 10;
pub const TIMEOUT_SECS: u32 = 30;

/// TCP 控制服务端（接收端角色）。TODO(phase1-B)
pub struct ControlServer {
    _private: (),
}

impl ControlServer {
    pub fn bind(_addr: (std::net::IpAddr, u16)) -> io::Result<Self> {
        Err(not_impl("ControlServer::bind"))
    }
}

/// TCP 控制客户端（采集端角色），含指数退避重连。TODO(phase1-B)
pub struct ControlClient {
    _private: (),
}

impl ControlClient {
    pub fn connect(_peer: (std::net::IpAddr, u16)) -> io::Result<Self> {
        Err(not_impl("ControlClient::connect"))
    }
}

/// UDP 音频 socket。TODO(phase1-B)
pub struct AudioSocket {
    _private: (),
}

impl AudioSocket {
    pub fn open(_port: u16) -> io::Result<Self> {
        Err(not_impl("AudioSocket::open"))
    }
}

fn not_impl(what: &str) -> io::Error {
    io::Error::new(
        io::ErrorKind::Unsupported,
        format!("{what}: phase1-B 未实现"),
    )
}

/// 控制帧编码：`u32 LE 长度 + JSON`（契约已定稿，可直接使用）。
pub fn frame_control_msg(msg: &ControlMsg) -> Result<Vec<u8>, serde_json::Error> {
    let json = serde_json::to_vec(msg)?;
    let mut out = Vec::with_capacity(4 + json.len());
    out.extend_from_slice(&(json.len() as u32).to_le_bytes());
    out.extend_from_slice(&json);
    Ok(out)
}

/// 从缓冲区解析一条控制帧。返回消息与剩余字节；数据不足返回 None。
pub fn parse_control_frame(buf: &[u8]) -> Option<Result<(ControlMsg, &[u8]), FrameError>> {
    if buf.len() < 4 {
        return None;
    }
    let len = u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
    if buf.len() < 4 + len {
        return None;
    }
    let (json, rest) = buf[4..].split_at(len);
    Some(match serde_json::from_slice(json) {
        Ok(msg) => Ok((msg, rest)),
        Err(e) => Err(FrameError::BadJson(e.to_string())),
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameError {
    BadJson(String),
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_roundtrip_and_partial() {
        let msg = ControlMsg::Hello {
            name: "desk-a".into(),
            proto: 1,
        };
        let framed = frame_control_msg(&msg).unwrap();
        let json_len = serde_json::to_vec(&msg).unwrap().len();
        assert_eq!(framed[..4], (json_len as u32).to_le_bytes());
        let parsed = parse_control_frame(&framed).unwrap().unwrap();
        assert_eq!(parsed.0, msg);
        assert!(parsed.1.is_empty());
        // 半包不解析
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
}
