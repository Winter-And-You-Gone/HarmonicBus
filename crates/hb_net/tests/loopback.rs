//! 127.0.0.1 回环集成测试（契约：docs/protocol.md §1 + 任务要求的四类覆盖：
//! 握手 / 保活踢除 / 重连 / UDP 收发）。
//!
//! 时间语义全部来自注入的配置（FakeClock 或缩小的真实时长）；轮询辅助函数
//! 里的真实 sleep 只用于线程间同步，正确性不依赖其时长。

use std::io::{self, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use hb_core::control::ControlMsg;
use hb_core::packet::{HEADER_LEN, PacketHeader};
use hb_net::{
    AudioSocket, ClientConfig, ClientEvent, ClientLossReason, Clock, ControlClient, ControlServer,
    FakeClock, LeaveReason, ServerConfig, ServerEvent, StreamFilter,
};

const TICK: Duration = Duration::from_millis(10);
/// 回环测试统一的有界轮询上限（真实墙钟，仅同步用）。
const SYNC_BUDGET_MS: u64 = 5000;

fn loopback() -> SocketAddr {
    SocketAddr::from(([127, 0, 0, 1], 0))
}

fn fake_server_cfg(clock: Arc<dyn Clock>) -> ServerConfig {
    ServerConfig {
        tick: TICK,
        handshake_timeout: Duration::from_secs(2),
        clock,
        ..ServerConfig::default()
    }
}

fn tiny_client_cfg(name: &str) -> ClientConfig {
    ClientConfig {
        name: name.to_owned(),
        ping_period: Duration::from_millis(50),
        idle_timeout: Duration::from_secs(10),
        backoff_initial: Duration::from_millis(20),
        backoff_max: Duration::from_millis(80),
        connect_timeout: Duration::from_millis(500),
        tick: TICK,
        ..ClientConfig::default()
    }
}

fn send_frame(stream: &TcpStream, msg: &ControlMsg) {
    let bytes = hb_net::frame_control_msg(msg).unwrap();
    stream
        .set_write_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    (&*stream).write_all(&bytes).unwrap();
}

/// 读一帧；Ok(None) = 超时但连接仍存活。
fn recv_frame(stream: &TcpStream, timeout: Duration) -> io::Result<Option<ControlMsg>> {
    let mut fr = hb_net::FrameReader::new();
    fr.read_frame(stream, timeout)
}

/// 有界轮询直到谓词为真（10ms 一查，超时 panic）。
fn wait_until(deadline_ms: u64, what: &str, mut f: impl FnMut() -> bool) {
    let start = Instant::now();
    loop {
        if f() {
            return;
        }
        if start.elapsed() > Duration::from_millis(deadline_ms) {
            panic!("wait_until timed out: {what}");
        }
        std::thread::sleep(TICK);
    }
}

/// 有界轮询直到产出值。
fn wait_for<T>(deadline_ms: u64, what: &str, mut f: impl FnMut() -> Option<T>) -> T {
    let start = Instant::now();
    loop {
        if let Some(v) = f() {
            return v;
        }
        if start.elapsed() > Duration::from_millis(deadline_ms) {
            panic!("wait_for timed out: {what}");
        }
        std::thread::sleep(TICK);
    }
}

// ---------------------------------------------------------------------------
// 握手 + busy + 协议版本
// ---------------------------------------------------------------------------

#[test]
fn handshake_hello_welcome_and_events() {
    let clock = Arc::new(FakeClock::new());
    let server = ControlServer::bind(loopback(), 46001, fake_server_cfg(clock)).unwrap();
    let addr = server.local_addr();

    let c = TcpStream::connect(addr).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "desk-a".into(),
            proto: 1,
            group: None,
        },
    );
    let welcome = wait_for(2000, "welcome", || recv_frame(&c, TICK).unwrap());
    let ControlMsg::Welcome {
        session_id,
        udp_port,
    } = welcome
    else {
        panic!("expected welcome, got {welcome:?}");
    };
    assert_eq!(session_id, 1, "首个 session_id 从 1 起");
    assert_eq!(udp_port, 46001, "welcome 回带 audio_port");

    let ev = wait_for(2000, "SourceJoined", || {
        server
            .poll_events()
            .into_iter()
            .find(|e| matches!(e, ServerEvent::SourceJoined { .. }))
    });
    match ev {
        ServerEvent::SourceJoined {
            session_id,
            name,
            resumed,
            peer,
        } => {
            // 回环判定依赖这个地址：必须是对端的真实来源端口。
            assert_eq!(peer.ip().to_string(), "127.0.0.1");
            assert_eq!(session_id, 1);
            assert_eq!(name, "desk-a");
            assert!(!resumed);
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn busy_when_sources_full() {
    let clock = Arc::new(FakeClock::new());
    let cfg = ServerConfig {
        max_sources: 1,
        ..fake_server_cfg(clock)
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    let a = TcpStream::connect(addr).unwrap();
    send_frame(
        &a,
        &ControlMsg::Hello {
            name: "A".into(),
            proto: 1,
            group: None,
        },
    );
    wait_until(2000, "A welcome", || {
        matches!(
            recv_frame(&a, TICK).unwrap(),
            Some(ControlMsg::Welcome { .. })
        )
    });

    let b = TcpStream::connect(addr).unwrap();
    send_frame(
        &b,
        &ControlMsg::Hello {
            name: "B".into(),
            proto: 1,
            group: None,
        },
    );
    let busy = wait_for(2000, "B busy", || match recv_frame(&b, TICK).unwrap() {
        Some(m @ ControlMsg::Busy { .. }) => Some(m),
        _ => None,
    });
    let ControlMsg::Busy { reason } = busy else {
        unreachable!()
    };
    assert_eq!(reason, "sources full");

    wait_until(2000, "Rejected event", || {
        server
            .poll_events()
            .into_iter()
            .any(|e| matches!(e, ServerEvent::Rejected { ref name, .. } if name == "B"))
    });
}

#[test]
fn proto_mismatch_is_refused() {
    let clock = Arc::new(FakeClock::new());
    let server = ControlServer::bind(loopback(), 46001, fake_server_cfg(clock)).unwrap();
    let c = TcpStream::connect(server.local_addr()).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "v2-client".into(),
            proto: 2,
            group: None,
        },
    );
    wait_until(2000, "busy frame", || {
        matches!(recv_frame(&c, TICK).unwrap(), Some(ControlMsg::Busy { .. }))
    });
    wait_until(2000, "Rejected event", || {
        server
            .poll_events()
            .into_iter()
            .any(|e| matches!(e, ServerEvent::Rejected { ref name, .. } if name == "v2-client"))
    });
}

// ---------------------------------------------------------------------------
// 保活：10s 空闲发 ping、15s 无响应断开（FakeClock，不靠真实睡眠计时）
// ---------------------------------------------------------------------------

#[test]
fn keepalive_idle_ping_then_timeout_kick() {
    let clock = Arc::new(FakeClock::new());
    let server = ControlServer::bind(loopback(), 46001, fake_server_cfg(clock.clone())).unwrap();
    let c = TcpStream::connect(server.local_addr()).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "silent".into(),
            proto: 1,
            group: None,
        },
    );
    wait_until(2000, "welcome", || {
        matches!(
            recv_frame(&c, TICK).unwrap(),
            Some(ControlMsg::Welcome { .. })
        )
    });

    // 推进到 10s：服务端应发保活 ping。
    clock.advance_ns(10_000_000_000);
    let ping = wait_for(2000, "server ping", || {
        match recv_frame(&c, TICK).unwrap() {
            Some(m @ ControlMsg::Ping { .. }) => Some(m),
            _ => None,
        }
    });
    let ControlMsg::Ping { t1_ns } = ping else {
        unreachable!()
    };
    assert_eq!(t1_ns, 10_000_000_000, "服务端 ping 带其假时钟时刻");

    // 不回应，推进到 15s（TIMEOUT_SECS）：连接应被踢除。
    clock.advance_ns(5_000_000_000);
    wait_until(2000, "connection closed", || match recv_frame(&c, TICK) {
        Err(_) => true, // shutdown(Both) 后读到 EOF/错误都算关闭
        Ok(None) => false,
        Ok(Some(_)) => false,
    });
    let left = wait_for(2000, "SourceLeft Timeout", || {
        server.poll_events().into_iter().find_map(|e| match e {
            ServerEvent::SourceLeft {
                session_id, reason, ..
            } => Some((session_id, reason)),
            _ => None,
        })
    });
    assert_eq!(left.0, 1);
    assert_eq!(left.1, LeaveReason::Timeout);
}

