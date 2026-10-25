//! `hb_host selftest`: the automated end-to-end gate (no audio devices), plus
//! the `--live` real-device latency bench.
//!
//! # Gate (`selftest`, exit code non-zero on any failed assertion)
//!
//! One process, two [`AudioSocket`]s over real 127.0.0.1 UDP:
//!
//! * a paced fake-clock sender thread synthesizes a 1 kHz sine (48-frame
//!   period table) at the production rate (480 frames / 10 ms), feeds
//!   `SenderEngine::push_pcm` (PROBE every 80 packets, protocol §2 extra
//!   1-frame packets) and ships the packets;
//! * an engine thread mimics the receiver's UDP path: `recv_filtered` →
//!   `ReceiverEngine::on_udp_packet`, 1 Hz `events()` + stats snapshots;
//! * a pull thread emulates the playback callback: pre-zero, then
//!   `ReceiverRt::mix_into` every 10 ms, accumulating the output.
//!
//! Assertions:
//! a) the output carries 1 kHz energy (Goertzel amplitude ≈ 0.3);
//! b) PROBE cross-correlation peaks sit at the jitter watermark: the measured
//!    send→output latency, corrected by the per-probe ring wait (arrival →
//!    next pull), must equal the jitter target within ±600 frames; measured
//!    frames/ms are printed;
//! c) steady-state underruns are bounded;
//! d) every steady-state `mix_into` allocates nothing (per-thread counting
//!    allocator delta == 0 — the docs/ffi.md RT discipline check).
//!
//! # Live (`selftest --live`, manual aid, never asserts)
//!
//! Same shapes with real devices: loopback capture → engine → default output
//! on one machine; PROBE echoes observed in the captured mix give a
//! best-effort end-to-end milliseconds printout for
//! docs/manual-test-checklist.md M-7.

use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use hb_core::engine::{ReceiverEngine, SenderEngine};
use hb_core::packet::{FLAG_PROBE, PacketHeader};
use hb_core::types::{EngineConfig, EngineEvent, MAX_SOURCES, SourceStats, WIRED_TARGET_MS};
use hb_net::{AudioSocket, StreamFilter};

use crate::pace::Pacer;
use crate::pcm_ring::pcm_ring;

/// Selftest stream id (any non-zero; mirrors a `welcome.session_id`).
const STREAM_ID: u32 = 0x5E1F;
/// Live-bench stream id.
const LIVE_STREAM_ID: u32 = 0x51A7;
/// Emulated playback callback size: 10 ms at 48 kHz.
const PULL_FRAMES: usize = 480;
const PULL_PERIOD: Duration = Duration::from_millis(10);
/// Phase offset of the pull grid behind the send grid; any value works
/// because the per-probe ring wait is measured, not assumed.
const PULL_PHASE_MS: u64 = 5;
/// Sender synthesis chunk (one engine period).
const CHUNK_FRAMES: usize = 480;
/// One PROBE pulse every N audio packets (80 × 120 frames = 200 ms).
const PROBE_EVERY: u32 = 80;
/// Max UDP datagram: 24 B header + 120 frames × 2ch × 4 B.
const PKT_BUF: usize = 984;
/// Frames per nanosecond at the fixed 48 kHz rate.
const FRAMES_PER_NS: f64 = 48_000.0 / 1e9;
/// Allowed deviation of the probe-derived buffer level from the jitter
/// target: activation overshoot (one pull of packet quantisation) + the
/// 120-frame packet sawtooth + PI settling residue.
const LATENCY_TOL_FRAMES: f64 = 600.0;
/// Max underruns tolerated inside the steady-state window.
const MAX_STEADY_UNDERRUNS: u64 = 2;
/// Sine amplitude (headroom below the 1.0 probe impulse).
const SINE_AMP: f32 = 0.3;
const SINE_HZ: f64 = 1000.0;
/// Pulse peak threshold in the output: sine peaks at 0.3, resampler
/// sidelobes sit lower; the smeared pulse peaks near 1.0.
const PULSE_THRESH: f32 = 0.55;
/// Scratch capacity for one popped capture chunk in the live bench.
const SCRATCH_SAMPLES: usize = 16_384;

pub fn run(quick: bool, live: bool) -> Result<(), String> {
    if live { run_live() } else { run_gate(quick) }
}

struct ProbeSend {
    frame: u64,
    ns: u64,
}

