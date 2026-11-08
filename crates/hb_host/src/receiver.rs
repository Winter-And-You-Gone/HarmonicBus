//! `hb_host receiver`: TCP control server + UDP discovery + UDP audio into
//! `ReceiverEngine`, mixed to the default output through `ReceiverRt`.
//!
//! Threading (docs/ffi.md split-engine contract): the main thread owns the
//! non-RT `ReceiverEngine` (feeding, control mutations, 1 Hz `events()` /
//! `stats()`); a UDP thread forwards datagrams over a channel; the WASAPI
//! playback worker calls `mix_into` via the `FnMut` pull closure.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use hb_core::engine::ReceiverEngine;
use hb_core::types::{DEFAULT_NAME, EngineConfig, EngineEvent, MAX_SOURCES, SourceId};
use hb_net::{
    AUDIO_PORT, AudioSocket, BroadcastResponder, CTRL_PORT, ControlServer, GroupConfig,
    ServerConfig, ServerEvent, StreamFilter,
};

/// Max UDP audio datagram: 24 B header + 120 frames × 2ch × 4 B.
const PKT_BUF: usize = 984;
/// Main-loop poll tick.
const TICK: Duration = Duration::from_millis(25);

pub fn run(
    name: Option<&str>,
    jitter_target_ms: f32,
    auto_target: bool,
    group: &str,
    group_password: &str,
) -> Result<(), String> {
    let name = name.unwrap_or(DEFAULT_NAME).to_owned();
    let group = group.trim();
    let group_opt = (!group.is_empty()).then_some(group);

    // 与 GUI 端（hb_bridge ReceiverOptions::production）同口径：绑主链路 IP
    // 避免 Wi-Fi/以太网双链路间漂移；绑定失败回退 0.0.0.0（绝不让接收端起不来）。
    let bind_ip = hb_net::primary_local_ipv4().unwrap_or(std::net::Ipv4Addr::UNSPECIFIED);
    let audio = Arc::new(
        match AudioSocket::bind_addr(SocketAddr::from((bind_ip, AUDIO_PORT))) {
            Ok(a) => a,
            Err(e) if bind_ip.is_unspecified() => {
                return Err(format!("bind UDP {AUDIO_PORT}: {e}"));
            }
            Err(e) => {
                eprintln!(
                    "warning: bind UDP {AUDIO_PORT} on {bind_ip} failed ({e}); falling back to 0.0.0.0"
                );
                AudioSocket::bind_addr(SocketAddr::from((
                    std::net::Ipv4Addr::UNSPECIFIED,
                    AUDIO_PORT,
                )))
                .map_err(|e| format!("bind UDP {AUDIO_PORT}: {e}"))?
            }
        },
    );
    let server = match ControlServer::bind(
        SocketAddr::from((bind_ip, CTRL_PORT)),
        AUDIO_PORT,
        ServerConfig {
            group: GroupConfig {
                name: group_opt.map(str::to_owned),
                password: (!group_password.is_empty()).then(|| group_password.to_owned()),
            },
            ..ServerConfig::default()
        },
    ) {
        Ok(s) => s,
        Err(e) if bind_ip.is_unspecified() => return Err(format!("bind TCP {CTRL_PORT}: {e}")),
        Err(e) => {
            eprintln!(
                "warning: bind TCP {CTRL_PORT} on {bind_ip} failed ({e}); falling back to 0.0.0.0"
            );
            ControlServer::bind(
                SocketAddr::from((std::net::Ipv4Addr::UNSPECIFIED, CTRL_PORT)),
                AUDIO_PORT,
                ServerConfig {
                    group: GroupConfig {
                        name: group_opt.map(str::to_owned),
                        password: (!group_password.is_empty()).then(|| group_password.to_owned()),
                    },
                    ..ServerConfig::default()
                },
            )
            .map_err(|e| format!("bind TCP {CTRL_PORT}: {e}"))?
        }
    };
    println!(
        "group: {}",
        match group_opt {
            Some(g) if !group_password.is_empty() => format!("{g} (password protected)"),
            Some(g) => g.to_owned(),
            None if !group_password.is_empty() => "default (password protected)".to_owned(),
            None => "default".to_owned(),
        }
    );

    // Broadcast discovery responder (protocol.md §0.1): the only discovery
    // channel (mDNS removed 2026-11-01). Bind failure just means senders must
    // pass --peer. Kept in scope so the responder lives until shutdown.
    // ANNOUNCE 应答源钉到 ctrl 绑定 IP（与 GUI 端同口径；见 hb_bridge receiver）。
    let _bcast = match (
        BroadcastResponder::bind(name.clone(), CTRL_PORT, group_opt),
        bind_ip,
    ) {
        (Ok(r), ip) if ip != std::net::Ipv4Addr::UNSPECIFIED => {
            Some(r.with_reply_source(std::net::IpAddr::V4(ip)))
        }
        (Ok(r), _) => Some(r),
        (Err(e), _) => {
            eprintln!("warning: broadcast discovery unavailable ({e})");
            None
        }
    };

    let (mut engine, mut rt) = ReceiverEngine::new(EngineConfig {
        device_name: name.clone(),
        jitter_target_ms,
        auto_target,
        max_sources: MAX_SOURCES,
    });
    let filter = Arc::new(StreamFilter::new());

    // Pull closure holds ReceiverRt (docs/ffi.md): FnMut on the playback
    // worker thread; hb_audio_win pre-zeroes the slice (mix_into contract).
    let output = hb_audio_win::open_default_output(move |out| rt.mix_into(out))
        .map_err(|e| format!("open default output: {e}"))?;

    // UDP thread: forward raw datagrams to the engine owner (main thread),
    // 连同 socket 侧到达时间戳（引擎侧取时间会把线程排空延迟算进网络抖动）。
    let (pkt_tx, pkt_rx) = mpsc::channel::<(Vec<u8>, u64)>();
    let udp_thread = {
        let audio = Arc::clone(&audio);
        let filter = Arc::clone(&filter);
        std::thread::Builder::new()
            .name("hb-udp-recv".into())
            .spawn(move || {
                let mut buf = [0u8; PKT_BUF];
                loop {
                    match audio.recv_filtered(&mut buf, &filter) {
                        Ok(Some(p)) => {
                            let arrival_ns = hb_core::engine::now_ns();
                            if pkt_tx
                                .send((buf[..p.packet_bytes].to_vec(), arrival_ns))
                                .is_err()
                            {
                                break; // main loop gone
                            }
                        }
                        Ok(None) => break, // stop()
                        Err(e) => {
                            eprintln!("udp recv error: {e}");
                            break;
                        }
                    }
                }
            })
            .map_err(|e| format!("spawn udp thread: {e}"))?
    };

    let stop = Arc::new(AtomicBool::new(false));
    {
        let stop = Arc::clone(&stop);
        if let Err(e) = ctrlc::set_handler(move || {
            stop.store(true, Ordering::SeqCst);
            eprintln!("\nCtrl-C: shutting down (sending bye to sources)...");
        }) {
            eprintln!("warning: no Ctrl-C handler ({e}); exit will not be graceful");
        }
    }

    eprintln!(
        "receiver '{name}': tcp {CTRL_PORT} + udp {AUDIO_PORT}, jitter target {jitter_target_ms} ms — Ctrl-C to exit"
    );

    // Live TCP sessions, for bye-on-exit; updated from server events.
    let mut live: HashMap<SourceId, String> = HashMap::new();
    let mut last_report = Instant::now();
    let mut quiet_ticks = 0u32;

    while !stop.load(Ordering::SeqCst) {
        match pkt_rx.recv_timeout(TICK) {
            Ok(first) => {
                engine.on_udp_packet_stamped(&first.0, first.1);
                while let Ok(p) = pkt_rx.try_recv() {
                    engine.on_udp_packet_stamped(&p.0, p.1);
                }
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }

        for ev in server.poll_events() {
            match ev {
                ServerEvent::SourceJoined {
                    session_id,
                    name: src,
                    resumed,
                    peer,
                } => {
                    live.insert(session_id, src.clone());
                    // 音频面同流异源加固：钉 TCP 对端 IP（与 GUI 端同口径）。
                    filter.note_peer(session_id, peer.ip());
                    filter.insert(session_id);
                    engine.set_source_name(session_id, &src);
                    // 任何加入都解除挂起；挂起与用户的 muted 是两回事，
                    // 这里不碰 muted（否则界面静音按钮会自己变红）。
                    engine.set_source_suspended(session_id, false);
                    eprintln!(
                        "[ctrl] source joined: {session_id} \"{src}\"{}",
                        if resumed { " (resumed)" } else { "" }
                    );
                }
                ServerEvent::SourceLeft {
                    session_id,
                    name: src,
                    reason,
                } => {
                    // 宽限期保留 TCP 槽位：挂起输出（不动用户的 muted）。
                    engine.set_source_suspended(session_id, true);
                    eprintln!("[ctrl] source left: {session_id} \"{src}\" ({reason:?})");
                }
                ServerEvent::SourceExpired {
                    session_id,
                    name: src,
                } => {
                    filter.remove(session_id);
                    live.remove(&session_id);
                    engine.release_source(session_id);
                    eprintln!("[ctrl] source expired: {session_id} \"{src}\"");
                }
                ServerEvent::StatsReported {
                    session_id, rtt_ms, ..
                } => {
                    engine.note_peer_rtt(session_id, rtt_ms);
                }
                ServerEvent::Rejected { name: src, reason } => {
                    eprintln!("[ctrl] rejected \"{src}\": {reason}");
                }
            }
        }

        // Contract (docs/ffi.md): events() must be polled at 1 Hz or the
        // engine never releases dormant slots.
        if last_report.elapsed() >= Duration::from_secs(1) {
            if last_report.elapsed() > Duration::from_secs(3) {
                last_report = Instant::now(); // resync after a stall
            } else {
                last_report += Duration::from_secs(1);
            }
            for ev in engine.events() {
                match ev {
                    EngineEvent::SourceJoined { stream_id, .. } => {
                        eprintln!("[eng ] source joined: {stream_id}");
                    }
                    EngineEvent::SourceLeft { stream_id } => {
                        eprintln!("[eng ] source left (grace elapsed): {stream_id}");
                    }
                    EngineEvent::UnderrunBurst { stream_id, count } => {
                        eprintln!("[eng ] underrun burst: {stream_id} ×{count}");
                    }
                }
            }
            // Re-apply display names every tick: SourceJoined can be polled
            // before the source's first UDP packet created its engine slot,
            // in which case the earlier set_source_name was silently ignored
            // (set_source_name on an unknown id is a no-op).
            for (id, src) in &live {
                engine.set_source_name(*id, src);
            }
            let stats = engine.stats();
            if stats.is_empty() {
                quiet_ticks += 1;
                if quiet_ticks % 5 == 1 {
                    eprintln!("waiting for senders...");
                }
            } else {
                quiet_ticks = 0;
                for st in stats {
                    eprintln!(
                        "[stat] src {} \"{}\"{} buf {:.1}ms rtt {:.1}ms loss {:.2}% underruns {} overruns {} level {:.1}dBFS jitter {:.2}ms drift {:+.0}ppm tgt {:.1}ms err {:+.2}ms integ {:+.1}",
                        st.stream_id,
                        st.name,
                        if st.muted { " [muted]" } else { "" },
                        st.buffered_ms,
                        st.rtt_ms,
                        st.loss_pct,
                        st.underruns,
                        st.overruns,
                        st.level_dbfs,
                        st.jitter_ms,
                        st.drift_ppm,
                        st.target_ms,
                        st.ctrl_err_ms,
                        st.ctrl_integ
                    );
                }
            }
        }
    }

    // Graceful exit: bye to every live source, then stop everything.
    for id in live.keys() {
        let _ = server.drop_session(*id, "receiver shutting down");
    }
    // Give the per-connection writers a moment to flush the bye frames.
    std::thread::sleep(Duration::from_millis(50));
    drop(output); // stop the playback worker first: no more mixing
    audio.stop(); // unblocks recv_filtered; the UDP thread exits
    // 后台线程 panic 不得静默：join Err 打到 stderr（退出码仍由主流程决定）。
    if let Err(e) = udp_thread.join() {
        eprintln!("receiver udp thread panicked: {e:?}");
    }
    server.shutdown();
    eprintln!("receiver stopped");
    Ok(())
}