#[test]
fn responding_to_server_ping_prevents_kick() {
    let clock = Arc::new(FakeClock::new());
    let server = ControlServer::bind(loopback(), 46001, fake_server_cfg(clock.clone())).unwrap();
    let c = TcpStream::connect(server.local_addr()).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "polite".into(),
            proto: 1,
            group: None,
        },
    );
    wait_until(2000, "welcome", || {
        matches!(
            recv_frame(&c, TICK).unwrap(),
            Some(ControlMsg::Welcome { .. })
        )
    });

    // 三轮“10s 空闲 → 服务端 ping → 回 pong”；pong 让 last_recv 续命到当前假时钟。
    for round in 1..=3u64 {
        clock.advance_ns(10_000_000_000);
        let ping = wait_for(2000, "ping", || match recv_frame(&c, TICK).unwrap() {
            Some(m @ ControlMsg::Ping { .. }) => Some(m),
            _ => None,
        });
        let ControlMsg::Ping { t1_ns } = ping else {
            unreachable!()
        };
        assert_eq!(t1_ns, round * 10_000_000_000);
        send_frame(
            &c,
            &ControlMsg::Pong {
                t1_ns,
                t4_ns: t1_ns + 5,
            },
        );
        // 等服务端把 pong 处理掉（reader tick 10ms；100ms 是同步余量，不承担计时）。
        std::thread::sleep(Duration::from_millis(100));
    }
    // 累计 30s 全程有来有往：连接仍活着（最近一次 pong 在 30s，距 45s 超时尚早）。
    clock.advance_ns(10_000_000_000);
    std::thread::sleep(Duration::from_millis(100));
    assert!(recv_frame(&c, TICK).is_ok(), "回应过 pong 的连接不应被踢");
    let _ = server; // keep server alive till end
}

// ---------------------------------------------------------------------------
// bye / 宽限期复用 / 宽限期届满
// ---------------------------------------------------------------------------