struct ProbeRecv {
    frame: u64,
    ns: u64,
}

struct ProbeMeasure {
    lat_ms: f64,
    ring_ms: f64,
    excess_frames: f64,
}

pub fn run_gate(quick: bool) -> Result<(), String> {
    let run_ms: u64 = if quick { 3_000 } else { 7_000 };
    let warm_ms: u64 = if quick { 1_000 } else { 2_000 };
    let steady_hold_ms = run_ms - 300;
    let target_ms = WIRED_TARGET_MS;
    let target_frames = (target_ms as f64 * 48.0) as usize;

    let rx_sock = Arc::new(
        AudioSocket::bind_addr("127.0.0.1:0").map_err(|e| format!("bind rx socket: {e}"))?,
    );
    let tx_sock = Arc::new(
        AudioSocket::bind_addr("127.0.0.1:0").map_err(|e| format!("bind tx socket: {e}"))?,
    );
    let rx_addr = rx_sock
        .local_addr()
        .map_err(|e| format!("rx local addr: {e}"))?;
    let filter = Arc::new(StreamFilter::new());
    filter.insert(STREAM_ID);

    let (mut engine, mut rt) = ReceiverEngine::new(EngineConfig {
        device_name: "selftest".into(),
        jitter_target_ms: target_ms,
        max_sources: MAX_SOURCES,
    });

    let t0 = Instant::now();
    let pacer = Pacer::calibrated();

    let stop = Arc::new(AtomicBool::new(false));
    let steady = Arc::new(AtomicBool::new(false));
    let steady_start_ns = AtomicU64::new(0);
    let steady_end_ns = AtomicU64::new(0);
    let probes_send = Arc::new(Mutex::new(Vec::<ProbeSend>::new()));
    let probes_recv = Arc::new(Mutex::new(Vec::<ProbeRecv>::new()));
    let pull_walls = Arc::new(Mutex::new(Vec::<u64>::new()));
    let output = Arc::new(Mutex::new(Vec::<f32>::new()));
    let snaps = Arc::new(Mutex::new(Vec::<(u64, Vec<SourceStats>)>::new()));
    let underrun_events = Arc::new(AtomicU64::new(0));
    let alloc_checks = Arc::new(AtomicU64::new(0));
    let alloc_violations = Arc::new(AtomicU64::new(0));

    // ---- emulated playback callback: pre-zero + mix_into every 10 ms ----
    let pull_thread = {
        let stop = Arc::clone(&stop);
        let steady = Arc::clone(&steady);
        let walls = Arc::clone(&pull_walls);
        let output = Arc::clone(&output);
        let checks = Arc::clone(&alloc_checks);
        let violations = Arc::clone(&alloc_violations);
        std::thread::Builder::new()
            .name("hb-selftest-pull".into())
            .spawn(move || {
                let mut out = [0.0f32; PULL_FRAMES * 2];
                let start = Instant::now();
                let mut k: u32 = 0;
                loop {
                    pacer.sleep_until(
                        start + Duration::from_millis(PULL_PHASE_MS) + PULL_PERIOD * k,
                    );
                    if stop.load(Ordering::SeqCst) {
                        break;
                    }
                    let w_ns = t0.elapsed().as_nanos() as u64;
                    let mark = crate::alloc_counter::thread_alloc_mark();
                    out.fill(0.0); // 契约：调用方预清零（与 hb_audio_win 播放层一致）
                    rt.mix_into(&mut out);
                    let delta = crate::alloc_counter::thread_alloc_delta(mark);
                    if steady.load(Ordering::SeqCst) {
                        checks.fetch_add(1, Ordering::Relaxed);
                        if delta != 0 && violations.fetch_add(1, Ordering::Relaxed) == 0 {
                            eprintln!("[alloc] VIOLATION: one mix_into allocated {delta} time(s)");
                        }
                    }
                    walls.lock().unwrap().push(w_ns);
                    output.lock().unwrap().extend_from_slice(&out);
                    k += 1;
                }
            })
            .map_err(|e| format!("spawn pull thread: {e}"))?
    };

    // ---- sender: fake-clock 1 kHz sine + PROBE, paced at the production rate ----
    let sender_thread = {
        let stop = Arc::clone(&stop);
        let tx_sock = Arc::clone(&tx_sock);
        let probes = Arc::clone(&probes_send);
        std::thread::Builder::new()
            .name("hb-selftest-send".into())
            .spawn(move || {
                let mut engine = SenderEngine::new(
                    EngineConfig {
                        device_name: "selftest-tx".into(),
                        jitter_target_ms: target_ms,
                        max_sources: 1,
                    },
                    STREAM_ID,
                );
                engine.set_probe_interval(PROBE_EVERY);
                let sine: [f32; 48] = std::array::from_fn(|i| {
                    (2.0 * std::f64::consts::PI * SINE_HZ * i as f64 / 48_000.0).sin() as f32
                        * SINE_AMP
                });
                let mut pcm = vec![0.0f32; CHUNK_FRAMES * 2];
                let mut frame: u64 = 0;
                let mut cum_frames: u64 = 0;
                let start = Instant::now();
                let mut k: u32 = 0;
                loop {
                    pacer.sleep_until(start + PULL_PERIOD * k);
                    if stop.load(Ordering::SeqCst) {
                        break;
                    }
                    let ts_ns = frame * 1_000_000_000 / 48_000; // fake clock
                    for (f, slot) in pcm.as_chunks_mut::<2>().0.iter_mut().enumerate() {
                        let s = sine[((frame + f as u64) % 48) as usize];
                        slot[0] = s;
                        slot[1] = s;
                    }
                    for pkt in engine.push_pcm(&pcm, ts_ns) {
                        if let Ok((h, _)) = PacketHeader::decode_packet(&pkt) {
                            if h.flags & FLAG_PROBE != 0 {
                                // PROBE occupies a seq but no timeline frames:
                                // its fake position is the frames sent so far.
                                probes.lock().unwrap().push(ProbeSend {
                                    frame: cum_frames,
                                    ns: t0.elapsed().as_nanos() as u64,
                                });
                            } else {
                                cum_frames += u64::from(h.frames);
                            }
                        }
                        let _ = tx_sock.send_to(rx_addr, &pkt);
                    }
                    frame += CHUNK_FRAMES as u64;
                    k += 1;
                }
            })
            .map_err(|e| format!("spawn sender thread: {e}"))?
    };

    // ---- engine owner: UDP recv → on_udp_packet, 1 Hz events()/stats ----
    let engine_thread = {
        let rx_sock = Arc::clone(&rx_sock);
        let filter = Arc::clone(&filter);
        let probes_recv = Arc::clone(&probes_recv);
        let snaps = Arc::clone(&snaps);
        let underrun_events = Arc::clone(&underrun_events);
        std::thread::Builder::new()
            .name("hb-selftest-eng".into())
            .spawn(move || {
                let mut buf = [0u8; PKT_BUF];
                let mut named = false;
                let mut last_tick = Instant::now();
                while let Ok(Some(p)) = rx_sock.recv_filtered(&mut buf, &filter) {
                    if p.header.flags & FLAG_PROBE != 0 {
                        probes_recv.lock().unwrap().push(ProbeRecv {
                            frame: p.header.capture_ts_ns * 48_000 / 1_000_000_000,
                            ns: t0.elapsed().as_nanos() as u64,
                        });
                    }
                    engine.on_udp_packet(&buf[..p.packet_bytes]);
                    if last_tick.elapsed() >= Duration::from_secs(1) {
                        last_tick += Duration::from_secs(1);
                        for ev in engine.events() {
                            if let EngineEvent::UnderrunBurst { count, .. } = ev {
                                underrun_events.fetch_add(u64::from(count), Ordering::Relaxed);
                            }
                        }
                        let st = engine.stats();
                        if !st.is_empty() {
                            if !named {
                                engine.set_source_name(STREAM_ID, "selftest-sine");
                                named = true;
                            }
                            snaps
                                .lock()
                                .unwrap()
                                .push((t0.elapsed().as_nanos() as u64, st));
                        }
                    }
                }
                let _ = engine.events();
            })
            .map_err(|e| format!("spawn engine thread: {e}"))?
    };

    // ---- orchestrate: warm-up → steady window (alloc checks on) → stop ----
    wait_until(t0 + Duration::from_millis(warm_ms));
    steady_start_ns.store(t0.elapsed().as_nanos() as u64, Ordering::SeqCst);
    steady.store(true, Ordering::SeqCst);
    wait_until(t0 + Duration::from_millis(steady_hold_ms));
    steady_end_ns.store(t0.elapsed().as_nanos() as u64, Ordering::SeqCst);
    steady.store(false, Ordering::SeqCst);
    stop.store(true, Ordering::SeqCst);
    rx_sock.stop(); // unblocks the engine thread's recv_filtered
    let _ = sender_thread.join();
    let _ = engine_thread.join();
    let _ = pull_thread.join();

    // ---- analysis ----
    let output = output.lock().unwrap().clone();
    let walls = pull_walls.lock().unwrap().clone();
    let probes_send = std::mem::take(&mut *probes_send.lock().unwrap());
    let probes_recv = std::mem::take(&mut *probes_recv.lock().unwrap());
    let snaps = snaps.lock().unwrap().clone();
    let s_start = steady_start_ns.load(Ordering::SeqCst);
    let s_end = steady_end_ns.load(Ordering::SeqCst);

    let total_frames = output.len() / 2;
    eprintln!(
        "[selftest] target {target_ms} ms = {target_frames} frames; run {run_ms} ms (warm {warm_ms} ms); pacer {}",
        if pacer.spins() { "spin" } else { "sleep" }
    );
    eprintln!(
        "[selftest] output {total_frames} frames ({:.2} s) over {} pulls",
        total_frames as f64 / 48_000.0,
        walls.len()
    );

    let mut failures: Vec<String> = Vec::new();

    // (a) sine energy: RMS level + zero-crossing frequency over the steady
    // window. (A long Goertzel bin would be defeated by the PI's ±2000 ppm
    // ratio clamp frequency-shifting the tone by up to ~2 Hz.)
    let a0 = (frame_of_ns(&walls, s_start + 200_000_000) * 2).min(output.len());
    let a1 = (frame_of_ns(&walls, s_end) * 2).min(output.len());
    let (freq, rms) = if a1 > a0 + 9_600 {
        let seg = &output[a0..a1];
        (zero_cross_hz(seg, 2, 48_000.0), rms_strided(seg, 2))
    } else {
        (0.0, 0.0)
    };
    eprintln!(
        "[a] sine: rms {rms:.3} (want ≈{:.3} for amp {SINE_AMP}), freq {freq:.0} Hz (want ≈{SINE_HZ})",
        f64::from(SINE_AMP) / 2.0f64.sqrt()
    );
    if !(0.15..=0.30).contains(&rms) {
        failures.push(format!(
            "sine energy missing: rms {rms:.3}, expected ≈{:.3}",
            f64::from(SINE_AMP) / 2.0f64.sqrt()
        ));
    }
    if !(900.0..=1100.0).contains(&freq) {
        failures.push(format!(
            "sine frequency off: {freq:.0} Hz, expected ≈{SINE_HZ}"
        ));
    }

    // (b) PROBE cross-correlation latency vs the jitter watermark
    let mut measures: Vec<ProbeMeasure> = Vec::new();
    let mut lost_probes = 0u32;
    let mut unpeaked = 0u32;
    for ps in &probes_send {
        if !(s_start + 200_000_000..=s_end).contains(&ps.ns) {
            continue; // activation / PI-transient probes are not steady-state
        }
        let Some(pr) = probes_recv.iter().find(|r| r.frame == ps.frame) else {
            lost_probes += 1; // loopback loss (not expected) or tail probe
            continue;
        };
        let Some(&w_next) = walls.iter().find(|&&w| w > pr.ns) else {
            lost_probes += 1; // arrived after the last pull
            continue;
        };
        let ring_ns = w_next - pr.ns;
        let from = frame_of_ns(&walls, ps.ns + 2_000_000) * 2;
        let to = (frame_of_ns(
            &walls,
            ps.ns + (2 + u64::from(target_ms as u32) + 30) * 1_000_000,
        ) * 2)
            .min(output.len());
        if to <= from + 16 {
            unpeaked += 1;
            continue;
        }
        let Some(peak) = find_pulse_peak(&output, from, to, PULSE_THRESH) else {
            unpeaked += 1;
            continue;
        };
        let out_frame = peak / 2;
        let k = out_frame / PULL_FRAMES;
        let o = out_frame % PULL_FRAMES;
        let Some(&w) = walls.get(k) else {
            unpeaked += 1;
            continue;
        };
        let peak_ns = w + (o as f64 / 48_000.0 * 1e9) as u64;
        let lat_ns = peak_ns.saturating_sub(ps.ns);
        measures.push(ProbeMeasure {
            lat_ms: lat_ns as f64 / 1e6,
            ring_ms: ring_ns as f64 / 1e6,
            excess_frames: lat_ns.saturating_sub(ring_ns) as f64 * FRAMES_PER_NS,
        });
    }

    if measures.len() < 4 {
        failures.push(format!(
            "too few PROBE measurements: {}/{} (lost {lost_probes}, unpeaked {unpeaked})",
            measures.len(),
            probes_send.len()
        ));
    } else {
        let mut lats: Vec<f64> = measures.iter().map(|m| m.lat_ms).collect();
        let mut rings: Vec<f64> = measures.iter().map(|m| m.ring_ms).collect();
        let mut excess: Vec<f64> = measures.iter().map(|m| m.excess_frames).collect();
        let (ml, mr, me) = (median(&mut lats), median(&mut rings), median(&mut excess));
        let vals: Vec<String> = measures
            .iter()
            .map(|m| format!("{:.0}", m.excess_frames))
            .collect();
        eprintln!(
            "[b] probes {}/{} peaked: send→output {:.2} ms − ring wait {:.2} ms = median {:.0} frames ({:.2} ms) vs target {target_frames} ± {LATENCY_TOL_FRAMES}",
            measures.len(),
            probes_send.len(),
            ml,
            mr,
            me,
            me / 48.0
        );
        eprintln!("[b] per-probe excess frames: {}", vals.join(" "));
        if (me - target_frames as f64).abs() > LATENCY_TOL_FRAMES {
            failures.push(format!(
                "PROBE latency off target: median {:.0} frames, target {target_frames} ± {LATENCY_TOL_FRAMES}",
                me
            ));
        }
    }

    // (c) steady-state underruns bounded
    let u0 = underruns_at(&snaps, s_start);
    let u1 = underruns_at(&snaps, s_end);
    let steady_underruns = u1.saturating_sub(u0);
    let last_buf = snaps
        .last()
        .and_then(|(_, st)| st.first())
        .map(|s| s.buffered_ms);
    eprintln!(
        "[c] underruns in steady window: {steady_underruns} (bound {MAX_STEADY_UNDERRUNS}); engine buffered {} ms; burst events {}",
        last_buf.map_or("?".into(), |v| format!("{v:.1}")),
        underrun_events.load(Ordering::Relaxed)
    );
    if steady_underruns > MAX_STEADY_UNDERRUNS {
        failures.push(format!(
            "steady-state underruns {steady_underruns} > {MAX_STEADY_UNDERRUNS}"
        ));
    }

    // (d) RT zero-allocation (per-thread counting allocator)
    let checks = alloc_checks.load(Ordering::Relaxed);
    let viol = alloc_violations.load(Ordering::Relaxed);
    eprintln!("[d] steady-state mix_into calls checked {checks}, allocating calls {viol}");
    if checks == 0 {
        failures.push("no steady-state mix_into allocation checks ran".into());
    }
    if viol != 0 {
        failures.push(format!(
            "{viol} steady-state mix_into calls allocated (RT zero-allocation violation)"
        ));
    }

    if failures.is_empty() {
        eprintln!("SELFTEST PASS ({})", if quick { "quick" } else { "full" });
        Ok(())
    } else {
        for f in &failures {
            eprintln!("SELFTEST FAIL: {f}");
        }
        Err(format!("selftest failed: {} assertion(s)", failures.len()))
    }
}

