//! `hb_host sender`: WASAPI loopback capture → `SenderEngine` → UDP to the
//! receiver, with `ControlClient` handshake/keepalive/reconnect and 1 Hz
//! stats.
//!
//! Threading (docs/ffi.md RT discipline): the capture callback (RT thread)
//! only pushes into a preallocated SPSC ring; the sender thread pops chunks,
//! packs with `push_pcm` and sends; the main thread drives control events.

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU32, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use hb_core::engine::SenderEngine;
use hb_core::types::{DEFAULT_NAME, EngineConfig, WIFI_TARGET_MS};
use hb_net::{AudioSocket, ClientConfig, ClientEvent, ControlClient, NOT_SELECTED_REASON};

use crate::pcm_ring::pcm_ring;

/// 1 s of frames in the capture→sender ring (worst-case absorption while
/// the sender thread stalls behind a print).
const RING_FRAMES: usize = 48_000;
/// Scratch capacity for one popped chunk (a capture chunk can exceed one
/// engine period after the in-crate rate conversion).
const SCRATCH_SAMPLES: usize = 16_384;

pub fn run(
    peer: SocketAddr,
    name: Option<&str>,
    device: Option<&str>,
    synthetic: bool,
    probe_every: u32,
    group: &str,
    group_password: &str,
) -> Result<(), String> {
    let name = name.unwrap_or(DEFAULT_NAME).to_owned();
    let group = group.trim();
    let stop = Arc::new(AtomicBool::new(false));
    {
        let stop = Arc::clone(&stop);
        if let Err(e) = ctrlc::set_handler(move || {
            stop.store(true, Ordering::SeqCst);
            eprintln!("\nCtrl-C: sending bye...");
        }) {
            eprintln!("warning: no Ctrl-C handler ({e}); exit will not be graceful");
        }
    }

    let client = Arc::new(ControlClient::start(
        peer,
        ClientConfig {
            name: name.clone(),
            group: (!group.is_empty()).then(|| group.to_owned()),
            password: (!group_password.is_empty()).then(|| group_password.to_owned()),
            ..ClientConfig::default()
        },
    ));
    eprintln!(
        "connecting to {peer} (group: {}) ...",
        if group.is_empty() { "default" } else { group }
    );

    let (session, udp_port) = wait_connected(&client, peer, &stop)?;
    eprintln!("connected: session {session}, audio -> udp {udp_port}");

    let audio = Arc::new(
        AudioSocket::bind_addr("0.0.0.0:0").map_err(|e| format!("bind audio socket: {e}"))?,
    );

    // Capture (RT callback) → ring → sender thread (docs/ffi.md discipline).
    let (mut tx, mut rx) = pcm_ring(RING_FRAMES);
    // 合成源：不碰声卡，按实时节拍推全零 PCM（完全无声）。
    //
    // 用途：排查接收端播放回调/重采样吞吐问题时，必须有持续数据流
    // 但又不能真的放出声音。WASAPI loopback 在系统静音时不产帧，
    // 所以必须绕开它。
    let capture: Box<dyn std::any::Any> = if synthetic {
        let stop = Arc::clone(&stop);
        let handle = std::thread::Builder::new()
            .name("hb-synth".into())
            .spawn(move || {
                let mut tx = tx;
                let mut frame: u64 = 0;
                let chunk_frames: u64 = 480; // 10ms @48k
                let zero = vec![0.0f32; (chunk_frames * 2) as usize];
                let mut next = Instant::now();
                while !stop.load(Ordering::SeqCst) {
                    tx.push(&zero, frame * 1_000_000_000 / 48_000);
                    frame += chunk_frames;
                    next += Duration::from_millis(10);
                    let now = Instant::now();
                    if next > now {
                        std::thread::sleep(next - now);
                    } else {
                        next = now;
                    }
                }
            })
            .map_err(|e| format!("spawn synthetic source: {e}"))?;
        Box::new(handle)
    } else {
        let dev = hb_audio_win::start_loopback_capture(device, move |pcm, ts| {
            tx.push(pcm, ts);
        })
        .map_err(|e| format!("start loopback capture: {e}"))?;
        Box::new(dev)
    };
    eprintln!(
        "capturing {} — streaming to {target}{probe}",
        device.unwrap_or("default output"),
        target = SocketAddr::new(peer.ip(), udp_port),
        probe = if probe_every > 0 {
            format!(" (probe every {probe_every} packets)")
        } else {
            String::new()
        }
    );

    // Shared with the sender thread. session/port only change on a
    // `Connected` event; a `Disconnected` deliberately keeps them so the
    // engine (and seq space) survives a grace-window resume (protocol §1).
    let session_cur = Arc::new(AtomicU32::new(session));
    let port_cur = Arc::new(AtomicU16::new(udp_port));
    let rtt_bits = Arc::new(AtomicU32::new(0.0f32.to_bits()));
    let dropped_sends = Arc::new(AtomicU64::new(0));

    let snd_thread = {
        let stop = Arc::clone(&stop);
        let session_cur = Arc::clone(&session_cur);
        let port_cur = Arc::clone(&port_cur);
        let rtt_bits = Arc::clone(&rtt_bits);
        let dropped_sends = Arc::clone(&dropped_sends);
        let audio = Arc::clone(&audio);
        let client = Arc::clone(&client);
        let cfg = EngineConfig {
            device_name: name.clone(),
            jitter_target_ms: WIFI_TARGET_MS,
            auto_target: false,
            max_sources: 1,
        };
        std::thread::Builder::new()
            .name("hb-sender".into())
            .spawn(move || {
                let peer_ip = peer.ip();
                let mut cur_session = 0u32;
                let mut engine: Option<SenderEngine> = None;
                let mut scratch: Vec<f32> = Vec::with_capacity(SCRATCH_SAMPLES);
                let mut last_stats = Instant::now();
                loop {
                    if stop.load(Ordering::SeqCst) {
                        break;
                    }
                    let s = session_cur.load(Ordering::SeqCst);
                    if s != cur_session {
                        // Same-id resume keeps the old engine so the seq space
                        // continues; a genuinely new id restarts from seq 0.
                        cur_session = s;
                        engine = if s == 0 {
                            None
                        } else {
                            let mut e = SenderEngine::new(cfg.clone(), s);
                            if synthetic {
                                // 合成源专用于压测接收端吞吐（全零流），关闭静音抑制。
                                e.set_dtx_enabled(false);
                            }
                            if probe_every > 0 {
                                e.set_probe_interval(probe_every);
                            }
                            Some(e)
                        };
                    }
                    if let Some((ts, _frames)) = rx.pop(&mut scratch) {
                        if let Some(e) = &mut engine {
                            let target = SocketAddr::new(peer_ip, port_cur.load(Ordering::SeqCst));
                            for pkt in e.push_pcm(&scratch, ts) {
                                if audio.send_to(target, &pkt).is_err() {
                                    dropped_sends.fetch_add(1, Ordering::Relaxed);
                                }
                            }
                        }
                    } else {
                        std::thread::sleep(Duration::from_millis(1));
                    }
                    if last_stats.elapsed() >= Duration::from_secs(1) {
                        last_stats += Duration::from_secs(1);
                        if let Some(e) = &engine {
                            let st = e.stats();
                            let rtt = f32::from_bits(rtt_bits.load(Ordering::Relaxed));
                            eprintln!(
                                "[send] session {} sent {} rtt {:.1}ms level {:.1}dBFS ring-drops {} send-fails {}",
                                st.stream_id,
                                st.sent_packets,
                                rtt,
                                st.level_dbfs,
                                rx.dropped(),
                                dropped_sends.load(Ordering::Relaxed)
                            );
                            // Sender-side v1 view: RTT is measured locally from
                            // pongs; loss/jitter/buffering are not observable
                            // without ACKs, reported as 0 (protocol §1 stats).
                            let _ = client.send_stats(rtt, 0.0, 0.0, 0.0);
                        }
                    }
                }
            })
            .map_err(|e| format!("spawn sender thread: {e}"))?
    };

    // Main loop: control events + idle notices.
    let mut last_print = Instant::now();
    let mut last_fail_print = Instant::now();
    while !stop.load(Ordering::SeqCst) {
        for ev in client.poll_events() {
            match ev {
                ClientEvent::Connected {
                    session_id,
                    udp_port,
                } => {
                    session_cur.store(session_id, Ordering::SeqCst);
                    port_cur.store(udp_port, Ordering::SeqCst);
                    eprintln!("[ctrl] connected: session {session_id}, udp {udp_port}");
                }
                ClientEvent::Disconnected { reason } => {
                    eprintln!(
                        "[ctrl] disconnected: {reason:?} (reconnecting; audio continues into the grace window)"
                    );
                }
                ClientEvent::ConnectFailed { reason } => {
                    if last_fail_print.elapsed() >= Duration::from_secs(1) {
                        last_fail_print = Instant::now();
                        match reason {
                            hb_net::ConnectFailReason::Refused => {
                                eprintln!(
                                    "[ctrl] connect refused (target online, receiver not listening; retrying)"
                                );
                            }
                            hb_net::ConnectFailReason::Unreachable => {
                                eprintln!(
                                    "[ctrl] connect failed: target unreachable/timeout (retrying with backoff)"
                                );
                            }
                        }
                    }
                }
                ClientEvent::Rejected { reason } => {
                    eprintln!("[ctrl] rejected: {reason}");
                }
                ClientEvent::RttSample { rtt_ms } => {
                    rtt_bits.store(rtt_ms.to_bits(), Ordering::Relaxed);
                }
                ClientEvent::MetaUpd { gain_db, muted } => {
                    eprintln!("[ctrl] meta: gain {gain_db}dB muted {muted} (display only)");
                }
                ClientEvent::Stats {
                    rtt_ms,
                    jitter_ms,
                    loss_pct,
                    buffered_ms,
                } => {
                    eprintln!(
                        "[recv-view] rtt {rtt_ms:.1}ms jitter {jitter_ms:.2}ms loss {loss_pct:.2}% buf {buffered_ms:.1}ms"
                    );
                }
            }
        }
        if last_print.elapsed() >= Duration::from_secs(1) {
            last_print += Duration::from_secs(1);
            if session_cur.load(Ordering::SeqCst) == 0 {
                eprintln!("[send] idle: waiting for a receiver at {peer}...");
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }

    // Graceful exit: bye (flushed) if in a session, then stop the workers.
    client.disconnect("user exit");
    stop.store(true, Ordering::SeqCst);
    drop(capture);
    // 后台线程 panic 不得静默：join Err 打到 stderr，退出码仍由主流程决定。
    if let Err(e) = snd_thread.join() {
        eprintln!("sender worker panicked: {e:?}");
    }
    eprintln!("sender stopped");
    Ok(())
}

/// Poll for the first `Connected` event; gives up (or cancels on Ctrl-C)
/// after 10 s.
fn wait_connected(
    client: &ControlClient,
    peer: SocketAddr,
    stop: &AtomicBool,
) -> Result<(u32, u16), String> {
    let deadline = Instant::now() + Duration::from_secs(10);
    // 最近一次 busy 理由：群组不符 / 口令错误时，直接把它报给用户，而不是
    // 让他等 10 秒后看到"没有接收端应答"（那会把配置问题误报成网络问题）。
    let mut last_reject: Option<String> = None;
    loop {
        for ev in client.poll_events() {
            match ev {
                ClientEvent::Connected {
                    session_id,
                    udp_port,
                } => return Ok((session_id, udp_port)),
                ClientEvent::Rejected { reason } => {
                    eprintln!("rejected: {reason}");
                    last_reject = Some(reason);
                }
                _ => {}
            }
        }
        if stop.load(Ordering::SeqCst) {
            return Err("cancelled before connecting".into());
        }
        if let Some(reason) = &last_reject {
            // not-selected 是时序性拒绝：用户"先开采集端后勾选"是正常顺序，
            // 与其他 busy（群组/口令错）不同——继续等，让接收端勾上后自然放行。
            if reason != NOT_SELECTED_REASON {
                return Err(format!("receiver refused: {reason}"));
            }
        }
        if Instant::now() >= deadline {
            return Err(format!("no receiver answered at {peer} within 10 s"));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}