#[test]
fn bye_closes_and_grace_resumes_same_session() {
    let clock = Arc::new(FakeClock::new());
    let cfg = ServerConfig {
        max_sources: 1,
        ..fake_server_cfg(clock.clone())
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    let a = TcpStream::connect(addr).unwrap();
    send_frame(
        &a,
        &ControlMsg::Hello {
            name: "solo".into(),
            proto: 1,
            group: None,
        },
    );
    wait_until(2000, "welcome", || {
        matches!(
            recv_frame(&a, TICK).unwrap(),
            Some(ControlMsg::Welcome { .. })
        )
    });

    // 客户端主动 bye。
    send_frame(
        &a,
        &ControlMsg::Bye {
            reason: "quit".into(),
        },
    );
    wait_until(2000, "SourceLeft Bye", || {
        server.poll_events().into_iter().any(|e| {
            matches!(
                e,
                ServerEvent::SourceLeft {
                    reason: LeaveReason::Bye,
                    ..
                }
            )
        })
    });
    // bye 后服务端关闭连接。
    wait_until(2000, "conn closed after bye", || {
        recv_frame(&a, TICK).is_err()
    });

    // 宽限期内同名重连：复用 session_id=1。
    let b = TcpStream::connect(addr).unwrap();
    send_frame(
        &b,
        &ControlMsg::Hello {
            name: "solo".into(),
            proto: 1,
            group: None,
        },
    );
    let w = wait_for(2000, "resumed welcome", || {
        match recv_frame(&b, TICK).unwrap() {
            Some(m @ ControlMsg::Welcome { .. }) => Some(m),
            _ => None,
        }
    });
    let ControlMsg::Welcome { session_id, .. } = w else {
        unreachable!()
    };
    assert_eq!(session_id, 1, "宽限期内同名重连复用 session_id");
    wait_until(2000, "resumed event", || {
        server.poll_events().into_iter().any(|e| {
            matches!(
                e,
                ServerEvent::SourceJoined {
                    session_id: 1,
                    resumed: true,
                    ..
                }
            )
        })
    });

    // 断开 + 宽限期届满 → SourceExpired，槽位真正释放。
    drop(b);
    wait_until(2000, "SourceLeft Closed", || {
        server.poll_events().into_iter().any(|e| {
            matches!(
                e,
                ServerEvent::SourceLeft {
                    reason: LeaveReason::Closed,
                    ..
                }
            )
        })
    });
    clock.advance_ns(5_000_000_000); // 恰好契约宽限 5s
    wait_until(2000, "SourceExpired", || {
        server
            .poll_events()
            .into_iter()
            .any(|e| matches!(e, ServerEvent::SourceExpired { session_id: 1, .. }))
    });

    // 过期后新名字进来：拿到新 id（=2），不会复用 1。
    let d = TcpStream::connect(addr).unwrap();
    send_frame(
        &d,
        &ControlMsg::Hello {
            name: "newcomer".into(),
            proto: 1,
            group: None,
        },
    );
    let w = wait_for(2000, "newcomer welcome", || {
        match recv_frame(&d, TICK).unwrap() {
            Some(m @ ControlMsg::Welcome { .. }) => Some(m),
            _ => None,
        }
    });
    let ControlMsg::Welcome { session_id, .. } = w else {
        unreachable!()
    };
    assert_eq!(session_id, 2);
}

#[test]
fn different_name_during_grace_is_refused_when_full() {
    let clock = Arc::new(FakeClock::new());
    let cfg = ServerConfig {
        max_sources: 1,
        ..fake_server_cfg(clock)
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    let a = TcpStream::connect(addr).unwrap();
    send_frame(
        &a,
        &ControlMsg::Hello {
            name: "first".into(),
            proto: 1,
            group: None,
        },
    );
    wait_until(2000, "welcome", || {
        matches!(
            recv_frame(&a, TICK).unwrap(),
            Some(ControlMsg::Welcome { .. })
        )
    });
    drop(a);
    wait_until(2000, "SourceLeft", || {
        server
            .poll_events()
            .into_iter()
            .any(|e| matches!(e, ServerEvent::SourceLeft { .. }))
    });

    // 槽位在宽限期内被 first 占着：其他名字只能 busy。
    let b = TcpStream::connect(addr).unwrap();
    send_frame(
        &b,
        &ControlMsg::Hello {
            name: "second".into(),
            proto: 1,
            group: None,
        },
    );
    wait_until(2000, "busy", || {
        matches!(recv_frame(&b, TICK).unwrap(), Some(ControlMsg::Busy { .. }))
    });
}

// ---------------------------------------------------------------------------
// meta_upd 推送
// ---------------------------------------------------------------------------

#[test]
fn meta_push_reaches_client() {
    let clock = Arc::new(FakeClock::new());
    let server = ControlServer::bind(loopback(), 46001, fake_server_cfg(clock)).unwrap();
    let c = TcpStream::connect(server.local_addr()).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "m".into(),
            proto: 1,
            group: None,
        },
    );
    wait_until(2000, "welcome", || {
        matches!(
            recv_frame(&c, TICK).unwrap(),
            Some(ControlMsg::Welcome { .. })
        )
    });

    // 未知 id → NoSession。
    assert_eq!(
        server.push_meta(999, -3.0, true).unwrap_err(),
        hb_net::ServerSendError::NoSession
    );

    server.push_meta(1, -3.5, true).unwrap();
    let meta = wait_for(2000, "MetaUpd frame", || {
        match recv_frame(&c, TICK).unwrap() {
            Some(m @ ControlMsg::MetaUpd { .. }) => Some(m),
            _ => None,
        }
    });
    let ControlMsg::MetaUpd { gain_db, muted } = meta else {
        unreachable!()
    };
    assert_eq!(gain_db, -3.5);
    assert!(muted);
}

// ---------------------------------------------------------------------------
// ControlClient 全链路：握手 / 1Hz ping / 踢除后退避重连
// ---------------------------------------------------------------------------