/// Real-device variant: loopback capture → engine → default output on one
/// machine. Prints best-effort PROBE echo latencies; verification is manual.
pub fn run_live() -> Result<(), String> {
    const RUN_SECS: u64 = 10;
    eprintln!(
        "[live] real-device latency bench ({RUN_SECS}s): loopback capture → engine → default output."
    );
    eprintln!(
        "[live] expect periodic clicks; keep volume LOW (source gain -12 dB). Echo timing aids manual verification (docs/manual-test-checklist.md M-7)."
    );

    let rx_sock = Arc::new(
        AudioSocket::bind_addr("127.0.0.1:0").map_err(|e| format!("bind rx socket: {e}"))?,
    );
    let tx_sock = Arc::new(
        AudioSocket::bind_addr("127.0.0.1:0").map_err(|e| format!("bind tx socket: {e}"))?,
    );
    let rx_addr = rx_sock
        .local_addr()
        .map_err(|e| format!("rx local addr: {e}"))?;
    let filter = Arc::new(StreamFilter::new());
    filter.insert(LIVE_STREAM_ID);

    let (mut engine, mut rt) = ReceiverEngine::new(EngineConfig {
        device_name: "selftest-live".into(),
        jitter_target_ms: WIRED_TARGET_MS,
        max_sources: MAX_SOURCES,
    });
    let output = hb_audio_win::open_default_output(move |out| rt.mix_into(out))
        .map_err(|e| format!("open default output: {e}"))?;
    let (mut tx, mut rx) = pcm_ring(48_000);
    let capture = hb_audio_win::start_loopback_capture(None, move |pcm, ts| {
        tx.push(pcm, ts);
    })
    .map_err(|e| format!("start loopback capture: {e}"))?;

    let t0 = Instant::now();
    let stop = Arc::new(AtomicBool::new(false));
    let probes = Arc::new(Mutex::new(Vec::<u64>::new()));
    let spikes = Arc::new(Mutex::new(Vec::<u64>::new()));
    let gain_set = Arc::new(AtomicBool::new(false));
    /// Echo threshold: the pulse is attenuated by the -12 dB source gain.
    const ECHO_THRESH: f32 = 0.10;
    const SPIKE_REFRACT_MS: u64 = 20;

    let engine_thread = {
        let rx_sock = Arc::clone(&rx_sock);
        let filter = Arc::clone(&filter);
        let gain_set = Arc::clone(&gain_set);
        std::thread::Builder::new()
            .name("hb-live-eng".into())
            .spawn(move || {
                let mut buf = [0u8; PKT_BUF];
                let mut last_tick = Instant::now();
                while let Ok(Some(p)) = rx_sock.recv_filtered(&mut buf, &filter) {
                    engine.on_udp_packet(&buf[..p.packet_bytes]);
                    if last_tick.elapsed() >= Duration::from_secs(1) {
                        last_tick += Duration::from_secs(1);
                        for ev in engine.events() {
                            if let EngineEvent::UnderrunBurst { count, .. } = ev {
                                eprintln!("[live] underrun burst ×{count}");
                            }
                        }
                        let st = engine.stats();
                        if !st.is_empty() && !gain_set.load(Ordering::SeqCst) {
                            engine.set_source_gain(LIVE_STREAM_ID, -12.0);
                            engine.set_source_name(LIVE_STREAM_ID, "selftest-live");
                            gain_set.store(true, Ordering::SeqCst);
                        }
                    }
                }
                let _ = engine.events();
            })
            .map_err(|e| format!("spawn engine thread: {e}"))?
    };

    let sender_thread = {
        let stop = Arc::clone(&stop);
        let tx_sock = Arc::clone(&tx_sock);
        let probes = Arc::clone(&probes);
        let spikes = Arc::clone(&spikes);
        std::thread::Builder::new()
            .name("hb-live-send".into())
            .spawn(move || {
                let mut engine = SenderEngine::new(
                    EngineConfig {
                        device_name: "selftest-live-tx".into(),
                        jitter_target_ms: WIRED_TARGET_MS,
                        max_sources: 1,
                    },
                    LIVE_STREAM_ID,
                );
                engine.set_probe_interval(PROBE_EVERY);
                let mut scratch: Vec<f32> = Vec::with_capacity(SCRATCH_SAMPLES);
                let mut last_spike_ns = 0u64;
                let mut last_stats = Instant::now();
                loop {
                    if stop.load(Ordering::SeqCst) {
                        break;
                    }
                    match rx.pop(&mut scratch) {
                        Some((ts, frames)) => {
                            let samples = frames as usize * 2;
                            let now_ns = t0.elapsed().as_nanos() as u64;
                            // Best-effort echo detection in the captured mix
                            // (the loopback contains our own output).
                            if scratch[..samples].iter().any(|&s| s.abs() > ECHO_THRESH)
                                && now_ns.saturating_sub(last_spike_ns)
                                    > SPIKE_REFRACT_MS * 1_000_000
                            {
                                last_spike_ns = now_ns;
                                spikes.lock().unwrap().push(now_ns);
                            }
                            for pkt in engine.push_pcm(&scratch[..samples], ts) {
                                if let Ok((h, _)) = PacketHeader::decode_packet(&pkt)
                                    && h.flags & FLAG_PROBE != 0
                                {
                                    probes.lock().unwrap().push(t0.elapsed().as_nanos() as u64);
                                }
                                let _ = tx_sock.send_to(rx_addr, &pkt);
                            }
                        }
                        None => std::thread::sleep(Duration::from_millis(1)),
                    }
                    if last_stats.elapsed() >= Duration::from_secs(1) {
                        last_stats += Duration::from_secs(1);
                        eprintln!(
                            "[live] sent {} packets, capture drops {}",
                            engine.stats().sent_packets,
                            rx.dropped()
                        );
                    }
                }
            })
            .map_err(|e| format!("spawn sender thread: {e}"))?
    };

    wait_until(t0 + Duration::from_secs(RUN_SECS));
    stop.store(true, Ordering::SeqCst);
    rx_sock.stop();
    let _ = sender_thread.join();
    let _ = engine_thread.join();
    drop(capture);
    drop(output);

    // Echo report: first spike within 400 ms after each probe send.
    let probe_ns = std::mem::take(&mut *probes.lock().unwrap());
    let spike_ns = std::mem::take(&mut *spikes.lock().unwrap());
    let mut deltas: Vec<f64> = Vec::new();
    for p in &probe_ns {
        if let Some(&s) = spike_ns
            .iter()
            .find(|&&s| s > p + 2_000_000 && s <= p + 400_000_000)
        {
            deltas.push((s - p) as f64 / 1e6);
        }
    }
    deltas.sort_by(f64::total_cmp);
    if deltas.is_empty() {
        eprintln!(
            "[live] no probe echoes detected (system silent or below threshold) — run the manual bench M-7"
        );
    } else {
        eprintln!(
            "[live] PROBE → captured-output echo: {} echoes, median {:.1} ms (min {:.1}, max {:.1}); path = engine buffer + output DAC + loopback tap — validate by ear (M-7)",
            deltas.len(),
            deltas[deltas.len() / 2],
            deltas[0],
            deltas[deltas.len() - 1]
        );
    }
    eprintln!("[live] done");
    Ok(())
}

