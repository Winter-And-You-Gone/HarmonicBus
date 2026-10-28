//! TCP 控制消息模型。契约：docs/protocol.md §1，字段改动需总指挥批准。

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "t", content = "d", rename_all = "snake_case")]
pub enum ControlMsg {
    Hello {
        name: String,
        proto: u16,
        /// 要加入的群组名；`None`/缺省 = 默认群组（v1 客户端不发此字段，
        /// serde default 保证向后兼容；docs/protocol.md §1「群组」）。
        #[serde(default, skip_serializing_if = "Option::is_none")]
        group: Option<String>,
    },
    Welcome {
        session_id: u32,
        udp_port: u16,
    },
    Busy {
        reason: String,
    },
    /// S→C：接收端设了群组口令时的质询（16 字节一次性 nonce，hex）。
    /// 只在 hello 已声明同名群组后发送；v1 客户端永远收不到。
    Challenge {
        nonce: String,
    },
    /// C→S：对 Challenge 的应答（HMAC-SHA256(key, nonce) 的 hex）。
    Auth {
        proof: String,
    },
    Ping {
        t1_ns: u64,
    },
    Pong {
        t1_ns: u64,
        t4_ns: u64,
    },
    Stats {
        rtt_ms: f32,
        jitter_ms: f32,
        loss_pct: f32,
        buffered_ms: f32,
    },
    /// 接收端→采集端：该源增益/静音回推（仅展示用，不改变发送行为）。
    MetaUpd {
        gain_db: f32,
        muted: bool,
    },
    Bye {
        reason: String,
    },
}

pub const PROTO_VERSION: u16 = 1;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wire_shape_is_tag_content() {
        let json = serde_json::to_string(&ControlMsg::Welcome {
            session_id: 9,
            udp_port: 46001,
        })
        .unwrap();
        assert_eq!(
            json,
            r#"{"t":"welcome","d":{"session_id":9,"udp_port":46001}}"#
        );
    }

    #[test]
    fn roundtrip_all_variants() {
        let msgs = [
            ControlMsg::Hello {
                name: "A".into(),
                proto: PROTO_VERSION,
                group: None,
            },
            ControlMsg::Hello {
                name: "A".into(),
                proto: PROTO_VERSION,
                group: Some("客厅".into()),
            },
            ControlMsg::Welcome {
                session_id: 1,
                udp_port: 46001,
            },
            ControlMsg::Busy {
                reason: "full".into(),
            },
            ControlMsg::Challenge {
                nonce: "ab12".into(),
            },
            ControlMsg::Auth {
                proof: "cd34".into(),
            },
            ControlMsg::Ping { t1_ns: 1 },
            ControlMsg::Pong { t1_ns: 1, t4_ns: 2 },
            ControlMsg::Stats {
                rtt_ms: 1.0,
                jitter_ms: 2.0,
                loss_pct: 0.1,
                buffered_ms: 40.0,
            },
            ControlMsg::MetaUpd {
                gain_db: -3.5,
                muted: true,
            },
            ControlMsg::Bye {
                reason: "ok".into(),
            },
        ];
        for m in msgs {
            let json = serde_json::to_string(&m).unwrap();
            assert_eq!(serde_json::from_str::<ControlMsg>(&json).unwrap(), m);
        }
    }

    /// 兼容性契约：v1 客户端的 hello（无 group 字段）必须可解码为
    /// `group: None`，且 None 时序列化回原样（不出现 group 键）。
    #[test]
    fn hello_group_is_backward_compatible() {
        let v1 = r#"{"t":"hello","d":{"name":"old","proto":1}}"#;
        let msg: ControlMsg = serde_json::from_str(v1).unwrap();
        assert_eq!(
            msg,
            ControlMsg::Hello {
                name: "old".into(),
                proto: 1,
                group: None
            }
        );
        let json = serde_json::to_string(&msg).unwrap();
        assert_eq!(json, v1);
        // 带群组的 hello 序列化带 group 键。
        let json = serde_json::to_string(&ControlMsg::Hello {
            name: "new".into(),
            proto: 1,
            group: Some("G".into()),
        })
        .unwrap();
        assert_eq!(
            json,
            r#"{"t":"hello","d":{"name":"new","proto":1,"group":"G"}}"#
        );
    }
}