#[test]
fn client_reconnects_after_server_kick() {
    let clock = Arc::new(FakeClock::new());
    let server = ControlServer::bind(loopback(), 46001, fake_server_cfg(clock)).unwrap();
    let addr = server.local_addr();

    let client = ControlClient::start(addr, tiny_client_cfg("desk-a"));
    let first = wait_for(3000, "first Connected", || {
        client.poll_events().into_iter().find_map(|e| match e {
            ClientEvent::Connected { session_id, .. } => Some(session_id),
            _ => None,
        })
    });
    assert_eq!(client.session_id(), Some(first));

    // 服务端踢人（发 bye + 断开，槽位进宽限）。
    server.drop_session(first, "kick-test").unwrap();

    // 事件可能落在不同轮询批次：跨批次累计标志。
    let mut saw_bye = false;
    let mut saw_same_id = false;
    wait_until(5000, "Disconnected Bye + reconnected same id", || {
        for e in client.poll_events() {
            match e {
                ClientEvent::Disconnected {
                    reason: ClientLossReason::Bye,
                } => saw_bye = true,
                ClientEvent::Connected { session_id, .. } if session_id == first => {
                    saw_same_id = true
                }
                _ => {}
            }
        }
        saw_bye && saw_same_id
    });
    assert_eq!(client.session_id(), Some(first));

    // 服务端视角：Kicked → resumed SourceJoined（同样跨批次累计）。
    let mut saw_kicked = false;
    let mut saw_resumed = false;
    wait_until(3000, "server saw kick+resume", || {
        for e in server.poll_events() {
            match e {
                ServerEvent::SourceLeft {
                    reason: LeaveReason::Kicked,
                    ..
                } => saw_kicked = true,
                ServerEvent::SourceJoined { resumed: true, .. } => saw_resumed = true,
                _ => {}
            }
        }
        saw_kicked && saw_resumed
    });

    // RTT 样本：客户端 50ms ping，服务端回 pong。
    wait_until(3000, "RttSample", || {
        client
            .poll_events()
            .into_iter()
            .any(|e| matches!(e, ClientEvent::RttSample { .. }))
    });

    client.disconnect("test-done");
    wait_until(3000, "SourceLeft Bye on server", || {
        server.poll_events().into_iter().any(|e| {
            matches!(
                e,
                ServerEvent::SourceLeft {
                    reason: LeaveReason::Bye,
                    ..
                }
            )
        })
    });
    assert_eq!(client.session_id(), None);
}

#[test]
fn client_handshake_stats_and_bye_against_fake_server() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let fake = std::thread::spawn(move || {
        // 连接 1：welcome 42/1234，随后收 stats，再被服务端关闭。
        let (c1, _) = listener.accept().unwrap();
        expect_hello(&c1);
        write_frame(
            &c1,
            &ControlMsg::Welcome {
                session_id: 42,
                udp_port: 1234,
            },
        );
        let stats = wait_for(2000, "client stats frame", || {
            match recv_frame(&c1, TICK).unwrap() {
                Some(m @ ControlMsg::Stats { .. }) => Some(m),
                _ => None,
            }
        });
        let ControlMsg::Stats { rtt_ms, .. } = stats else {
            unreachable!()
        };
        assert_eq!(rtt_ms, 1.5);
        drop(c1);

        // 连接 2：welcome 43，最后收到客户端的 bye。
        let (c2, _) = listener.accept().unwrap();
        expect_hello(&c2);
        write_frame(
            &c2,
            &ControlMsg::Welcome {
                session_id: 43,
                udp_port: 1234,
            },
        );
        let bye = wait_for(2000, "client bye frame", || {
            match recv_frame(&c2, TICK).unwrap() {
                Some(m @ ControlMsg::Bye { .. }) => Some(m),
                _ => None,
            }
        });
        let ControlMsg::Bye { reason } = bye else {
            unreachable!()
        };
        assert_eq!(reason, "goodbye");
    });

    let client = ControlClient::start(addr, tiny_client_cfg("desk-b"));
    wait_until(3000, "Connected 42", || {
        client.poll_events().into_iter().any(|e| {
            matches!(
                e,
                ClientEvent::Connected {
                    session_id: 42,
                    udp_port: 1234
                }
            )
        })
    });
    assert_eq!(client.session_id(), Some(42));
    assert_eq!(client.server_udp_port(), Some(1234));
    client.send_stats(1.5, 2.0, 0.0, 40.0).unwrap();

    wait_until(3000, "Disconnected Closed", || {
        client.poll_events().into_iter().any(|e| {
            matches!(
                e,
                ClientEvent::Disconnected {
                    reason: ClientLossReason::Closed
                }
            )
        })
    });
    // 断线期间 send_stats 失败。
    assert_eq!(
        client.send_stats(0.0, 0.0, 0.0, 0.0).unwrap_err(),
        hb_net::ClientSendError::NotConnected
    );

    wait_until(5000, "reconnected 43", || {
        client
            .poll_events()
            .into_iter()
            .any(|e| matches!(e, ClientEvent::Connected { session_id: 43, .. }))
    });

    client.disconnect("goodbye");
    fake.join().unwrap();
}

#[test]
fn client_times_out_silent_server_and_reports_connect_failures() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let stop_flag = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let fake = {
        let stop = Arc::clone(&stop_flag);
        std::thread::spawn(move || {
            // 只欢迎第一次连接，之后握住不放（模拟“活着但彻底沉默”的服务端）。
            let (c1, _) = listener.accept().unwrap();
            expect_hello(&c1);
            write_frame(
                &c1,
                &ControlMsg::Welcome {
                    session_id: 7,
                    udp_port: 46001,
                },
            );
            while !stop.load(std::sync::atomic::Ordering::SeqCst) {
                std::thread::sleep(TICK);
            }
            drop(c1);
            // 吸收后续重连尝试后退出；非阻塞模式避免 accept 永久挂起。
            listener.set_nonblocking(true).unwrap();
            while let Ok((s, _)) = listener.accept() {
                drop(s);
            }
        })
    };

    let cfg = ClientConfig {
        idle_timeout: Duration::from_millis(200),
        ping_period: Duration::from_secs(3600), // 不发 ping，纯看静默超时
        backoff_initial: Duration::from_millis(30),
        backoff_max: Duration::from_millis(60),
        connect_timeout: Duration::from_millis(400),
        tick: TICK,
        ..tiny_client_cfg("desk-c")
    };
    let client = ControlClient::start(addr, cfg);
    wait_until(3000, "Connected 7", || {
        client
            .poll_events()
            .into_iter()
            .any(|e| matches!(e, ClientEvent::Connected { session_id: 7, .. }))
    });
    // 服务端完全沉默 200ms → Timeout，且之后继续重试（ConnectFailed）。
    // 事件可能落在不同轮询批次：跨批次累计标志。
    let mut saw_timeout = false;
    let mut saw_failed = false;
    wait_until(
        SYNC_BUDGET_MS,
        "Disconnected Timeout + ConnectFailed",
        || {
            for e in client.poll_events() {
                match e {
                    ClientEvent::Disconnected {
                        reason: ClientLossReason::Timeout,
                    } => saw_timeout = true,
                    ClientEvent::ConnectFailed { .. } => saw_failed = true,
                    _ => {}
                }
            }
            saw_timeout && saw_failed
        },
    );
    client.shutdown();
    stop_flag.store(true, std::sync::atomic::Ordering::SeqCst);
    fake.join().unwrap();
}