fn wait_until(t: Instant) {
    while Instant::now() < t {
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Output frame index whose playback wall time is `ns`, per the recorded
/// pull walls (pull k starts at `walls[k]` and covers frames k·480…).
fn frame_of_ns(walls: &[u64], ns: u64) -> usize {
    let Some(&first) = walls.first() else {
        return 0;
    };
    if ns <= first {
        return 0;
    }
    let k = walls.partition_point(|&w| w <= ns) - 1;
    let w = walls[k];
    k * PULL_FRAMES + (((ns - w) as f64) * FRAMES_PER_NS) as usize
}

/// Cross-correlation peak of the probe pulse within `out[from..to]`:
/// the pulse is a 1-frame unit impulse smeared by the resampler's symmetric
/// sinc, so correlating against the unit-impulse template (argmax |x|)
/// locates the pulse center. Returns the absolute sample index.
fn find_pulse_peak(out: &[f32], from: usize, to: usize, thresh: f32) -> Option<usize> {
    let to = to.min(out.len());
    if from >= to {
        return None;
    }
    let (i, v) = out[from..to]
        .iter()
        .enumerate()
        .max_by(|a, b| a.1.abs().total_cmp(&b.1.abs()))?;
    (v.abs() >= thresh).then(|| from + i)
}

/// Dominant-frequency estimate via the mean zero-crossing rate over strided
/// samples (stride 2 picks the L channel of interleaved stereo). For a clean
/// tone this is exact to within a fraction of a hertz; PI ratio clamping
/// shifts it by ≤ ~2 Hz, far inside the gate's tolerance.
fn zero_cross_hz(x: &[f32], stride: usize, sample_rate: f64) -> f64 {
    let n = x.len() / stride;
    if n < 2 {
        return 0.0;
    }
    let mut crossings = 0u64;
    let mut prev = x[0];
    for i in 1..n {
        let v = x[i * stride];
        if (v >= 0.0) != (prev >= 0.0) {
            crossings += 1;
        }
        prev = v;
    }
    crossings as f64 * sample_rate / (2.0 * n as f64)
}

fn rms_strided(x: &[f32], stride: usize) -> f64 {
    let n = x.len() / stride;
    if n == 0 {
        return 0.0;
    }
    let sum: f64 = x
        .chunks_exact(stride)
        .map(|c| f64::from(c[0]) * f64::from(c[0]))
        .sum();
    (sum / n as f64).sqrt()
}

fn median(v: &mut [f64]) -> f64 {
    if v.is_empty() {
        return 0.0;
    }
    v.sort_by(f64::total_cmp);
    v[v.len() / 2]
}

/// Latest engine-reported underrun count at or before `at_ns`.
fn underruns_at(snaps: &[(u64, Vec<SourceStats>)], at_ns: u64) -> u64 {
    snaps
        .iter()
        .rev()
        .find(|(ns, _)| *ns <= at_ns)
        .and_then(|(_, st)| st.first())
        .map(|s| s.underruns)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zero_cross_recovers_sine_frequency() {
        let n = 48_000;
        let x: Vec<f32> = (0..n)
            .map(|i| (2.0 * std::f64::consts::PI * 1000.0 * i as f64 / 48_000.0).sin() as f32 * 0.3)
            .collect();
        let f = zero_cross_hz(&x, 1, 48_000.0);
        assert!((f - 1000.0).abs() < 2.0, "freq {f}");
        // Strided channel pick (stereo interleave) gives the same answer.
        let mut stereo: Vec<f32> = Vec::with_capacity(n * 2);
        for v in &x {
            stereo.push(*v);
            stereo.push(*v);
        }
        let f2 = zero_cross_hz(&stereo, 2, 48_000.0);
        assert!((f2 - 1000.0).abs() < 2.0, "strided freq {f2}");
        // DC has no crossings.
        let dc = vec![0.25f32; 4800];
        assert_eq!(zero_cross_hz(&dc, 1, 48_000.0), 0.0);
    }

    #[test]
    fn pulse_peak_found_at_impulse() {
        let mut x = vec![0.0f32; 4096];
        for i in 0..x.len() / 2 {
            let s = (2.0 * std::f64::consts::PI * 1000.0 * i as f64 / 48_000.0).sin() as f32 * 0.3;
            x[i * 2] = s;
            x[i * 2 + 1] = s;
        }
        x[2000] = 1.0; // probe impulse (smeared peak sits at its center)
        x[2001] = 1.0;
        // max_by breaks ties toward the later sample; either center is fine.
        let peak = find_pulse_peak(&x, 0, x.len(), 0.55);
        assert!(matches!(peak, Some(2000) | Some(2001)), "peak {peak:?}");
        assert_eq!(find_pulse_peak(&x, 3000, 4000, 0.55), None);
        assert_eq!(find_pulse_peak(&x, 5000, 100, 0.55), None); // bad window
    }

    #[test]
    fn median_and_frame_mapping() {
        let mut v = vec![3.0, 1.0, 2.0];
        assert_eq!(median(&mut v), 2.0);
        let mut empty: Vec<f64> = Vec::new();
        assert_eq!(median(&mut empty), 0.0);

        // Pull walls every 10 ms starting at 5 ms: frame at 15 ms is in pull 1.
        let walls = [5_000_000u64, 15_000_000, 25_000_000];
        assert_eq!(frame_of_ns(&walls, 15_000_000), PULL_FRAMES);
        assert_eq!(frame_of_ns(&walls, 5_000_000), 0);
        assert_eq!(frame_of_ns(&walls, 4_000_000), 0);
        assert_eq!(frame_of_ns(&walls, 16_000_000), PULL_FRAMES + 48);
    }

    #[test]
    fn underrun_snapshots_pick_nearest_before() {
        let mk = |u: u64| {
            vec![SourceStats {
                stream_id: 1,
                name: String::new(),
                gain_db: 0.0,
                muted: false,
                level_dbfs: 0.0,
                buffered_ms: 0.0,
                jitter_ms: 0.0,
                rtt_ms: 0.0,
                loss_pct: 0.0,
                underruns: u,
                overruns: 0,
                drift_ppm: 0.0,
            }]
        };
        let snaps = vec![(1_000u64, mk(0)), (2_000, mk(1)), (3_000, mk(4))];
        assert_eq!(underruns_at(&snaps, 2_500), 1);
        assert_eq!(underruns_at(&snaps, 9_999), 4);
        assert_eq!(underruns_at(&snaps, 500), 0);
    }
}