// ---------------------------------------------------------------------------
// UDP 收发 + stream_id 过滤（含控制面联动端到端）
// ---------------------------------------------------------------------------

#[test]
fn udp_end_to_end_with_session_filter() {
    let clock = Arc::new(FakeClock::new());
    let audio = Arc::new(AudioSocket::bind_addr("127.0.0.1:0").unwrap());
    let audio_port = audio.local_addr().unwrap().port();
    let server = ControlServer::bind(loopback(), audio_port, fake_server_cfg(clock)).unwrap();

    let client = ControlClient::start(server.local_addr(), tiny_client_cfg("streamer"));
    let session = wait_for(3000, "Connected", || {
        client.poll_events().into_iter().find_map(|e| match e {
            ClientEvent::Connected {
                session_id,
                udp_port,
            } => {
                assert_eq!(udp_port, audio_port);
                Some(session_id)
            }
            _ => None,
        })
    });

    // 接收端把控制面事件映射进过滤表。
    let filter = Arc::new(StreamFilter::new());
    filter.insert(session);

    // 采集发送线程发 4 个连续 seq 的 120 帧包。
    let sender = {
        let audio = Arc::clone(&audio);
        let target = SocketAddr::from(([127, 0, 0, 1], audio_port));
        std::thread::spawn(move || {
            for seq in 0..4u32 {
                let h = PacketHeader {
                    flags: 0,
                    stream_id: session,
                    seq,
                    capture_ts_ns: 1_000 * u64::from(seq),
                    frames: 120,
                };
                let mut pkt = vec![0u8; HEADER_LEN + 120 * 8];
                h.encode_into((&mut pkt[..HEADER_LEN]).try_into().unwrap());
                audio.send_to(target, &pkt).unwrap();
            }
        })
    };

    // 服务端逐包收（recv 阻塞语义，无需 sleep）。
    let mut buf = vec![0u8; 984];
    for seq in 0..4u32 {
        let got = audio.recv_filtered(&mut buf, &filter).unwrap().unwrap();
        assert_eq!(got.header.stream_id, session);
        assert_eq!(got.header.seq, seq);
        assert_eq!(got.packet_bytes, 984);
        assert!(got.addr.port() > 0);
    }
    sender.join().unwrap();

    // 控制面断开后：bye → SourceLeft；宿主把 id 移出过滤表后同流再发包 → 只计丢弃。
    // 丢弃计数只在实际 recv 循环处理时增加：先起一个收包线程再发包，最后 stop 收尾。
    client.disconnect("done");
    wait_until(3000, "SourceLeft Bye", || {
        server.poll_events().into_iter().any(|e| {
            matches!(
                e,
                ServerEvent::SourceLeft {
                    reason: LeaveReason::Bye,
                    ..
                }
            )
        })
    });
    filter.remove(session);

    let drop_watcher = {
        let audio = Arc::clone(&audio);
        let filter = Arc::clone(&filter);
        std::thread::spawn(move || {
            let mut buf = [0u8; 984];
            // 阻塞直到主线程 stop()；期间到达的包若 stream_id 不在表内则只计丢弃。
            let _ = audio.recv_filtered(&mut buf, &filter);
        })
    };
    // 给收包线程一点时间进入 recv（同步余量，不承担计时语义）。
    std::thread::sleep(Duration::from_millis(100));
    let h = PacketHeader {
        flags: 0,
        stream_id: session,
        seq: 9,
        capture_ts_ns: 0,
        frames: 1,
    };
    let mut pkt = vec![0u8; HEADER_LEN + 8];
    h.encode_into((&mut pkt[..HEADER_LEN]).try_into().unwrap());
    audio
        .send_to(SocketAddr::from(([127, 0, 0, 1], audio_port)), &pkt)
        .unwrap();
    wait_until(2000, "dropped counter increments", || {
        audio.dropped_packets() == 1
    });
    audio.stop(); // 让 watcher 的 recv 循环返回 Ok(None)
    drop_watcher.join().unwrap();
    assert_eq!(audio.dropped_packets(), 1);
}

// ---------------------------------------------------------------------------
// 群组隔离与口令质询（docs/protocol.md §1「群组」）
// ---------------------------------------------------------------------------

#[test]
fn group_mismatch_is_refused_with_busy() {
    let clock = Arc::new(FakeClock::new());
    let cfg = ServerConfig {
        group: hb_net::GroupConfig {
            name: Some("客厅".into()),
            password: None,
        },
        ..fake_server_cfg(clock)
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    // 默认群组客户端尝试加入「客厅」组：busy 说明原因，且不发 welcome。
    let c = TcpStream::connect(addr).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "outsider".into(),
            proto: 1,
            group: None,
        },
    );
    let reply = wait_for(2000, "busy", || recv_frame(&c, TICK).unwrap());
    match reply {
        ControlMsg::Busy { reason } => assert_eq!(
            reason, "group mismatch",
            "线上文案统一为 group mismatch，不回显确切群组名: {reason}"
        ),
        other => panic!("expected busy, got {other:?}"),
    }
    let rejected = wait_for(2000, "Rejected event", || {
        server
            .poll_events()
            .into_iter()
            .find(|e| matches!(e, ServerEvent::Rejected { .. }))
    });
    // 细节（本端服务的确切群组名）只进宿主事件，不上面。
    let ServerEvent::Rejected { name, reason } = rejected else {
        unreachable!()
    };
    assert_eq!(name, "outsider");
    assert!(reason.contains("客厅"), "事件应带确切群组名: {reason}");
    drop(c);

    // 同组客户端正常入会。
    let c2 = TcpStream::connect(addr).unwrap();
    send_frame(
        &c2,
        &ControlMsg::Hello {
            name: "insider".into(),
            proto: 1,
            group: Some("客厅".into()),
        },
    );
    let reply = wait_for(2000, "welcome", || recv_frame(&c2, TICK).unwrap());
    assert!(matches!(reply, ControlMsg::Welcome { .. }), "got {reply:?}");
    server.shutdown();
}

#[test]
fn group_password_challenge_response_admits_the_right_password() {
    let clock = Arc::new(FakeClock::new());
    let cfg = ServerConfig {
        group: hb_net::GroupConfig {
            name: Some("客厅".into()),
            password: Some("hunter2".into()),
        },
        ..fake_server_cfg(clock)
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    let c = TcpStream::connect(addr).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "desk".into(),
            proto: 1,
            group: Some("客厅".into()),
        },
    );
    let nonce_hex = match wait_for(2000, "challenge", || recv_frame(&c, TICK).unwrap()) {
        ControlMsg::Challenge { nonce } => nonce,
        other => panic!("expected challenge, got {other:?}"),
    };
    let nonce = hb_net::auth::hex_decode(&nonce_hex).unwrap();
    let key = hb_net::group_key("客厅", "hunter2");
    send_frame(
        &c,
        &ControlMsg::Auth {
            proof: hb_net::auth::hex_encode(&hb_net::proof(&key, &nonce)),
        },
    );
    let reply = wait_for(2000, "welcome after auth", || recv_frame(&c, TICK).unwrap());
    assert!(matches!(reply, ControlMsg::Welcome { .. }), "got {reply:?}");
    server.shutdown();
}

#[test]
fn group_password_wrong_password_is_refused() {
    let clock = Arc::new(FakeClock::new());
    let cfg = ServerConfig {
        group: hb_net::GroupConfig {
            name: None,
            password: Some("hunter2".into()),
        },
        ..fake_server_cfg(clock)
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    let c = TcpStream::connect(addr).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "desk".into(),
            proto: 1,
            group: None,
        },
    );
    let nonce_hex = match wait_for(2000, "challenge", || recv_frame(&c, TICK).unwrap()) {
        ControlMsg::Challenge { nonce } => nonce,
        other => panic!("expected challenge, got {other:?}"),
    };
    let nonce = hb_net::auth::hex_decode(&nonce_hex).unwrap();
    let wrong_key = hb_net::group_key("", "not-the-password");
    send_frame(
        &c,
        &ControlMsg::Auth {
            proof: hb_net::auth::hex_encode(&hb_net::proof(&wrong_key, &nonce)),
        },
    );
    let reply = wait_for(2000, "busy", || recv_frame(&c, TICK).unwrap());
    match reply {
        ControlMsg::Busy { reason } => assert!(
            reason.contains("password"),
            "unexpected busy reason: {reason}"
        ),
        other => panic!("expected busy, got {other:?}"),
    }
    server.shutdown();
}

/// 口令群组下，ControlClient 端到端：正确密码入会，错误密码收到 Rejected。
#[test]
fn control_client_joins_password_group_end_to_end() {
    let clock = Arc::new(FakeClock::new());
    let cfg = ServerConfig {
        group: hb_net::GroupConfig {
            name: Some("书房".into()),
            password: Some("s3cret".into()),
        },
        ..fake_server_cfg(clock)
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    let ok = ControlClient::start(
        addr,
        ClientConfig {
            group: Some("书房".into()),
            password: Some("s3cret".into()),
            ..tiny_client_cfg("ok-client")
        },
    );
    let joined = wait_for(3000, "Connected", || {
        ok.poll_events().into_iter().find_map(|e| match e {
            ClientEvent::Connected { session_id, .. } => Some(session_id),
            _ => None,
        })
    });
    assert!(joined > 0);
    ok.disconnect("test done");

    let bad = ControlClient::start(
        addr,
        ClientConfig {
            group: Some("书房".into()),
            password: Some("wrong".into()),
            ..tiny_client_cfg("bad-client")
        },
    );
    let reason = wait_for(3000, "Rejected", || {
        bad.poll_events().into_iter().find_map(|e| match e {
            ClientEvent::Rejected { reason } => Some(reason),
            _ => None,
        })
    });
    assert!(reason.contains("password"), "unexpected reason: {reason}");
    bad.shutdown();
    server.shutdown();
}

// ---------------------------------------------------------------------------
// 握手 deadline 不可被「合法非 hello 消息洪泛」绕过（2026-11-08 审查）
// ---------------------------------------------------------------------------

/// 对端持续发合法非 hello 消息时，服务端握手超时仍必须断开：`Ok(Some(_))`
/// 分支同样检查 deadline，否则一条永不 hello 的连接可以无限拖住资源。
#[test]
fn server_handshake_deadline_survives_a_flood_of_other_messages() {
    let clock = Arc::new(FakeClock::new());
    let cfg = ServerConfig {
        tick: TICK,
        handshake_timeout: Duration::from_millis(200),
        clock: clock.clone(),
        ..ServerConfig::default()
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    let c = TcpStream::connect(addr).unwrap();
    let flood = c.try_clone().expect("clone stream for flood writer");
    let stop = Arc::new(AtomicBool::new(false));
    let flooder = {
        let stop = Arc::clone(&stop);
        std::thread::spawn(move || {
            while !stop.load(Ordering::SeqCst) {
                let ping = hb_net::frame_control_msg(&ControlMsg::Ping { t1_ns: 1 }).unwrap();
                if (&flood).write_all(&ping).is_err() {
                    break; // 服务端已断开
                }
                std::thread::sleep(Duration::from_millis(5));
            }
        })
    };

    // 推进假时钟越过握手 deadline。deadline 在 accept 线程**处理连接那一刻**
    // 才取 now+timeout，而 accept 线程最多一个 tick 后才轮到：一次性拨钟会
    // 输给竞态（deadline 反而被抬高）。分步推进 + 每步让出线程，无论 accept
    // 落在哪一步，时钟都会越过 deadline。
    wait_until(3000, "flooded handshake closed", || {
        clock.advance_ns(100_000_000);
        recv_frame(&c, TICK).is_err()
    });
    stop.store(true, Ordering::SeqCst);
    flooder.join().unwrap();

    // 未入会的静默断开不产生任何事件。
    assert!(server.poll_events().is_empty(), "握手超时断开不应产生事件");
    server.shutdown();
}

/// 同型修复的客户端侧：假服务端只回合法非 welcome 消息，握手必须在
/// connect_timeout 后放弃（ConnectFailed），而不是被无限拖住。
#[test]
fn client_handshake_deadline_survives_a_flood_of_other_messages() {
    let clock = Arc::new(FakeClock::new());
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let fake = {
        let stop = Arc::clone(&stop);
        std::thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            // 永不给 welcome，只发合法的 Ping。客户端握手超时断连是本测试的
            // 预期结果：写失败即退出，不能 unwrap（对端关闭不是错误路径）。
            let ping = hb_net::frame_control_msg(&ControlMsg::Ping { t1_ns: 1 }).unwrap();
            while !stop.load(Ordering::SeqCst) {
                if (&s).write_all(&ping).is_err() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(5));
            }
        })
    };

    let cfg = ClientConfig {
        connect_timeout: Duration::from_millis(200),
        tick: TICK,
        backoff_initial: Duration::from_millis(10),
        backoff_max: Duration::from_millis(20),
        clock: clock.clone(),
        ..tiny_client_cfg("flooded-client")
    };
    let client = ControlClient::start(addr, cfg);
    // 每次轮询推进假时钟 100ms：连接建立后的 deadline（fake now + 200ms）
    // 必然被越过，客户端应报 ConnectFailed。
    wait_until(3000, "ConnectFailed on flooded handshake", || {
        clock.advance_ns(100_000_000);
        client.poll_events().into_iter().any(|e| {
            matches!(
                e,
                ClientEvent::ConnectFailed {
                    reason: hb_net::ConnectFailReason::Unreachable
                }
            )
        })
    });
    client.shutdown();
    stop.store(true, Ordering::SeqCst);
    fake.join().unwrap();
}

// ---------------------------------------------------------------------------
// 口令质询限速：同 IP 60s 窗口内失败 ≥5 次后直接 busy("too many attempts")
// ---------------------------------------------------------------------------

/// 确定性限速（FakeClock，不 sleep）：第 6 次尝试拿不到质询；窗口过期后重置。
#[test]
fn auth_failures_are_rate_limited_per_peer_ip() {
    let clock = Arc::new(FakeClock::new());
    let cfg = ServerConfig {
        group: hb_net::GroupConfig {
            name: None,
            password: Some("hunter2".into()),
        },
        tick: TICK,
        clock: clock.clone(),
        ..ServerConfig::default()
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    // 5 次错误口令：每次都正常拿到 challenge、答错、收到 busy(wrong ...)。
    for round in 0..5u32 {
        let c = TcpStream::connect(addr).unwrap();
        send_frame(
            &c,
            &ControlMsg::Hello {
                name: "attacker".into(),
                proto: 1,
                group: None,
            },
        );
        let ControlMsg::Challenge { nonce } =
            wait_for(2000, "challenge", || recv_frame(&c, TICK).unwrap())
        else {
            panic!("round {round}: 前五次必须正常发质询");
        };
        let nonce = hb_net::auth::hex_decode(&nonce).unwrap();
        let wrong = hb_net::group_key("", "not-the-password");
        send_frame(
            &c,
            &ControlMsg::Auth {
                proof: hb_net::auth::hex_encode(&hb_net::proof(&wrong, &nonce)),
            },
        );
        match wait_for(2000, "busy wrong password", || {
            recv_frame(&c, TICK).unwrap()
        }) {
            ControlMsg::Busy { reason } => {
                assert!(reason.contains("password"), "round {round}: {reason}")
            }
            other => panic!("round {round}: expected busy, got {other:?}"),
        }
    }

    // 第 6 次：不再发质询，直接 busy("too many attempts") 并断开。
    let c = TcpStream::connect(addr).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "attacker".into(),
            proto: 1,
            group: None,
        },
    );
    match wait_for(2000, "rate-limited busy", || recv_frame(&c, TICK).unwrap()) {
        ControlMsg::Busy { reason } => assert_eq!(reason, "too many attempts"),
        other => panic!("expected too-many-attempts busy, got {other:?}"),
    }
    wait_until(2000, "rate-limited conn closed", || {
        recv_frame(&c, TICK).is_err()
    });

    // 窗口（60s）过期后重置：又能拿到质询。
    clock.advance_ns(60_000_000_000);
    let c = TcpStream::connect(addr).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "attacker".into(),
            proto: 1,
            group: None,
        },
    );
    wait_until(2000, "challenge after window expiry", || {
        matches!(
            recv_frame(&c, TICK).unwrap(),
            Some(ControlMsg::Challenge { .. })
        )
    });
    server.shutdown();
}

// ---------------------------------------------------------------------------
// shutdown 不得截断已排队的 bye（protocol.md §1「v2 库内处理」裁定兑现）
// ---------------------------------------------------------------------------

/// drop_session 刚把 bye 排进写线程队列，宿主立刻 shutdown()：bye 帧必须
/// 完整送达客户端，然后连接才关闭。
#[test]
fn shutdown_after_drop_session_still_delivers_the_bye_frame() {
    let cfg = ServerConfig {
        tick: TICK,
        ..ServerConfig::default()
    };
    let server = ControlServer::bind(loopback(), 46001, cfg).unwrap();
    let addr = server.local_addr();

    let c = TcpStream::connect(addr).unwrap();
    send_frame(
        &c,
        &ControlMsg::Hello {
            name: "kick-me".into(),
            proto: 1,
            group: None,
        },
    );
    let sid = wait_for(2000, "welcome", || match recv_frame(&c, TICK).unwrap() {
        Some(ControlMsg::Welcome { session_id, .. }) => Some(session_id),
        _ => None,
    });

    // 踢人 + 立即关停：中间不留任何 flush 余量。
    server.drop_session(sid, "kick-test").unwrap();
    server.shutdown();

    // 客户端必须先读到完整的 bye 帧，随后才是连接关闭。
    let mut fr = hb_net::FrameReader::new();
    let bye = wait_for(2000, "bye frame after immediate shutdown", || {
        match fr.read_frame(&c, TICK) {
            Ok(Some(m @ ControlMsg::Bye { .. })) => Some(m),
            Ok(_) => None,
            Err(e) => panic!("连接在 bye 送达前就关闭了: {e}"),
        }
    });
    let ControlMsg::Bye { reason } = bye else {
        unreachable!()
    };
    assert_eq!(reason, "kick-test");
    wait_until(2000, "closed after bye", || {
        fr.read_frame(&c, TICK).is_err()
    });
}

/// 回归（2026-12-27 现场）：目标主机在线但端口未监听（Windows 10061 / Linux
/// ECONNREFUSED）必须上报 `ConnectFailReason::Refused`，与超时/不可达区分开。
#[test]
fn client_reports_refused_when_port_is_not_listening() {
    let probe = TcpListener::bind("127.0.0.1:0").unwrap();
    let closed_addr = probe.local_addr().unwrap();
    drop(probe);

    let cfg = ClientConfig {
        backoff_initial: Duration::from_millis(20),
        backoff_max: Duration::from_millis(40),
        // Windows 对关闭端口约 ~2.0s 才上报 WSAECONNREFUSED，给足 3s 避免竞态超时。
        connect_timeout: Duration::from_secs(3),
        tick: TICK,
        ..tiny_client_cfg("refused-client")
    };
    let client = ControlClient::start(closed_addr, cfg);
    wait_until(5000, "ConnectFailed(Refused)", || {
        client.poll_events().into_iter().any(|e| {
            matches!(
                e,
                ClientEvent::ConnectFailed {
                    reason: hb_net::ConnectFailReason::Refused
                }
            )
        })
    });
    client.shutdown();
}

/// P0: `ControlClient::update_peer` switches a reconnecting client away from a
/// dead address, wakes the backoff sleep early, and completes handshake on the
/// new live endpoint.
#[test]
fn client_update_peer_switches_target_and_wakes_backoff() {
    let probe = TcpListener::bind("127.0.0.1:0").unwrap();
    let closed_addr = probe.local_addr().unwrap();
    drop(probe);

    let live = TcpListener::bind("127.0.0.1:0").unwrap();
    let live_addr = live.local_addr().unwrap();
    live.set_nonblocking(true).unwrap();

    let cfg = ClientConfig {
        backoff_initial: Duration::from_secs(30),
        backoff_max: Duration::from_secs(30),
        connect_timeout: Duration::from_secs(3),
        tick: TICK,
        ..tiny_client_cfg("roaming-client")
    };
    let client = ControlClient::start(closed_addr, cfg);
    assert_eq!(client.peer(), closed_addr);
    assert!(!client.update_peer(closed_addr));

    // Wait for the initial failure against the closed port so the client is
    // parked inside the long 30s backoff sleep.
    wait_until(5000, "initial ConnectFailed", || {
        client
            .poll_events()
            .into_iter()
            .any(|e| matches!(e, ClientEvent::ConnectFailed { .. }))
    });

    assert!(client.update_peer(live_addr));
    assert_eq!(client.peer(), live_addr);

    let server_stream = wait_for(2000, "accept on new peer", || match live.accept() {
        Ok((s, _)) => Some(s),
        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => None,
        Err(e) => panic!("accept failed: {e}"),
    });
    let _ = expect_hello(&server_stream);
    write_frame(
        &server_stream,
        &ControlMsg::Welcome {
            session_id: 7,
            udp_port: 47000,
        },
    );

    wait_until(2000, "Connected on new peer", || {
        client.session_id() == Some(7) && client.server_udp_port() == Some(47000)
    });
    client.shutdown();
}

// ---------------------------------------------------------------------------
// fake-server 辅助（与 ControlClient 对打）
// ---------------------------------------------------------------------------

fn expect_hello(stream: &TcpStream) -> ControlMsg {
    let msg = wait_for(2000, "hello", || match recv_frame(stream, TICK).unwrap() {
        Some(m @ ControlMsg::Hello { .. }) => Some(m),
        _ => None,
    });
    let ControlMsg::Hello { name, proto, group } = msg else {
        unreachable!()
    };
    assert_eq!(proto, 1);
    assert_eq!(group, None);
    ControlMsg::Hello {
        name,
        proto,
        group: None,
    }
}

fn write_frame(stream: &TcpStream, msg: &ControlMsg) {
    let bytes = hb_net::frame_control_msg(msg).unwrap();
    stream
        .set_write_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    (&*stream).write_all(&bytes).unwrap();
}
