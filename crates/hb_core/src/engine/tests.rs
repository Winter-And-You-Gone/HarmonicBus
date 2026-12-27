use std::sync::atomic::Ordering;

use rubato::Resampler;

use super::diagnostics::*;
use super::resample::{DriftCtrl, build_resampler};
use super::source::PktMsg;
use super::*;
use crate::packet::{FLAG_PROBE, HEADER_LEN, PacketError, PacketHeader};
use crate::types::{EngineConfig, EngineEvent, MAX_SOURCES};

fn cfg(target_ms: f32) -> EngineConfig {
    EngineConfig {
        device_name: "t".into(),
        jitter_target_ms: target_ms,
        // 旧测试验的是固定档位的收敛行为，自适应单独测。
        auto_target: false,
        max_sources: MAX_SOURCES,
    }
}

fn cfg_auto(target_ms: f32) -> EngineConfig {
    EngineConfig {
        device_name: "t".into(),
        jitter_target_ms: target_ms,
        auto_target: true,
        max_sources: MAX_SOURCES,
    }
}

fn audio_pkt(stream_id: u32, seq: u32, ts_ns: u64, samples: &[f32]) -> Vec<u8> {
    let mut buf = vec![0u8; HEADER_LEN + samples.len() * 4];
    PacketHeader {
        flags: 0,
        stream_id,
        seq,
        capture_ts_ns: ts_ns,
        frames: (samples.len() / 2) as u16,
    }
    .encode_into((&mut buf[..HEADER_LEN]).try_into().unwrap());
    for (i, s) in samples.iter().enumerate() {
        buf[HEADER_LEN + i * 4..HEADER_LEN + i * 4 + 4].copy_from_slice(&s.to_le_bytes());
    }
    buf
}

// ---------- 自适应目标水位 ----------

/// 喂一包（指定到达时刻与发送时间戳）。
///
/// 每包 120 帧（=2.5ms @48k），与真实包一致。
/// 注意：`audio_pkt` 从 samples.len()/2 推包头 frames，
/// 所以必须给 240 个样本（双声道 120 帧），不能只给两个。
fn feed(engine: &mut ReceiverEngine, seq: u32, arrival_ns: u64, capture_ns: u64) {
    let pkt = audio_pkt(1, seq, capture_ns, &[0.1f32; 240]);
    let (h, _) = PacketHeader::decode_packet(&pkt).unwrap();
    let slot = engine.slot_for(h.stream_id).expect("slot");
    engine.observe_network_at(slot, &h, arrival_ns);
    engine.admit(
        slot,
        PktMsg {
            slot: slot as u8,
            epoch: 0,
            seq,
            frames: h.frames,
            samples: [0.0; SAMPLES_PER_PKT],
        },
    );
}

const STEP_NS: u64 = 2_500_000;

/// 正常节拍喂 duration_ms；`burst>1` 时每 40 包把后续 burst 包
/// 攒到同一到达时刻投递（模拟 Wi-Fi 驱动缓冲），**包数不变**。
fn run_bursty_from(engine: &mut ReceiverEngine, duration_ms: u64, burst: u32, from_ms: u64) {
    let base_ns: u64 = 1_000_000 + from_ms * 1_000_000;
    let n: u64 = duration_ms * 400 / 1000;
    let mut k: u64 = 0;
    while k < n {
        if burst > 1 && k > 0 && k.is_multiple_of(40) {
            let arrive = base_ns + k * STEP_NS + (burst as u64 - 1) * STEP_NS;
            for j in 0..burst as u64 {
                if k + j >= n {
                    break;
                }
                let cap = base_ns + (k + j) * STEP_NS;
                feed(engine, (k + j) as u32, arrive, cap);
            }
            k += burst as u64;
        } else {
            let cap = base_ns + k * STEP_NS;
            feed(engine, k as u32, cap, cap);
            k += 1;
        }
    }
}

fn run_bursty(engine: &mut ReceiverEngine, duration_ms: u64, burst: u32) {
    run_bursty_from(engine, duration_ms, burst, 0)
}

fn target_req(engine: &ReceiverEngine) -> f32 {
    f32::from_bits(engine.shared[0].target_req_bits.load(Ordering::Relaxed))
}

fn jitter_net(engine: &ReceiverEngine) -> f32 {
    f32::from_bits(engine.shared[0].jitter_net_bits.load(Ordering::Relaxed))
}

#[test]
fn adaptive_steady_network_settles_to_floor() {
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(20.0));
    run_bursty(&mut e, 20_000, 0);
    assert!(
        jitter_net(&e) < 1.0,
        "完美节拍应无赤字，实际 {}ms",
        jitter_net(&e)
    );
    let t = target_req(&e);
    assert!(
        (AUTO_MIN_MS..=AUTO_MIN_MS + 1.0).contains(&t),
        "干净网络应降到下限 {AUTO_MIN_MS}ms 附近，实际 {t}"
    );
}

#[test]
fn adaptive_burst_clustering_counts_excursion_once() {
    // 核心回归：每 100ms 把 8 包攒成一批投递，到达间隔会出现
    // 17.5ms 尖峰。正确的量是**赤字峰峰值**—17.5ms（不翻倍）；
    // 旧逐包偏差 |D| 把缺口和补偿都算进去，把它推到 58ms。
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(20.0));
    run_bursty(&mut e, 20_000, 8);
    let j = jitter_net(&e);
    assert!(
        (10.0..=22.0).contains(&j),
        "攒包峰峰值应约 17.5ms（不翻倍），实际 {j}"
    );
    let t = target_req(&e);
    assert!(
        t <= 30.0,
        "目标应 = 17.5+6 ≈ 23.5ms，不得接近上限，实际 {t}"
    );
}

#[test]
fn adaptive_delay_spike_is_counted_as_excursion() {
    // 真延迟尖峰：发送方按时产生，但网络把一段包压了 40ms 才送到，
    // 然后又跟上。这正是缓冲要抗的东西，峰峰值应约 40ms。
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(20.0));
    // 基准段。
    let mut seq = 0u32;
    let mut cap = 1_000_000u64;
    // 基准段要超过预热（5s = 2000 包）。
    for _ in 0..2100 {
        feed(&mut e, seq, cap, cap);
        seq += 1;
        cap += STEP_NS;
    }
    // 尖峰段：到达被拖后 40ms。
    for _ in 0..64 {
        feed(&mut e, seq, cap + 40_000_000, cap);
        seq += 1;
        cap += STEP_NS;
    }
    // 跟上段：恢复同步。
    for _ in 0..64 {
        feed(&mut e, seq, cap, cap);
        seq += 1;
        cap += STEP_NS;
    }
    let j = jitter_net(&e);
    assert!(
        (30.0..=50.0).contains(&j),
        "40ms 延迟尖峰应计为约 40ms 峰峰值，实际 {j}"
    );
    assert!(
        target_req(&e) <= 50.0,
        "目标不得被单次尖峰顶到上限，实际 {}",
        target_req(&e)
    );
}

#[test]
fn adaptive_packet_loss_does_not_inflate_jitter() {
    // 丢包不是抖动：下一包的 capture_ts 也往后跳，相对延迟不变。
    // 丢包由 loss 统计负责，不应抬高水位（否则一丢包就永久加宽延迟）。
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(20.0));
    let mut cap = 1_000_000u64;
    for k in 0..400u32 {
        // 每 10 包丢 3 包。
        if !(k % 10 < 3) {
            feed(&mut e, k, cap, cap);
        }
        cap += STEP_NS;
    }
    let j = jitter_net(&e);
    assert!(j < 2.0, "丢包不应抬高抖动估计，实际 {j}ms");
}

#[test]
fn adaptive_underrun_raises_target_immediately() {
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(20.0));
    run_bursty(&mut e, 3_000, 0);
    let before = target_req(&e);
    e.force_boost_for_test(0);
    run_bursty_from(&mut e, 300, 0, 3_000);
    let after = target_req(&e);
    assert!(
        after > before && after - before <= AUTO_BOOST_MS + 0.5,
        "欠载后应立即抬高（≤{AUTO_BOOST_MS}ms），{before} -> {after}"
    );
}

#[test]
fn adaptive_disabled_keeps_fixed_target() {
    let (mut e, _rt) = ReceiverEngine::new(cfg(40.0));
    run_bursty(&mut e, 5_000, 8);
    assert_eq!(target_req(&e), 0.0, "固定档位不应发生自适应调整");
}

#[test]
fn adaptive_starts_from_configured_target_not_hardcoded_floor() {
    // 自适应会话的起点必须是配置里的目标（用户可能选 40/85），
    // 不是写死的 20ms。写死会把用户的选择在第一 tick 拉下来。
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(85.0));
    run_bursty(&mut e, 1_000, 0);
    assert!(
        (target_req(&e) - 85.0).abs() < 0.01,
        "自适应起点应保持配置的 85ms，实际 {}ms",
        target_req(&e)
    );
}

// ---------- 漂移前馈（速率中位数估计器） ----------

fn drift_ff(engine: &ReceiverEngine) -> f32 {
    f32::from_bits(engine.shared[0].drift_ff_bits.load(Ordering::Relaxed))
}

#[test]
fn drift_ff_tracks_constant_clock_skew() {
    // 源时钟偏慢 200ppm：每包到达比 capture 多走 500ns（2.5ms 的 200ppm）。
    // 前馈应估出 ≈+200ppm（正误差方向 = 需要更大的消耗比率）。
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(20.0));
    let mut arrival = 1_000_000u64;
    let mut capture = 1_000_000u64;
    for k in 0..2200u64 {
        // 预热 5.5s，不出样本。
        feed(&mut e, k as u32, arrival, capture);
        arrival += STEP_NS;
        capture += STEP_NS;
    }
    for k in 2200..10_000u64 {
        feed(&mut e, k as u32, arrival, capture);
        arrival += STEP_NS + 500;
        capture += STEP_NS;
    }
    let ff = drift_ff(&e);
    assert!(
        (180.0..=220.0).contains(&ff),
        "前馈应估计出 ≈+200ppm，实际 {ff}"
    );
}

#[test]
fn drift_ff_robust_to_periodic_stalls() {
    // 每 600ms 一次 60ms 停顿（真机占空比量级）：停顿包的到达间隔
    // 25×d_cap 被包络剔除，正常包照常入环，中位数不受污染。
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(20.0));
    let mut arrival = 1_000_000u64;
    let mut capture = 1_000_000u64;
    for k in 0..2200u64 {
        feed(&mut e, k as u32, arrival, capture);
        arrival += STEP_NS;
        capture += STEP_NS;
    }
    for k in 2200..14_000u64 {
        feed(&mut e, k as u32, arrival, capture);
        if (k - 2200) % 600 == 599 {
            arrival += 60_000_000; // 停顿：本包晚到 60ms
        } else {
            arrival += STEP_NS + 500;
        }
        capture += STEP_NS;
    }
    let ff = drift_ff(&e);
    assert!(
        (170.0..=230.0).contains(&ff),
        "停顿不得污染前馈（应仍 ≈+200ppm），实际 {ff}"
    );
}

#[test]
fn drift_ff_rejects_compressed_arrival_intervals() {
    // 「收即喂」宿主把批量排空的间隔压成微秒级（d_arr ≪ d_cap）：
    // 包络必须剔除全部样本，前馈保持 0、退化为纯 PI——否则压缩间隔
    // 会被当成 -10000ppm 的时钟差把比率打到钳位（Sim 测试曾复现）。
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(20.0));
    let mut arrival = 1_000_000u64;
    let mut capture = 1_000_000u64;
    for k in 0..2200u64 {
        feed(&mut e, k as u32, arrival, capture);
        arrival += STEP_NS;
        capture += STEP_NS;
    }
    for k in 2200..10_000u64 {
        feed(&mut e, k as u32, arrival, capture);
        arrival += 1_000; // 1µs：批量排空形态
        capture += STEP_NS;
    }
    let ff = drift_ff(&e);
    assert_eq!(ff, 0.0, "压缩到达间隔的样本必须被包络剔除，实际 {ff}");
}

#[test]
fn drift_ff_immune_to_wasapi_10ms_bursts() {
    // 真实 Windows WASAPI 10ms loopback 攒包：每 10ms 连发 4 个 2.5ms 包
    // （批内间隔 50µs，批间间隔 9.85ms）。旧逐包中位数会因 [0.1,20]×d_cap
    // 剔除全部批内包、只留批间 +3,000,000ppm 样本，把前馈永久钉死在 +10000ppm。
    for (skew_ppm, tol) in [(0.0f64, 30.0f32), (200.0f64, 40.0f32), (-500.0f64, 50.0f32)] {
        let (mut e, _rt) = ReceiverEngine::new(cfg_auto(20.0));
        let mut seq = 0u32;
        let base = 1_000_000u64;
        // 25s = 2500 个 10ms 批次（含 5s 预热）
        for burst in 0..2500u64 {
            let burst_cap = base + burst * 4 * STEP_NS;
            let burst_arr = base
                + ((burst as f64 * 4.0 * STEP_NS as f64) * (1.0 + skew_ppm * 1e-6)).round() as u64;
            for j in 0..4u64 {
                let cap = burst_cap + j * STEP_NS;
                let arr = burst_arr + j * 50_000; // 批内 50µs 连续到达
                feed(&mut e, seq, arr, cap);
                seq += 1;
            }
        }
        let ff = drift_ff(&e);
        assert!(
            (ff - skew_ppm as f32).abs() <= tol,
            "10ms 攒包下前馈应跟踪真实频偏 {skew_ppm}ppm (±{tol}), 实际 {ff}ppm"
        );
    }
}

#[test]
fn drift_ff_immune_to_wifi_burst_jitter_and_no_false_overruns() {
    // 模拟真机 5GHz Wi-Fi：每 20ms 攒 8 包 + 0..12ms 伪随机抖动（固定种子），
    // 两端 0ppm 时钟差。跑满 25s 端到端（含 ReceiverRt 播放回调）：
    // 前馈不得被攒包顶到 +10000ppm，也不得每秒触发 +960 帧高水位硬回拉。
    let (mut e, mut rt) = ReceiverEngine::new(cfg_auto(20.0));
    let mut out = vec![0.0f32; 240 * 2]; // 5ms Oboe 回调粒度
    let mut rng: u64 = 0x5EED_2026_1226;
    let mut next_u64 = || {
        rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1);
        rng
    };
    let mut seq = 0u32;
    let base = 10_000_000u64;
    let total_ms = 25_000u64;
    let mut next_burst_ms = 0u64;
    let mut cur_jitter_ns = 0u64;
    for t_ms in (0..total_ms).step_by(5) {
        while next_burst_ms * 1_000_000 + cur_jitter_ns <= t_ms * 1_000_000 {
            let burst_cap = base + next_burst_ms * 1_000_000;
            let burst_arr = base + next_burst_ms * 1_000_000 + cur_jitter_ns;
            for j in 0..8u64 {
                let pkt = audio_pkt(1, seq, burst_cap + j * STEP_NS, &[0.1f32; SAMPLES_PER_PKT]);
                e.on_udp_packet_stamped(&pkt, burst_arr + j * 40_000);
                seq += 1;
            }
            next_burst_ms += 20;
            cur_jitter_ns = (next_u64() % 12) * 1_000_000; // 0..11ms 抖动
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if t_ms % 1000 == 0 {
            let _ = e.events();
        }
    }
    let ff = drift_ff(&e);
    let st = e.stats();
    assert_eq!(st.len(), 1);
    assert!(
        ff.abs() < 500.0,
        "Wi-Fi 20ms 攒包+抖动下前馈不得偏置，实际 {ff}ppm"
    );
    assert!(
        st[0].drift_ppm.abs() < 4000.0,
        "稳态 drift 不得顶死 ±10000ppm，实际 {}ppm",
        st[0].drift_ppm
    );
    assert_eq!(
        st[0].overruns, 0,
        "0ppm 时钟差下不得持续触发高水位硬回拉，实际 overruns={}",
        st[0].overruns
    );
}

#[test]
fn underrun_reseeds_ratio_from_feedforward() {
    // 欠载重播种：比率回 1+前馈而不是 1.0——时钟差是流属性，重缓冲
    // 不该丢掉这个知识，否则恢复后 PI 从零追漂移，水位一路下滑容易
    // 二次欠载。前馈为 0 时行为与旧实现一致。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(20.0));
    feed(&mut eng, 0, 1_000_000, 1_000_000);
    let mut out = vec![0.0f32; SEG_FRAMES * 2];
    rt.mix_into(&mut out); // 同步 epoch
    eng.shared[0]
        .drift_ff_bits
        .store(200.0f32.to_bits(), Ordering::Relaxed);
    {
        let s = &mut rt.slots[0];
        s.active = true;
        s.ever_played = true;
        s.ready.clear();
        s.fifo.clear();
    }
    rt.mix_into(&mut out); // ready 空 → 欠载路径
    let s = &rt.slots[0];
    assert!(!s.active, "欠载后应进入重缓冲态");
    let expect = (1.0 + 200.0e-6f64).clamp(RATIO_MIN, RATIO_MAX);
    assert!(
        (s.ratio - expect).abs() < 1e-9,
        "欠载比率应回 1+前馈，实际 {}",
        s.ratio
    );
    assert_eq!(s.drift.integ, 0.0, "积分器仍应重置");
}

// ---------- 发送端 ----------

#[test]
fn stamped_packets_keep_socket_time_not_dequeue_time() {
    // 宿主先把包排进 mpsc，再在一轮里成批交给引擎（见 bridge/host 的 owner 线程）。
    // 若引擎用自己取的时间，这批包的“到达间隔”会被压成微秒级，30ms 的真延迟
    // 尖峰就整段消失。这里就在紧凑循环里喂（等价一次批量排空），走公开入口，
    // 必须仍能看见 30ms。
    let (mut e, _rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let mut seq = 0u32;
    let mut at = 1_000_000u64;
    for _ in 0..2_100 {
        // 预热 5.25s，过后才开始出样本。
        let p = audio_pkt(1, seq, at, &[0.1; SAMPLES_PER_PKT]);
        e.on_udp_packet_stamped(&p, at);
        seq += 1;
        at += STEP_NS;
    }
    for _ in 0..64 {
        let p = audio_pkt(1, seq, at, &[0.1; SAMPLES_PER_PKT]);
        e.on_udp_packet_stamped(&p, at + 30_000_000);
        seq += 1;
        at += STEP_NS;
    }
    for _ in 0..128 {
        let p = audio_pkt(1, seq, at, &[0.1; SAMPLES_PER_PKT]);
        e.on_udp_packet_stamped(&p, at);
        seq += 1;
        at += STEP_NS;
    }
    let j = jitter_net(&e);
    assert!(
        (25.0..=40.0).contains(&j),
        "30ms 到达尖峰应被计入（按传入时间戳而非引擎取时），实际 {j}ms"
    );
}

#[test]
fn sender_splits_120_frame_packets() {
    let mut s = SenderEngine::new(cfg(15.0), 7);
    let pcm: Vec<f32> = (0..2000).map(|i| i as f32 * 0.001).collect(); // 1000 帧
    let ts0 = 1_000_000u64;
    let pkts = s.push_pcm(&pcm, ts0);
    assert_eq!(pkts.len(), 9); // 8×120 + 40
    for (k, p) in pkts.iter().enumerate() {
        let (h, payload) = PacketHeader::decode_packet(p).unwrap();
        assert_eq!(h.stream_id, 7);
        assert_eq!(h.seq, k as u32);
        assert_eq!(h.flags, 0);
        let want = if k < 8 { 120 } else { 40 };
        assert_eq!(h.frames as usize, want);
        assert_eq!(payload.len(), want * 8);
        // 首帧全局编号 = k*120，验证内容与时间戳对位
        let f0 = k * 120;
        let l0 = f32::from_le_bytes(payload[0..4].try_into().unwrap());
        assert_eq!(l0, (f0 * 2) as f32 * 0.001);
        let l1 = f32::from_le_bytes(payload[4..8].try_into().unwrap());
        assert_eq!(l1, (f0 * 2 + 1) as f32 * 0.001);
        assert_eq!(h.capture_ts_ns, ts0 + f0 as u64 * 1_000_000_000 / 48_000);
    }
    // 第二次 push：seq 连续、时间戳推进（240 样本 = 120 帧 = 1 包）
    let pkts2 = s.push_pcm(&pcm[..240], ts0 + 10_000_000);
    assert_eq!(pkts2.len(), 1);
    let (h0, _) = PacketHeader::decode_packet(&pkts2[0]).unwrap();
    assert_eq!(h0.seq, 9);
    assert_eq!(h0.capture_ts_ns, ts0 + 10_000_000);
    assert_eq!(s.stats().sent_packets, 10);
}

#[test]
fn sender_carry_odd_sample() {
    let mut s = SenderEngine::new(cfg(15.0), 1);
    assert!(s.push_pcm(&[0.5], 0).is_empty()); // 落单半帧
    let pkts = s.push_pcm(&[0.25, 0.75, 1.0], 100); // 3 样本 + carry 0.5 → 2 帧
    assert_eq!(pkts.len(), 1);
    let (h, payload) = PacketHeader::decode_packet(&pkts[0]).unwrap();
    assert_eq!(h.frames, 2);
    assert_eq!(f32::from_le_bytes(payload[0..4].try_into().unwrap()), 0.5);
    assert_eq!(f32::from_le_bytes(payload[4..8].try_into().unwrap()), 0.25);
    // 空输入
    assert!(s.push_pcm(&[], 200).is_empty());
}

#[test]
fn sender_probe_injection() {
    let mut s = SenderEngine::new(cfg(15.0), 3);
    s.set_probe_interval(3);
    let pkts = s.push_pcm(&[0.5; 480 * 2], 0); // 4 音频包
    assert_eq!(pkts.len(), 5); // audio audio audio PROBE audio
    let (h3, payload3) = PacketHeader::decode_packet(&pkts[3]).unwrap();
    assert_eq!(h3.seq, 3);
    assert_eq!(h3.flags & FLAG_PROBE, FLAG_PROBE);
    assert_eq!(h3.frames, 1);
    assert_eq!(payload3.len(), 8);
    assert_eq!(f32::from_le_bytes(payload3[0..4].try_into().unwrap()), 1.0);
    assert_eq!(f32::from_le_bytes(payload3[4..8].try_into().unwrap()), 1.0);
    for (k, p) in pkts.iter().enumerate() {
        let (h, _) = PacketHeader::decode_packet(p).unwrap();
        assert_eq!(h.seq, k as u32); // probe 占 seq，序列连续
    }
    let (h4, payload4) = PacketHeader::decode_packet(&pkts[4]).unwrap();
    assert_eq!(h4.flags, 0);
    assert_eq!(payload4.len(), 120 * 8);
    // 关闭后不再注入
    s.set_probe_interval(0);
    let pkts = s.push_pcm(&[0.5; 480 * 2], 0);
    assert_eq!(pkts.len(), 4);
    assert!(
        pkts.iter()
            .all(|p| PacketHeader::decode_packet(p).unwrap().0.flags == 0)
    );
}

#[test]
fn sender_rtt_and_level() {
    let mut s = SenderEngine::new(cfg(15.0), 5);
    s.push_pcm(&[0.25; 480 * 2], 0);
    let st = s.stats();
    assert!((st.level_dbfs - (20.0 * 0.25f32.log10())).abs() < 0.01);
    assert_eq!(st.stream_id, 5);
    s.on_pong(1_000_000_000, 1_000_000_000 + 15_000_000);
    assert!((s.stats().rtt_ms - 15.0).abs() < 1e-4);
    s.on_pong(2_000_000_000, 2_000_000_000 + 25_000_000);
    assert!((s.stats().rtt_ms - 17.5).abs() < 1e-4); // EWMA α=0.25
    s.on_pong(3_000_000_000, 2_999_999_999); // 倒退样本忽略
    assert!((s.stats().rtt_ms - 17.5).abs() < 1e-4);
}

// ---------- 接收端：解析容错 ----------

#[test]
fn receiver_rejects_garbage_packets() {
    let mut sim = Sim::new(15.0);
    sim.eng.on_udp_packet(&[]);
    sim.eng.on_udp_packet(&[0u8; 8]);
    sim.eng.on_udp_packet(&[0xFF; 40]);
    let good = audio_pkt(1, 0, 0, &[0.1; 240]);
    sim.eng.on_udp_packet(&good);
    assert_eq!(sim.eng.stats().len(), 1);
    // 各式坏包
    let mut b = good.clone();
    b[0] = 0;
    sim.eng.on_udp_packet(&b);
    let mut b = good.clone();
    b[2] = 9;
    sim.eng.on_udp_packet(&b);
    let mut b = good.clone();
    b[22] = 1;
    sim.eng.on_udp_packet(&b);
    sim.eng.on_udp_packet(&good[..HEADER_LEN + 10]);
    sim.eng.on_udp_packet(&good[..HEADER_LEN - 1]);
    let zero_frames = audio_pkt(1, 1, 0, &[]);
    sim.eng.on_udp_packet(&zero_frames[..HEADER_LEN]);
    let (h, _) = PacketHeader::decode_packet(&good).unwrap();
    let mut over = good.clone();
    over[20] = (MAX_FRAMES_PER_PACKET + 1) as u8; // frames=121
    let _ = h;
    sim.eng.on_udp_packet(&over);
    assert_eq!(
        PacketHeader::decode_packet(&over),
        Err(PacketError::BadFrameCount)
    );
    // 坏包不改变状态：仍 1 源、事件仍只有 1 次 joined
    assert_eq!(sim.eng.stats().len(), 1);
    let ev = sim.eng.events();
    assert_eq!(ev.len(), 1);
    assert!(matches!(
        ev[0],
        EngineEvent::SourceJoined { stream_id: 1, .. }
    ));
}

// ---------- 接收端：仿真骨架 ----------

struct XorShift(u64);
impl XorShift {
    fn new(seed: u64) -> Self {
        Self(seed.max(1))
    }
    fn next_u(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }
    fn f64(&mut self) -> f64 {
        (self.next_u() >> 11) as f64 / (1u64 << 53) as f64
    }
}

/// 合成发送端：每步产 480 帧（含漂移）、切 120 帧包；
/// 固定种子丢包 + 相邻交换乱序（确定性复现）。
pub(crate) struct Feed {
    stream_id: u32,
    level: f32,
    drift_ppm: f64,
    drop_rate: f64,
    swap_rate: f64,
    rng: XorShift,
    seq: u32,
    frames_emitted: u64,
    frac: f64,
    held: Option<Vec<u8>>,
}

impl Feed {
    fn new(stream_id: u32, level: f32) -> Self {
        Self {
            stream_id,
            level,
            drift_ppm: 0.0,
            drop_rate: 0.0,
            swap_rate: 0.0,
            rng: XorShift::new(0x9E3779B97F4A7C15 ^ stream_id as u64),
            seq: 0,
            frames_emitted: 0,
            frac: 0.0,
            held: None,
        }
    }

    fn step(&mut self, eng: &mut ReceiverEngine) {
        self.frac += 480.0 * (1.0 + self.drift_ppm * 1e-6);
        while self.frac >= 120.0 {
            self.frac -= 120.0;
            let samples = [self.level; SAMPLES_PER_PKT];
            // 虚拟时钟：到达 = 采集时刻（零网络延迟的理想链路）。此前走
            // on_udp_packet 用真实单调钟打到达戳，套件并行满负载时调度突发
            // 会直接进前馈估计器的逐包速率（中位数被成批延迟包推偏），收敛
            // 断言负载敏感——违反"测试不依赖真实时钟"纪律。
            let ts = (self.frames_emitted as f64 * 1e9 / 48000.0) as u64;
            let pkt = audio_pkt(self.stream_id, self.seq, ts, &samples);
            self.seq = self.seq.wrapping_add(1);
            self.frames_emitted += 120;
            if self.rng.f64() < self.drop_rate {
                continue;
            }
            if let Some(prev) = self.held.take() {
                eng.on_udp_packet_stamped(&prev, ts);
            }
            if self.rng.f64() < self.swap_rate {
                self.held = Some(pkt);
            } else {
                eng.on_udp_packet_stamped(&pkt, ts);
            }
        }
    }

    fn flush(&mut self, eng: &mut ReceiverEngine) {
        if let Some(p) = self.held.take() {
            let ts = (self.frames_emitted as f64 * 1e9 / 48000.0) as u64;
            eng.on_udp_packet_stamped(&p, ts);
        }
    }
}

struct Sim {
    eng: ReceiverEngine,
    rt: ReceiverRt,
    out: Vec<f32>,
}

impl Sim {
    fn new(target_ms: f32) -> Self {
        let (eng, rt) = ReceiverEngine::new(cfg(target_ms));
        Self {
            eng,
            rt,
            out: vec![0.0; SEG_FRAMES * 2],
        }
    }

    fn mix(&mut self) -> &[f32] {
        for v in self.out.iter_mut() {
            *v = 0.0;
        }
        self.rt.mix_into(&mut self.out);
        &self.out
    }

    fn steps(&mut self, n: usize) {
        for _ in 0..n {
            self.mix();
        }
    }
}

// ---------- 接收端：水位收敛 / 漂移补偿 ----------

#[test]
fn receiver_level_converges_clean() {
    let mut sim = Sim::new(15.0);
    let mut feed = Feed::new(1, 0.25);
    let mut tail_buffered = 0.0f32;
    let mut tail_amp = 0.0f64;
    let mut tail_n = 0usize;
    // PI 慢极点 ~4s：预留 20s 仿真，取最后 5s 为稳态窗。
    for step in 0..2000 {
        feed.step(&mut sim.eng);
        let out = sim.mix();
        let amp = out.iter().map(|v| v.abs() as f64).sum::<f64>() / out.len() as f64;
        if step >= 1500 {
            let st = &sim.eng.stats()[0];
            tail_buffered += st.buffered_ms;
            tail_amp += amp;
            tail_n += 1;
        }
    }
    feed.flush(&mut sim.eng);
    let st = &sim.eng.stats()[0];
    assert_eq!(st.underruns, 0, "无丢包稳态不应欠载");
    assert_eq!(st.overruns, 0);
    assert_eq!(st.loss_pct, 0.0);
    assert!(
        (tail_buffered / tail_n as f32 - 15.0).abs() < 4.0,
        "水位应收敛到目标 15ms ±4，实际 {}",
        tail_buffered / tail_n as f32
    );
    assert!(
        (tail_amp / tail_n as f64 - 0.25).abs() < 2e-3,
        "恒定输入混音幅度应≈0.25，实际 {}",
        tail_amp / tail_n as f64
    );
    assert!(
        st.drift_ppm.abs() < 60.0,
        "无漂移输入 ratio 应≈1，实际 {}",
        st.drift_ppm
    );
}

#[test]
fn receiver_drift_compensation_converges() {
    // 源时钟快 100ppm：补偿机制 = 比率微调 + 120 帧包量化锯齿（每 ~3.5s 攒出
    // 一个多包再被 PI 吃回），瞬时 drift_ppm 摆幅大，故断言尾窗采样的均值。
    let mut sim = Sim::new(15.0);
    let mut feed = Feed::new(1, 0.25);
    feed.drift_ppm = 100.0;
    let mut drift_sum = 0.0f64;
    let mut drift_n = 0usize;
    for step in 0..4000 {
        feed.step(&mut sim.eng);
        sim.mix();
        if step >= 2000 && step % 10 == 0 {
            drift_sum += sim.eng.stats()[0].drift_ppm as f64;
            drift_n += 1;
        }
    }
    feed.flush(&mut sim.eng);
    let st = &sim.eng.stats()[0];
    assert_eq!(st.underruns, 0);
    // 源快 100ppm：平均比率 r ≈ 1/(1+100ppm) → 平均 drift ≈ −100ppm
    let drift_mean = drift_sum / drift_n as f64;
    assert!(
        (-170.0..=-40.0).contains(&drift_mean),
        "漂移补偿均值应≈-100ppm，实际 {drift_mean}",
    );
    assert!(
        (5.0..=25.0).contains(&st.buffered_ms),
        "水位应被约束在目标附近而不发散，实际 {}",
        st.buffered_ms
    );
}

#[test]
fn receiver_tracks_fast_clock_beyond_old_clamp() {
    // 真机现场：Android 采集时钟比 Windows 播放快约 0.3–0.5%。旧 ±2000ppm
    // 钳位下缓冲钉在容量上限（buf 109ms、overruns 9840、drift 顶到 -2000）。
    // ±1% 钳位后应跟踪到 -5000ppm 附近，水位回到目标附近，溢出有界。
    let mut sim = Sim::new(40.0);
    let mut feed = Feed::new(1, 0.25);
    feed.drift_ppm = 5000.0; // 源快 0.5%
    let mut drift_sum = 0.0f64;
    let mut buf_sum = 0.0f32;
    let mut n = 0usize;
    for step in 0..4000 {
        feed.step(&mut sim.eng);
        sim.mix();
        if step >= 2500 && step % 10 == 0 {
            let st = &sim.eng.stats()[0];
            drift_sum += st.drift_ppm as f64;
            buf_sum += st.buffered_ms;
            n += 1;
        }
    }
    feed.flush(&mut sim.eng);
    let st = &sim.eng.stats()[0];
    let drift_mean = drift_sum / n as f64;
    let buf_mean = buf_sum / n as f32;
    assert!(
        (-6000.0..=-4000.0).contains(&drift_mean),
        "漂移应跟踪源快 5000ppm，实际 {drift_mean}"
    );
    assert!(
        (20.0..=60.0).contains(&buf_mean),
        "水位应被拉回目标附近，实际均值 {buf_mean}"
    );
    assert!(st.overruns < 1000, "稳态溢出应有界，实际 {}", st.overruns);
}

#[test]
fn receiver_burst_after_stall_keeps_latency_at_target() {
    // 现场复现（2026-10-28）：链路停顿 ~240ms 后，积压的旧包在几毫秒内
    // 涌入。修复前它们全部进 FIFO → 延迟涨到容量上限并大量溢出；
    // 修复后从队首裁掉旧数据，只保留目标水位并保留最新（直播沿）。
    let mut sim = Sim::new(40.0);
    let mut feed = Feed::new(1, 0.25);
    // 2s 稳态。
    for _ in 0..200 {
        feed.step(&mut sim.eng);
        sim.mix();
    }
    let before = sim.eng.stats()[0].buffered_ms;
    assert!(
        (20.0..=60.0).contains(&before),
        "稳态水位应在目标附近，实际 {before}"
    );

    // 停顿 24 步 = 240ms：只混音不喂包 → 欠载。
    for _ in 0..24 {
        sim.mix();
    }
    // 恢复：24 步的音频（240ms）在没有任何混音的情况下瞬间涌入。
    for _ in 0..24 {
        feed.step(&mut sim.eng);
    }
    let overruns_before_recovery = sim.eng.stats()[0].overruns;
    sim.mix();
    let st = &sim.eng.stats()[0];
    assert!(
        st.buffered_ms <= 95.0,
        "突发后水位必须被裁回目标附近，实际 {} ms",
        st.buffered_ms
    );
    assert!(
        st.overruns > overruns_before_recovery,
        "突发裁剪必须计入 overruns（可观测、可诊断）"
    );

    // 恢复正常节奏 4s：水位回到目标附近，仍能出声。
    for _ in 0..400 {
        feed.step(&mut sim.eng);
        sim.mix();
    }
    let st = &sim.eng.stats()[0];
    assert!(
        (20.0..=70.0).contains(&st.buffered_ms),
        "恢复后水位应回到目标附近，实际 {} ms",
        st.buffered_ms
    );
}

#[test]
fn receiver_late_start_playback_keeps_newest_audio() {
    // 启动毛刺复现（现场 21:12）：播放回调晚启动 ~700ms，UDP 环里堆满包，
    // 第一次 mix 一次性灌入。正确行为 = 裁到目标水位，且**保留最新音频**
    // （队尾），不能保留最旧的（否则内容跳变、听感丢一大段）。
    let mut sim = Sim::new(40.0);
    let mut feed = Feed::new(1, 0.25);
    // 无混音地喂 ~700ms（280 步 × 2.5ms）。
    for _ in 0..280 {
        feed.step(&mut sim.eng);
    }
    sim.mix();
    let st = &sim.eng.stats()[0];
    assert!(
        st.buffered_ms <= 95.0,
        "晚启动首帧后水位必须被裁到目标附近，实际 {} ms",
        st.buffered_ms
    );
    // 队列里应保存“较新”的音频：首帧输出的样本应来自后段而非最老的包。
    // Feed 的所有样本同值，故此处只断言系统可继续稳定播放。
    for _ in 0..400 {
        feed.step(&mut sim.eng);
        sim.mix();
    }
    let st = &sim.eng.stats()[0];
    assert!(
        (20.0..=70.0).contains(&st.buffered_ms),
        "恢复后水位应回到目标附近，实际 {} ms",
        st.buffered_ms
    );
}

#[test]
fn receiver_late_start_is_reported_as_preroll_not_overflow() {
    // 启动那一次积压是**预缓冲回收**，不是抖动缓冲溢出，也不是网络丢包：
    // 播放设备打开要几百毫秒，这段音频在开始播放时已经过期，本来就不该播。
    // 现场症状是每次启动都显示"溢出 758ms + 丢包" → 健康启动被显示成故障。
    let mut sim = Sim::new(40.0);
    let mut feed = Feed::new(1, 0.25);
    for _ in 0..280 {
        feed.step(&mut sim.eng);
    }
    sim.mix();
    let st = &sim.eng.stats()[0];
    assert_eq!(st.overruns, 0, "启动预缓冲回收不得计入溢出");
    assert_eq!(st.loss_pct, 0.0, "启动预缓冲回收不得计入丢包率");
    let preroll = sim.rt.slots[0].preroll_discards + sim.eng.slots[0].preroll_dropped;
    assert!(
        preroll > 0,
        "启动积压必须被回收（否则水位会停在容量上限），preroll={preroll}"
    );

    // 播放开始之后的突发仍然如实计入溢出：口径没有被放宽。
    for _ in 0..200 {
        feed.step(&mut sim.eng);
        sim.mix();
    }
    for _ in 0..24 {
        sim.mix();
    }
    for _ in 0..24 {
        feed.step(&mut sim.eng);
    }
    let before = sim.eng.stats()[0].overruns;
    sim.mix();
    assert!(
        sim.eng.stats()[0].overruns > before,
        "播放中的突发裁剪必须继续计入 overruns"
    );
}

#[test]
fn receiver_survives_loss_jitter_reorder() {
    // 0.05% 随机丢包 + 3% 相邻乱序（固定种子）。扰动造成的最大交付停滞
    // （乱序窗 4 包 + 偶发换位链 ≈ 12.5ms，(窗+1)×2.5ms）远小于 40ms
    // （wifi 档）目标：断言零欠载、水位收敛、丢包统计≈注入值。
    let mut sim = Sim::new(40.0);
    let mut feed = Feed::new(1, 0.25);
    feed.drop_rate = 0.0005;
    feed.swap_rate = 0.03;
    let mut tail_buffered = 0.0f32;
    let mut tail_n = 0usize;
    for step in 0..2000 {
        feed.step(&mut sim.eng);
        sim.mix();
        if step >= 1500 {
            tail_buffered += sim.eng.stats()[0].buffered_ms;
            tail_n += 1;
        }
    }
    feed.flush(&mut sim.eng);
    let st = &sim.eng.stats()[0];
    assert_eq!(st.underruns, 0, "40ms 目标下小丢包+小乱序不应欠载");
    assert_eq!(st.overruns, 0);
    // 每个未补齐的洞造成 (窗+1)×2.5ms 交付停滞；±2000ppm 钳位下回填速度只有
    // ~1ms/s（契约上限），故持续损伤下水位在目标下方锯齿，断言"有界不发散"。
    assert!(
        ((20.0..=52.0).contains(&(tail_buffered / tail_n as f32))),
        "水位应被约束在目标附近（20..52ms），实际 {}",
        tail_buffered / tail_n as f32
    );
    assert!(
        (0.0..1.0).contains(&st.loss_pct),
        "丢包率应≈注入的 0.05%，实际 {}",
        st.loss_pct
    );
}

#[test]
fn receiver_burst_loss_causes_single_underrun_and_recovers() {
    // 确定性连续丢 10 包（25ms > 15ms 目标）→ 恰一次欠载，随后恢复。
    let mut sim = Sim::new(15.0);
    let mut seq = 0u32;
    let mut tail_buffered = 0.0f32;
    let mut tail_n = 0usize;
    for step in 0..600 {
        for _ in 0..4 {
            let lost = (100..110).contains(&seq);
            if !lost {
                let samples = [0.25; SAMPLES_PER_PKT];
                sim.eng
                    .on_udp_packet(&audio_pkt(1, seq, seq as u64 * 2_500_000, &samples));
            }
            seq += 1;
        }
        sim.mix();
        if step >= 400 {
            let st = &sim.eng.stats()[0];
            tail_buffered += st.buffered_ms;
            tail_n += 1;
        }
    }
    let underrun_seen = sim.eng.stats()[0].underruns;
    assert_eq!(
        underrun_seen, 1,
        "25ms 突发丢包应恰好一次欠载，实际 {underrun_seen}"
    );
    let st = &sim.eng.stats()[0];
    assert!(
        st.loss_pct > 0.0 && st.loss_pct < 2.0,
        "丢包应只计缺口 10 包，实际 {}",
        st.loss_pct
    );
    assert!(
        (tail_buffered / tail_n as f32 - 15.0).abs() < 6.0,
        "突发丢包后水位应恢复到目标，实际 {}",
        tail_buffered / tail_n as f32
    );
}

// ---------- 接收端：混音增益 / 静音 ----------

#[test]
fn receiver_gain_and_mute() {
    let mut sim = Sim::new(15.0);
    let mut a = Feed::new(1, 0.25);
    let mut b = Feed::new(2, 0.5);
    let mean = |out: &[f32]| out.iter().map(|v| v.abs() as f64).sum::<f64>() / out.len() as f64;
    // 各阶段都必须在持续供包的 mix 里测量；停供后的额外 mix 会自然欠载。
    let mut amp = 0.0f64;
    for _ in 0..300 {
        a.step(&mut sim.eng);
        b.step(&mut sim.eng);
        amp = mean(sim.mix());
    }
    assert!((amp - 0.75).abs() < 0.03, "0dB 基线应 0.25+0.5，实际 {amp}");
    // 源已加入后再调增益（加入前调用会被忽略，见 receiver_gain_applies_to_unknown…）
    sim.eng.set_source_gain(2, 6.0206); // ×2.0
    for _ in 0..101 {
        a.step(&mut sim.eng);
        b.step(&mut sim.eng);
        amp = mean(sim.mix());
    }
    assert!(
        (amp - 1.25).abs() < 0.03,
        "0.25 + 0.5×2.0 应≈1.25，实际 {amp}"
    );
    sim.eng.set_source_mute(2, true);
    for _ in 0..101 {
        a.step(&mut sim.eng);
        b.step(&mut sim.eng);
        amp = mean(sim.mix());
    }
    assert!((amp - 0.25).abs() < 0.01, "静音后应只剩 A，实际 {amp}");
    let st = &sim.eng.stats()[1];
    assert!(st.muted);
    // 静音时电平表仍测 pre-gain 信号
    assert!(
        (st.level_dbfs - (20.0 * 0.5f32.log10())).abs() < 1.5,
        "muted 电平表应仍显示 -6dB，实际 {}",
        st.level_dbfs
    );
    sim.eng.set_source_mute(2, false);
    sim.eng.set_source_gain(2, 0.0);
    for _ in 0..101 {
        a.step(&mut sim.eng);
        b.step(&mut sim.eng);
        amp = mean(sim.mix());
    }
    assert!(
        (amp - 0.75).abs() < 0.02,
        "恢复 0dB 后应 0.25+0.5，实际 {amp}"
    );
    let st = &sim.eng.stats()[1];
    assert_eq!(st.gain_db, 0.0);
}

/// 宿主"宽限期挂起"必须与**用户静音**分开：挂起只静音输出，不改变
/// `stats().muted`——否则断线重连会让接收端卡片上的静音按钮自己变红
/// （2026-11-08 现场反馈：连上后设备卡片的静音按钮自动静音）。
#[test]
fn suspended_source_is_silent_but_not_reported_as_muted() {
    let mut sim = Sim::new(15.0);
    let mut a = Feed::new(1, 0.25);
    let mut b = Feed::new(2, 0.5);
    let mean = |out: &[f32]| out.iter().map(|v| v.abs() as f64).sum::<f64>() / out.len() as f64;
    let mut amp = 0.0f64;
    for _ in 0..300 {
        a.step(&mut sim.eng);
        b.step(&mut sim.eng);
        amp = mean(sim.mix());
    }
    assert!((amp - 0.75).abs() < 0.03, "基线应 0.25+0.5，实际 {amp}");

    // 1) 宿主挂起（等价于 SourceLeft 的宽限期）→ 只剩 A 出声
    sim.eng.set_source_suspended(2, true);
    for _ in 0..101 {
        a.step(&mut sim.eng);
        b.step(&mut sim.eng);
        amp = mean(sim.mix());
    }
    assert!((amp - 0.25).abs() < 0.01, "挂起后应只剩 A，实际 {amp}");
    assert!(
        !sim.eng.stats()[1].muted,
        "挂起不得体现在对外 muted 上（否则界面按钮会自己变红）"
    );

    // 2) 解除挂起 → 恢复出声
    sim.eng.set_source_suspended(2, false);
    for _ in 0..101 {
        a.step(&mut sim.eng);
        b.step(&mut sim.eng);
        amp = mean(sim.mix());
    }
    assert!((amp - 0.75).abs() < 0.03, "解除挂起后应恢复，实际 {amp}");

    // 3) 用户静音与挂起互不干扰
    sim.eng.set_source_mute(2, true);
    sim.eng.set_source_suspended(2, true);
    sim.eng.set_source_suspended(2, false);
    for _ in 0..101 {
        a.step(&mut sim.eng);
        b.step(&mut sim.eng);
        amp = mean(sim.mix());
    }
    assert!((amp - 0.25).abs() < 0.01, "用户静音应仍然生效，实际 {amp}");
    assert!(sim.eng.stats()[1].muted, "用户静音必须保留");

    // 4) release_source 释放槽位（SourceExpired 用）
    sim.eng.release_source(2);
    assert!(
        sim.eng.stats().iter().all(|s| s.stream_id != 2),
        "释放后该源不应再出现在 stats 里"
    );
}

/// 显式 release 必须立刻掐掉 RT 侧残留音频：宿主正常序是 suspend→5s→release，
/// 但 API 层面"release 之后旧流还出声"是隐患（残缓冲最多一个目标水位的音频）。
#[test]
fn release_source_silences_residual_buffer_immediately() {
    let mut sim = Sim::new(15.0);
    let mut a = Feed::new(1, 0.5);
    let mean = |out: &[f32]| out.iter().map(|v| v.abs() as f64).sum::<f64>() / out.len() as f64;
    let mut amp = 0.0f64;
    for _ in 0..300 {
        a.step(&mut sim.eng);
        amp = mean(sim.mix());
    }
    assert!(amp > 0.3, "基线应有声，实际 {amp}");

    sim.eng.release_source(1);
    // suspended 走 GAIN_SMOOTH 去爆音斜率（每帧 ×(1-0.002)），与用户静音
    // 同语义，不是硬切：第 1 段末 gain_smooth≈0.38（段均值 ~0.60×满幅），
    // 之后指数归零。断言三段式：已开始衰减 → 迅速衰减 → 有限步归零。
    amp = mean(sim.mix());
    assert!(amp < 0.45, "release 后第 1 段必须已在衰减，实际 {amp}");
    for _ in 0..4 {
        amp = mean(sim.mix());
    }
    assert!(amp < 0.05, "release 后应迅速衰减，实际 {amp}");
    for _ in 0..40 {
        amp = mean(sim.mix());
    }
    assert!(amp < 1e-6, "release 后残留缓冲必须归零，实际 {amp}");
}

/// capture_ts_ns 直接来自网络包（内容不可信）：u64::MAX 附近的值不得让
/// observe_network_at 的"时钟重置"判定做裸加法溢出（debug panic / release 回绕）。
#[test]
fn capture_ts_near_u64_max_does_not_overflow() {
    let (mut eng, _rt) = ReceiverEngine::new(cfg(15.0));
    let huge = u64::MAX;
    // 首包建立基准（prev_capture = u64::MAX）。
    let pkt = audio_pkt(1, 0, huge, &[0.1f32; SAMPLES_PER_PKT]);
    let (h, _) = PacketHeader::decode_packet(&pkt).unwrap();
    let slot = eng.slot_for(h.stream_id).expect("slot");
    eng.observe_network_at(slot, &h, 0);
    // 第二包 capture 不前进 → 走"时钟重置/乱序"判定分支：旧实现在这里做
    // `h.capture_ts_ns + 1e9` 裸加法，debug 构建必溢出 panic。
    let pkt = audio_pkt(1, 1, huge, &[0.1f32; SAMPLES_PER_PKT]);
    let (h, _) = PacketHeader::decode_packet(&pkt).unwrap();
    eng.observe_network_at(slot, &h, 2_500_000);
}

/// PI 输出必须落在 rubato 的倒数域 [1/1.01, 1.01] 内：钳位下限若是 0.99，
/// set_resample_ratio 会被 rubato 拒绝、比率冻结在旧值（曾实测）。
#[test]
fn drift_ratio_stays_within_rubato_domain() {
    let mut c = DriftCtrl::new();
    // 误差远超积分门限：积分冻结，纯 P 项打满钳位。
    let lo = c.update(-10_000.0, 1.0, 0.0);
    let hi = c.update(10_000.0, 1.0, 0.0);
    assert_eq!(lo, RATIO_MIN, "深负误差应打到倒数域下限");
    assert_eq!(hi, RATIO_MAX, "深正误差应打到上限");
    // 边界值必须被 rubato 接受（>=/<= 语义）。
    let mut r = build_resampler();
    r.set_resample_ratio(RATIO_MIN, false)
        .expect("RATIO_MIN 必须在 rubato 允许域内");
    r.set_resample_ratio(RATIO_MAX, false)
        .expect("RATIO_MAX 必须在 rubato 允许域内");
}

#[test]
fn receiver_gain_applies_to_unknown_source_is_ignored() {
    let mut sim = Sim::new(15.0);
    sim.eng.set_source_gain(99, -60.0); // 未加入：忽略不 panic
    sim.eng.set_source_mute(99, true);
    assert!(sim.eng.stats().is_empty());
}

// ---------- 接收端：欠载保持+淡出 ----------

#[test]
fn receiver_underrun_hold_then_linear_fade() {
    let mut sim = Sim::new(15.0);
    let mut eng = sim.eng;
    let mut rt = sim.rt;
    // 恰好 25ms 音频（10 包），随后断流。
    // 时间线：~10ms 淡入（激活包络）→ ~5ms 平台 → 保持 + ≤10ms 线性淡出 → 静音。
    for seq in 0..10u32 {
        eng.on_udp_packet(&audio_pkt(
            1,
            seq,
            seq as u64 * 2_500_000,
            &[0.25; SAMPLES_PER_PKT],
        ));
    }
    let mut flat: Vec<f32> = Vec::new();
    for _ in 0..12 {
        for v in sim.out.iter_mut() {
            *v = 0.0;
        }
        rt.mix_into(&mut sim.out);
        flat.extend_from_slice(&sim.out);
    }
    let plateau = 0.25f32;
    let at_plateau = |v: f32| (v - plateau).abs() < 2e-3;
    // 淡入完成点 = 第一个到达平台的帧
    let ramp_end = (0..flat.len() / 2)
        .find(|&i| at_plateau(flat[i * 2]))
        .expect("应有淡入到平台的过程");
    // 淡出开始点 = 平台之后第一个显著低于平台的帧
    let fade_start = (ramp_end..flat.len() / 2)
        .find(|&i| !at_plateau(flat[i * 2]))
        .expect("断流后应进入淡出");
    // 平台期（保持上一帧电平）
    for i in ramp_end..fade_start {
        let v = flat[i * 2];
        assert!(at_plateau(v), "淡出前应保持电平，帧 {i} 实际 {v}");
    }
    // 线性衰减：斜率 ≈ −plateau/480（10ms 到零）。淡出起点与阈值判定有 ≤1 帧的
    // 对齐误差，故用逐帧斜率而非绝对位置断言。
    let mut zero_at = None;
    let mut prev = flat[fade_start * 2];
    for (k, i) in (fade_start + 1..flat.len() / 2).enumerate() {
        let v = flat[i * 2];
        if v <= 0.0 {
            zero_at = Some((i, k));
            break;
        }
        let slope = prev - v;
        let want = plateau / FADE_FRAMES as f32;
        assert!(
            (slope - want).abs() < want * 0.25,
            "淡出应为线性：帧 {i} 斜率 {slope} 期望 {want}"
        );
        prev = v;
    }
    let (zi, zk) = zero_at.expect("淡出必须到零");
    assert!(
        zk <= FADE_FRAMES + 2,
        "淡出时长应 ≤10ms(480 帧)，实际 {zk} 帧后归零于 {zi}"
    );
    // 归零后保持静音
    for i in zi..flat.len() / 2 {
        assert_eq!(flat[i * 2], 0.0, "淡出后必须静音");
        assert_eq!(flat[i * 2 + 1], 0.0);
    }
    let st = &eng.stats()[0];
    assert_eq!(st.underruns, 1);
    // 欠载保持不清空调用方缓冲：预填哨兵后混音静音段
    let mut out = vec![0.5f32; 960];
    rt.mix_into(&mut out);
    assert!(out.iter().all(|v| *v == 0.5), "静音段绝不能改写 out");
    let ev = eng.events();
    assert!(
        ev.iter().any(|e| matches!(
            e,
            EngineEvent::UnderrunBurst {
                stream_id: 1,
                count: 1
            }
        )),
        "应上报 UnderrunBurst(1)，实际 {ev:?}"
    );
}

// ---------- 接收端：溢出丢最老 ----------

#[test]
fn receiver_overflow_drops_oldest_and_counts() {
    let mut sim = Sim::new(15.0);
    // 先让它真正播起来：预缓冲到位之前回收的积压属于"启动预缓冲"，
    // 不计入 overruns（见 receiver_late_start_is_reported_as_preroll_not_overflow）。
    for seq in 0..10u32 {
        sim.eng.on_udp_packet(&audio_pkt(
            1,
            seq,
            seq as u64 * 2_500_000,
            &[0.1; SAMPLES_PER_PKT],
        ));
    }
    sim.mix();
    assert!(
        sim.rt.slots[0].ever_played,
        "预置包应让源进入播放态（后续溢出才是真溢出）"
    );

    // 播放中不混音，再灌 0.5s（24000 帧）→ 远超 ~90ms 源缓冲容量。
    for seq in 10..210u32 {
        sim.eng.on_udp_packet(&audio_pkt(
            1,
            seq,
            seq as u64 * 2_500_000,
            &[0.1; SAMPLES_PER_PKT],
        ));
    }
    // 一次 mix 把环排进源缓冲：溢出在排入时发生（丢最老）
    sim.mix();
    let st = &sim.eng.stats()[0];
    assert!(
        st.overruns > 10_000,
        "播放中的溢出应大量丢最老帧并计数，实际 {}",
        st.overruns
    );
    assert_eq!(
        sim.rt.slots[0].preroll_discards, 0,
        "已经开始播放后不得再记预缓冲回收"
    );
    // 继续混音后水位不超过容量
    sim.steps(10);
    let st = &sim.eng.stats()[0];
    assert!(
        st.buffered_ms <= 92.0,
        "溢出后水位应被钳在容量内，实际 {}",
        st.buffered_ms
    );
}

// ---------- 接收端：乱序精确恢复 / 跳号统计 ----------

#[test]
fn receiver_adjacent_reorder_fully_recovered() {
    let mut sim = Sim::new(40.0);
    let s = [0.2f32; SAMPLES_PER_PKT];
    sim.eng.on_udp_packet(&audio_pkt(1, 0, 0, &s));
    sim.eng.on_udp_packet(&audio_pkt(1, 2, 2_500_000, &s)); // 乱序先到
    sim.eng.on_udp_packet(&audio_pkt(1, 1, 1_250_000, &s)); // 补齐
    sim.eng.on_udp_packet(&audio_pkt(1, 4, 5_000_000, &s));
    sim.eng.on_udp_packet(&audio_pkt(1, 3, 3_750_000, &s));
    sim.mix();
    let st = &sim.eng.stats()[0];
    assert_eq!(st.loss_pct, 0.0, "窗内乱序应完全恢复不计丢包");
    // 12.5ms − 重采样器固有时延（sinc_len/2 = 32 帧 ≈ 0.67ms，滞留其内部缓冲）
    assert!(
        (st.buffered_ms - 12.5).abs() < 1.2,
        "5 包全部按序入缓冲（扣除重采样时延），实际 {}",
        st.buffered_ms
    );
}

#[test]
fn receiver_seq_jump_counts_loss_and_late() {
    let mut sim = Sim::new(40.0);
    let s = [0.2f32; SAMPLES_PER_PKT];
    sim.eng.on_udp_packet(&audio_pkt(1, 0, 0, &s));
    sim.eng.on_udp_packet(&audio_pkt(1, 100, 0, &s)); // 跳号：丢 1..99
    sim.eng.on_udp_packet(&audio_pkt(1, 50, 0, &s)); // 迟到：late 不计丢
    sim.mix();
    let st = &sim.eng.stats()[0];
    assert!(
        (st.loss_pct - 99.0 / 101.0 * 100.0).abs() < 0.5,
        "跳号丢包应计 99/101，实际 {}",
        st.loss_pct
    );
    // 再来 99（迟到→late 不计丢）、101（按序）
    sim.eng.on_udp_packet(&audio_pkt(1, 99, 0, &s));
    sim.eng.on_udp_packet(&audio_pkt(1, 101, 0, &s));
    sim.mix();
    let st = &sim.eng.stats()[0];
    // delivered=3（seq 0/100/101）+ lost=99 → 99/102
    assert!(
        (st.loss_pct - 99.0 / 102.0 * 100.0).abs() < 0.5,
        "迟到包不计丢包：99/102，实际 {}",
        st.loss_pct
    );
}

// ---------- 接收端：事件 / 生命周期 ----------

#[test]
fn receiver_source_left_after_grace_then_rejoin() {
    let mut sim = Sim::new(15.0);
    for seq in 0..10u32 {
        sim.eng.on_udp_packet(&audio_pkt(
            1,
            seq,
            seq as u64 * 2_500_000,
            &[0.1; SAMPLES_PER_PKT],
        ));
    }
    sim.steps(700); // 7s > 5s 宽限
    let ev = sim.eng.events();
    assert!(
        ev.iter()
            .any(|e| matches!(e, EngineEvent::SourceLeft { stream_id: 1 })),
        "静默超宽限应发 SourceLeft，实际 {ev:?}"
    );
    assert!(sim.eng.stats().is_empty(), "槽位应已释放");
    // 新流可复用槽位
    sim.eng
        .on_udp_packet(&audio_pkt(2, 0, 0, &[0.3; SAMPLES_PER_PKT]));
    let ev = sim.eng.events();
    assert!(
        ev.iter()
            .any(|e| matches!(e, EngineEvent::SourceJoined { stream_id: 2, .. })),
        "新流应 SourceJoined，实际 {ev:?}"
    );
    assert_eq!(sim.eng.stats().len(), 1);
    assert_eq!(sim.eng.stats()[0].stream_id, 2);
}

#[test]
fn receiver_slot_exhaustion_drops_ninth_source() {
    let mut sim = Sim::new(15.0);
    let s = [0.1f32; SAMPLES_PER_PKT];
    for id in 1..=8u32 {
        sim.eng.on_udp_packet(&audio_pkt(id, 0, 0, &s));
    }
    assert_eq!(sim.eng.stats().len(), 8);
    sim.eng.on_udp_packet(&audio_pkt(9, 0, 0, &s));
    assert_eq!(
        sim.eng.stats().len(),
        8,
        "槽满后第 9 源应被丢弃（busy 由 TCP 层负责）"
    );
}

#[test]
fn receiver_stats_and_control_fields() {
    let mut sim = Sim::new(15.0);
    for seq in 0..10u32 {
        sim.eng.on_udp_packet(&audio_pkt(
            4,
            seq,
            seq as u64 * 2_500_000,
            &[0.5; SAMPLES_PER_PKT],
        ));
    }
    sim.eng.set_source_name(4, "desk-a");
    sim.eng.note_peer_rtt(4, 3.25);
    sim.eng.set_source_gain(4, -6.0);
    sim.steps(5); // 20ms 音频 ≥ 15ms 目标 → 激活出声
    let st = &sim.eng.stats()[0];
    assert_eq!(st.stream_id, 4);
    assert_eq!(st.name, "desk-a");
    assert_eq!(st.rtt_ms, 3.25);
    assert!((st.gain_db - -6.0).abs() < 1e-6);
    assert!(!st.muted);
    assert!(st.buffered_ms > 0.0);
    assert!(
        (st.level_dbfs - (20.0 * 0.5f32.log10())).abs() < 1.0,
        "电平表应≈-6dBFS，实际 {}",
        st.level_dbfs
    );
}

#[test]
fn receiver_level_never_reports_impossible_dbfs() {
    // 现场日志（2026-10-28）：静音期电平 EWMA 衰减进 f64 次正规数，
    // 上报 -3230 dBFS。dBFS 下限必须是 -120，任何时刻都不得更低。
    let mut sim = Sim::new(40.0);
    // 先有声音，再长时间静音（全零 PCM），把 EWMA 压下去。
    for seq in 0..40u32 {
        sim.eng.on_udp_packet(&audio_pkt(
            1,
            seq,
            seq as u64 * 2_500_000,
            &[0.5; SAMPLES_PER_PKT],
        ));
        sim.mix();
    }
    for seq in 40..4000u32 {
        sim.eng.on_udp_packet(&audio_pkt(
            1,
            seq,
            seq as u64 * 2_500_000,
            &[0.0; SAMPLES_PER_PKT],
        ));
        sim.mix();
    }
    let st = &sim.eng.stats()[0];
    assert!(
        st.level_dbfs >= -120.5,
        "dBFS 不得低于 -120（静音下限），实际 {}",
        st.level_dbfs
    );
    assert!(st.level_dbfs.is_finite(), "dBFS 必须是有限值");
}

// ---------- 纯逻辑单元 ----------

#[test]
fn drift_controller_clamps_and_integrates() {
    let mut d = DriftCtrl::new();
    // ±1% 钳位：10ms 误差 → 2800ppm（未触顶）；60ms → 触顶 1%。
    assert!(
        (d.update(10.0, 0.01, 0.0) - (1.0 + 10.0 * KP)).abs() < 1e-12,
        "+10ms 误差应为 +2800ppm"
    );
    assert!(
        (d.update(60.0, 0.01, 0.0) - 1.01).abs() < 1e-12,
        "+60ms 应打满 +1%"
    );
    assert!(
        (d.update(-60.0, 0.01, 0.0) - RATIO_MIN).abs() < 1e-12,
        "-60ms 应打满倒数域下限（0.99 会被 rubato 拒绝）"
    );
    d = DriftCtrl::new();
    let mut prev = 1.0;
    for _ in 0..4000 {
        let r = d.update(0.1, 0.01, 0.0); // 持续 0.1ms 误差 → 积分增长
        assert!(r >= prev - 1e-12);
        prev = r;
    }
    assert!(prev > 1.00009, "积分项应把比率推过 +90ppm，实际 {prev}");
    d.reset();
    assert!((d.update(0.0, 0.01, 0.0) - 1.0).abs() < 1e-12);
}

#[test]
fn handles_arbitrary_out_lengths() {
    let (mut eng, mut rt) = ReceiverEngine::new(cfg(15.0));
    eng.on_udp_packet(&audio_pkt(1, 0, 0, &[0.25; SAMPLES_PER_PKT]));
    let mut out = [0.0f32; 2];
    for _ in 0..200 {
        rt.mix_into(&mut out); // 每次只产 1 帧，长跑不断链
    }
    // 奇数长度：floor 到整帧，不 panic
    let mut odd = [0.0f32; 5];
    rt.mix_into(&mut odd);
    let mut empty: [f32; 0] = [];
    rt.mix_into(&mut empty);
    assert!(!eng.stats().is_empty());
}

#[test]
fn oversized_callback_is_counted_as_a_platform_violation() {
    // 回调 4458 帧（92.9ms）> 目标 40ms：一次回调要的比缓冲能存的还多，
    // 必然欠载——这是平台契约问题，必须能被诊断出来而不是当成抖动去调参。
    // 真机案例：OHAudio 延迟模式错值（4458 帧 vs 目标 20–60ms）。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg(40.0));
    eng.on_udp_packet_stamped(&audio_pkt(1, 0, 0, &[0.1; SAMPLES_PER_PKT]), 0);
    let before = diag_callbacks_over_target();
    let mut big = vec![0.0f32; 4_458 * 2];
    rt.mix_into(&mut big);
    assert!(
        diag_callbacks_over_target() > before,
        "超大回调必须被计为平台契约违规"
    );

    // 正常 5ms 回调（240 帧 < 40ms 目标）不应计数。
    let before = diag_callbacks_over_target();
    let mut normal = vec![0.0f32; 240 * 2];
    rt.mix_into(&mut normal);
    assert_eq!(
        diag_callbacks_over_target(),
        before,
        "正常回调粒度不应计入违规"
    );
}

#[test]
fn engine_handles_are_send() {
    fn assert_send<T: Send>() {}
    assert_send::<ReceiverEngine>();
    assert_send::<ReceiverRt>();
    assert_send::<SenderEngine>();
}

#[test]
fn stale_ring_packets_from_previous_epoch_are_dropped() {
    // 槽位复用：环里可能还压着上一代流的包（RT 停顿/批量排空时常见）。
    // 只按到达序混音会把这些旧音频混进新流。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg(40.0));
    eng.on_udp_packet_stamped(&audio_pkt(1, 0, 0, &[0.1; SAMPLES_PER_PKT]), 0);
    rt.drain_ring();
    rt.slots[0].fifo.clear();

    eng.producer
        .push(PktMsg {
            slot: 0,
            epoch: eng.slots[0].epoch,
            seq: 1,
            frames: 120,
            samples: [0.5; SAMPLES_PER_PKT],
        })
        .unwrap();

    // 槽位被新流复用（epoch 变化），新流首包随后入环。
    eng.slots[0].epoch += 1;
    let new_epoch = eng.slots[0].epoch;
    eng.shared[0].epoch.store(new_epoch, Ordering::Relaxed);
    eng.on_udp_packet_stamped(
        &audio_pkt(1, 1, PKT_NS, &[0.1; SAMPLES_PER_PKT]),
        2 * PKT_NS,
    );

    rt.drain_ring();
    assert_eq!(
        rt.slots[0].fifo.len(),
        240,
        "只应接受新 epoch 的 120 帧；旧 epoch 的包必须丢弃（旧实现会留 480 样本）"
    );
}

#[test]
fn slot_reuse_clears_shared_and_rt_state() {
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    eng.on_udp_packet_stamped(&audio_pkt(1, 0, 0, &[0.1; SAMPLES_PER_PKT]), 0);

    // 人为写成“上一代流遗留”的状态：旧计数、旧目标（被自适应抬到 60）。
    eng.shared[0].underruns.store(99, Ordering::Relaxed);
    eng.shared[0].overruns.store(88, Ordering::Relaxed);
    eng.shared[0].playing.store(true, Ordering::Relaxed);
    eng.shared[0].level_frames.store(1_234, Ordering::Relaxed);
    eng.shared[0].dormant_epoch.store(1, Ordering::Relaxed);
    eng.shared[0]
        .target_req_bits
        .store(60.0f32.to_bits(), Ordering::Relaxed);
    rt.slots[0].target_ms = 60.0;
    rt.slots[0].target_frames = frames_from_ms(60.0);

    // 流 1 离开，流 2 复用同一槽位。
    eng.slots[0].joined = false;
    eng.on_udp_packet_stamped(&audio_pkt(2, 0, 0, &[0.1; SAMPLES_PER_PKT]), 0);

    assert_eq!(eng.shared[0].underruns.load(Ordering::Relaxed), 0);
    assert_eq!(eng.shared[0].overruns.load(Ordering::Relaxed), 0);
    assert!(!eng.shared[0].playing.load(Ordering::Relaxed));
    assert_eq!(eng.shared[0].level_frames.load(Ordering::Relaxed), 0);
    assert_eq!(eng.shared[0].dormant_epoch.load(Ordering::Relaxed), 0);
    let t = f32::from_bits(eng.shared[0].target_req_bits.load(Ordering::Relaxed));
    assert!(
        (t - AUTO_START_MS).abs() < 0.01,
        "自适应目标应回到起点 {AUTO_START_MS}ms，实际 {t}"
    );

    // RT 侧同样要回到起点，不能继承上一代被抬高的 60ms。
    let mut out = vec![0.0f32; SEG_FRAMES * 2];
    rt.mix_into(&mut out);
    assert!(
        (rt.slots[0].target_ms - AUTO_START_MS).abs() < 0.01,
        "RT 目标应回到起点，实际 {}",
        rt.slots[0].target_ms
    );
}

// ---------- 确定性链路仿真（虚拟时间轴） ----------
//
// 上面两组测试各只覆盖一半：
//   * 自适应控制器用注入时钟单测 `observe_network_at`，**不跑 RT**；
//   * 固定档位用 `Sim` 真跑 RT，但包按调用顺序瞬时投递，**没有到达时刻**。
// 于是「控制器选出的目标 → RT 实际应用 → 播放回调按粒度抽取」这条链路
// 从未被测过，而真机的 underruns/overruns 全部发生在这里。
//
// 这里把发送节奏、网络投递、播放回调都放到同一条虚拟时间轴上推进：
// 不 sleep、不依赖真实时钟，同一脚本必然得到同一结果。

/// 一包 120 帧（2.5ms @48k），与真实分包一致。
const PKT_NS: u64 = 2_500_000;

#[derive(Clone, Copy)]
struct LinkPkt {
    seq: u32,
    capture_ns: u64,
    arrival_ns: u64,
}

/// 链路脚本：只描述「什么时候发、什么时候到」，不含任何时钟。
struct LinkScript {
    pkts: Vec<LinkPkt>,
}

impl LinkScript {
    /// 理想链路：第 k 包在 k×2.5ms 发出并同时到达。
    fn steady(n: usize) -> Self {
        Self {
            pkts: (0..n)
                .map(|k| LinkPkt {
                    seq: k as u32,
                    capture_ns: k as u64 * PKT_NS,
                    arrival_ns: k as u64 * PKT_NS,
                })
                .collect(),
        }
    }

    /// Wi-Fi 驱动攒包：每 `period` 包，把其中 `batch` 包压到批末一起投递。
    /// 真机形态：每 100ms 攒 8 包 → 到达侧出现 17.5ms 缺口（包数不变）。
    fn bursts(mut self, batch: usize, period: usize) -> Self {
        let mut k = 0;
        while k + batch <= self.pkts.len() {
            let at = self.pkts[k + batch - 1].arrival_ns;
            for p in &mut self.pkts[k..k + batch] {
                p.arrival_ns = at;
            }
            k += period;
        }
        self
    }

    /// 相邻两包互换到达顺序（1 位乱序），每 `every` 包一次。
    fn swaps(mut self, every: usize) -> Self {
        let mut k = 1;
        while k + 1 < self.pkts.len() {
            let (a, b) = (self.pkts[k].arrival_ns, self.pkts[k + 1].arrival_ns);
            self.pkts[k].arrival_ns = b;
            self.pkts[k + 1].arrival_ns = a;
            k += every;
        }
        self
    }

    /// 每 `every` 包重复投递一份（同 seq、同 capture_ts，晚 0.3ms 到）。
    fn duplicates(mut self, every: usize) -> Self {
        let mut out = Vec::with_capacity(self.pkts.len() * 2);
        for (i, p) in self.pkts.iter().enumerate() {
            out.push(*p);
            if (i + 1) % every == 0 {
                out.push(LinkPkt {
                    arrival_ns: p.arrival_ns + 300_000,
                    ..*p
                });
            }
        }
        self.pkts = out;
        self
    }

    /// 单次大停顿：从第 `at` 包起压住 `ms`（必然抽穿小缓冲，用于触发欠载）。
    fn stall_once(mut self, at: usize, ms: u64) -> Self {
        let len = (ms / (PKT_NS / 1_000_000)) as usize;
        let end = (at + len).min(self.pkts.len());
        let base = self.pkts[at].capture_ns;
        for p in &mut self.pkts[at..end] {
            p.arrival_ns = base + ms * 1_000_000;
        }
        self
    }

    /// 收发时钟频差：到达时刻按 ppm 整体缩放。
    ///
    /// 正 ppm = 发送端 capture 时间戳走得比接收端单调时钟慢（相对延迟单调增长）。
    /// 真机晶振差 50–100ppm，这里放大几十倍用来在秒级跑出同样的累计漂移。
    fn skew(mut self, ppm: f64) -> Self {
        for p in &mut self.pkts {
            p.arrival_ns = (p.arrival_ns as f64 * (1.0 + ppm * 1e-6)) as u64;
        }
        self
    }

    /// 链路层停顿：每 `every` 包，把接下来 `ms` 内的包压住，结束时一次性放出。
    /// 真机形态：AP/驱动把 0.4–0.8s 的包攒起来再投（见 latency-budget.md）。
    fn stalls(mut self, every: usize, ms: u64) -> Self {
        let len = (ms / (PKT_NS / 1_000_000)) as usize;
        let mut k = every;
        while k + len <= self.pkts.len() {
            let at = self.pkts[k].capture_ns + ms * 1_000_000;
            for p in &mut self.pkts[k..k + len] {
                p.arrival_ns = at;
            }
            k += every;
        }
        self
    }
}

struct LinkReport {
    /// 稳态窗内的增量（窗起点快照之后）。
    underruns: u64,
    overruns: u64,
    buf_mean_ms: f32,
    buf_min_ms: f32,
    buf_max_ms: f32,
    target_ms: f32,
    jitter_ms: f32,
    /// 稳态窗内抖动估计的峰值（结尾值可能已经滚出窗口，断言用这个）。
    jitter_max_ms: f32,
    drift_ppm: f32,
    loss_pct: f32,
}

/// 展开后的一包：先合并所有流，再按 (到达时刻, 流, seq) 全局排序。
#[derive(Clone, Copy)]
struct PlanPkt {
    arrival_ns: u64,
    stream: u32,
    seq: u32,
    capture_ns: u64,
}

/// 把 N 条流的脚本摊平成一条全局到达序列。
///
/// 排序键带 stream/seq 是为了**确定性**：同一到达时刻的多个包谁先进环，
/// 会影响多源下的环占用顺序，必须固定。
fn flatten(streams: &[(u32, &LinkScript)]) -> Vec<PlanPkt> {
    let mut plan: Vec<PlanPkt> = Vec::new();
    for (id, script) in streams {
        plan.extend(script.pkts.iter().map(|p| PlanPkt {
            arrival_ns: p.arrival_ns,
            stream: *id,
            seq: p.seq,
            capture_ns: p.capture_ns,
        }));
    }
    plan.sort_by_key(|p| (p.arrival_ns, p.stream, p.seq));
    plan
}

/// 按虚拟时间推进整条链路（单源/多源共用）。
///
/// 每个回调步：先把「此刻之前已到达」的包交给引擎（等价于真实回调开头的
/// `drain_ring`），再 `mix_into` 取 `cb_frames` 帧——与平台回调的时序一致。
///
/// 返回逐源一行，顺序与 `ids` 一致。
fn drive_plan(
    eng: &mut ReceiverEngine,
    rt: &mut ReceiverRt,
    plan: &[PlanPkt],
    cb_frames: usize,
    ids: &[u32],
) -> Vec<LinkReport> {
    let mut out = vec![0.0f32; cb_frames * 2];
    let cb_ns = cb_frames as u64 * 1_000_000_000 / HB_FORMAT.sample_rate as u64;
    let end_ns = plan.last().map_or(0, |p| p.arrival_ns);
    // 稳态窗 = 全程后 40%，前面留给 5s 预热与控制器收敛。
    let steady_from = end_ns * 6 / 10;

    let n_ids = ids.len();
    let mut u0 = vec![0u64; n_ids];
    let mut o0 = vec![0u64; n_ids];
    let mut buf_sum = vec![0f64; n_ids];
    let mut buf_min = vec![f32::MAX; n_ids];
    let mut buf_max = vec![f32::MIN; n_ids];
    let mut jit_max = vec![0f32; n_ids];
    let mut cnt = vec![0u32; n_ids];
    let mut taken = false;

    let verbose = std::env::var_os("HB_LINKSIM_VERBOSE").is_some();
    let mut next = 0usize;
    let mut t = 0u64;
    // 宿主按 1Hz 轮询 `events()`；`auto_boost` 正是在那里置位的，
    // 仿真必须照做，否则欠载后的快速上调永远不会发生。
    let mut next_poll_ns = 1_000_000_000u64;
    while t <= end_ns {
        while next < plan.len() && plan[next].arrival_ns <= t {
            let p = &plan[next];
            let bytes = audio_pkt(p.stream, p.seq, p.capture_ns, &[0.1; SAMPLES_PER_PKT]);
            eng.on_udp_packet_stamped(&bytes, p.arrival_ns);
            next += 1;
        }
        if t >= next_poll_ns {
            let _ = eng.events();
            next_poll_ns += 1_000_000_000;
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if t >= steady_from {
            for st in eng.stats() {
                let Some(i) = ids.iter().position(|id| *id == st.stream_id) else {
                    continue;
                };
                if !taken {
                    u0[i] = st.underruns;
                    o0[i] = st.overruns;
                }
                buf_sum[i] += st.buffered_ms as f64;
                buf_min[i] = buf_min[i].min(st.buffered_ms);
                buf_max[i] = buf_max[i].max(st.buffered_ms);
                jit_max[i] = jit_max[i].max(st.jitter_ms);
                cnt[i] += 1;
            }
            taken = true;
        }
        t += cb_ns;
    }

    let stats = eng.stats();
    let mut rows = Vec::with_capacity(n_ids);
    for (k, id) in ids.iter().enumerate() {
        let st = stats.iter().find(|s| s.stream_id == *id);
        let (und, ovr, target, jit, drift, loss) = match st {
            Some(s) => (
                s.underruns.saturating_sub(u0[k]),
                s.overruns.saturating_sub(o0[k]),
                s.target_ms,
                s.jitter_ms,
                s.drift_ppm,
                s.loss_pct,
            ),
            None => (0, 0, 0.0, 0.0, 0.0, 0.0),
        };
        rows.push(LinkReport {
            underruns: und,
            overruns: ovr,
            buf_mean_ms: if cnt[k] > 0 {
                (buf_sum[k] / cnt[k] as f64) as f32
            } else {
                0.0
            },
            buf_min_ms: if cnt[k] > 0 { buf_min[k] } else { 0.0 },
            buf_max_ms: if cnt[k] > 0 { buf_max[k] } else { 0.0 },
            target_ms: target,
            jitter_ms: jit,
            jitter_max_ms: jit_max[k],
            drift_ppm: drift,
            loss_pct: loss,
        });
    }
    // 调参用：`HB_LINKSIM_VERBOSE=1 cargo test -p hb_core link_ -- --nocapture`
    if verbose {
        for (k, r) in rows.iter().enumerate() {
            eprintln!(
                "linksim src={} cb={cb_frames}f under={} over={} buf mean/min/max={:.1}/{:.1}/{:.1}ms target={:.1}ms jitter={:.1}ms drift={:.0}ppm loss={:.2}%",
                ids[k],
                r.underruns,
                r.overruns,
                r.buf_mean_ms,
                r.buf_min_ms,
                r.buf_max_ms,
                r.target_ms,
                r.jitter_ms,
                r.drift_ppm,
                r.loss_pct
            );
        }
    }
    rows
}

/// 单源便捷入口（既有断言都走这条）。
fn drive_link(
    eng: &mut ReceiverEngine,
    rt: &mut ReceiverRt,
    script: &LinkScript,
    cb_frames: usize,
) -> LinkReport {
    let plan = flatten(&[(1u32, script)]);
    let mut rows = drive_plan(eng, rt, &plan, cb_frames, &[1u32]);
    rows.pop().expect("single stream yields one row")
}

/// 多源入口：N 条流共享同一个引擎、同一条虚拟时间轴。
fn drive_multi(
    eng: &mut ReceiverEngine,
    rt: &mut ReceiverRt,
    streams: &[(u32, LinkScript)],
    cb_frames: usize,
) -> Vec<LinkReport> {
    let refs: Vec<(u32, &LinkScript)> = streams.iter().map(|(id, s)| (*id, s)).collect();
    let ids: Vec<u32> = streams.iter().map(|(id, _)| *id).collect();
    let plan = flatten(&refs);
    drive_plan(eng, rt, &plan, cb_frames, &ids)
}

#[test]
fn link_auto_absorbs_wifi_batches_without_underrun() {
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    // 20s / 400pps：每 100ms 攒 8 包（到达侧 17.5ms 缺口）。
    let script = LinkScript::steady(8_000).bursts(8, 40);
    let r = drive_link(&mut eng, &mut rt, &script, SEG_FRAMES);
    assert!(
        (10.0..=22.0).contains(&r.jitter_ms),
        "攒包应估成 ~17.5ms 峰峰值，实际 {}ms",
        r.jitter_ms
    );
    assert!(
        r.target_ms <= 32.0,
        "目标应覆盖 17.5ms+余量而不是顶到上限，实际 {}ms",
        r.target_ms
    );
    assert_eq!(r.underruns, 0, "稳态窗内不应欠载");
    // 目标 = 缺口 + 6ms 余量，所以最深水位应≈余量而非被抽穿。
    assert!(
        r.buf_min_ms >= 2.0,
        "水位不得被攒包抽穿，实际最低 {}ms",
        r.buf_min_ms
    );
    assert_eq!(r.loss_pct, 0.0, "包数不变，不应记丢包");
}

#[test]
fn link_auto_reordering_does_not_inflate_target() {
    // 1% 相邻乱序：乱序是投递顺序问题，不是抖动，不得抬高目标水位。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let script = LinkScript::steady(12_000).swaps(37);
    let r = drive_link(&mut eng, &mut rt, &script, SEG_FRAMES);
    assert!(
        r.jitter_ms < 3.0,
        "乱序不应被估成抖动，实际 {}ms",
        r.jitter_ms
    );
    assert!(
        r.target_ms <= 21.0,
        "目标不应被乱序顶高，实际 {}ms",
        r.target_ms
    );
    assert_eq!(r.underruns, 0, "相邻乱序在乱序窗内应被吸收");
}

#[test]
fn link_auto_duplicates_do_not_inflate_target() {
    // 1% 重复包：重复是同一帧到两次，不是抖动。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let script = LinkScript::steady(12_000).duplicates(50);
    let r = drive_link(&mut eng, &mut rt, &script, SEG_FRAMES);
    assert!(
        r.jitter_ms < 2.0,
        "重复包不应被估成抖动，实际 {}ms",
        r.jitter_ms
    );
    assert!(
        r.target_ms <= 21.0,
        "目标不应被重复包顶高，实际 {}ms",
        r.target_ms
    );
}

#[test]
fn link_survives_ohaudio_normal_callback_granularity() {
    // 真机 bug 复现：OHAudio 延迟模式错值 → 播放回调 4458 帧 = 92.9ms。
    // 引擎必须能在「单次回调 > 一个分包窗口」下继续工作（分段混音），
    // 只要目标水位给得够，就不该持续欠载。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg(150.0));
    let script = LinkScript::steady(4_000);
    let r = drive_link(&mut eng, &mut rt, &script, 4_458);
    assert_eq!(r.underruns, 0, "水位充足时大回调不应欠载");
    assert!(
        (100.0..=200.0).contains(&r.buf_mean_ms),
        "水位应围绕 150ms 目标摆动，实际 {}ms",
        r.buf_mean_ms
    );
}

#[test]
fn link_auto_recovers_from_periodic_stalls() {
    // 周期性链路停顿（真机形态）：每 1.5s 压住 45ms。
    // 目标必须抬到能覆盖停顿，且**重缓冲后要按新目标起播**，
    // 否则每次停顿都会再欠载一次，形成“收缩→欠载→重缓冲”循环。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let script = LinkScript::steady(24_000).stalls(600, 45);
    let r = drive_link(&mut eng, &mut rt, &script, SEG_FRAMES);
    assert!(
        r.target_ms >= 45.0,
        "目标应覆盖 45ms 停顿，实际 {}ms",
        r.target_ms
    );
    assert!(
        r.underruns <= 2,
        "稳态窗内不应每次停顿都欠载，实际 {} 次",
        r.underruns
    );
}

#[test]
fn link_auto_reactivates_at_adapted_target_after_underrun() {
    // 先来一次 200ms 大停顿（必然抽穿缓冲 → 至少一次欠载），
    // 之后每 1.5s 一次 45ms 停顿。
    //
    // 重缓冲必须按**已经抬高的目标**起播：若按构造时的起点 20ms 起播，
    // 缓冲只回到 20ms，下一次 45ms 停顿照样抽穿 → 每次停顿都爆音，
    // 也就是真机上“欠载↔重缓冲”死循环。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let script = LinkScript::steady(24_000)
        .stall_once(16_000, 200)
        .stalls(600, 45);
    let r = drive_link(&mut eng, &mut rt, &script, SEG_FRAMES);
    assert!(
        r.target_ms >= 45.0,
        "目标应覆盖 45ms 停顿，实际 {}ms",
        r.target_ms
    );
    assert!(
        r.underruns <= 2,
        "重缓冲后应能吸收后续停顿，实际稳态窗欠载 {} 次",
        r.underruns
    );
}

#[test]
fn reactivation_waits_for_live_target_not_start_value() {
    // 会话中自适应把目标抬到 ~58ms 后发生一次欠载，重缓冲的起播门槛必须
    // 是**当前目标**，不是构造时的 20ms。否则只回 20ms 就起播，下一次同样
    // 的停顿必定再抽穿——就是“欠载↔重缓冲”循环。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let script = LinkScript::steady(8_000).stalls(600, 45);
    let r = drive_link(&mut eng, &mut rt, &script, SEG_FRAMES);
    assert!(
        r.target_ms >= 50.0,
        "预热阶段应把目标抬到 ~58ms，实际 {}ms",
        r.target_ms
    );

    // 饥饿 300ms：把缓冲抽穿，进入重缓冲态。
    let mut out = vec![0.0f32; SEG_FRAMES * 2];
    for _ in 0..30 {
        out.fill(0.0);
        rt.mix_into(&mut out);
    }

    // 只补 30ms 音频（够不到 58ms 门槛），推进一次回调。
    let base = 8_000u64 * PKT_NS;
    for k in 0..12u64 {
        let p = audio_pkt(
            1,
            8_000 + k as u32,
            base + k * PKT_NS,
            &[0.1; SAMPLES_PER_PKT],
        );
        eng.on_udp_packet_stamped(&p, base + (k + 1) * PKT_NS);
    }
    out.fill(0.0);
    rt.mix_into(&mut out);
    assert!(
        out.iter().all(|v| *v == 0.0),
        "30ms 水位低于 {:.0}ms 目标，不应起播（旧行为按 20ms 起点就会起播）",
        r.target_ms
    );
}

#[test]
fn link_estimator_survives_long_clock_skew() {
    // 收发晶振频差（这里放大到 4000ppm，让 60s 跑出真机 20 分钟的累计漂移）。
    // 累计量会漂到 -240ms，远超单样本 ±120ms 的截断；若不做重基准，
    // 截断把峰峰值削平，之后连 40ms 的真停顿都测不出来 → 目标掉到下限。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    // 注意顺序：先造停顿（在 capture 时间域），再施加频差缩放，
    // 否则停顿的绝对时刻与缩放后的到达时刻不在同一坐标系，会变成重排。
    let script = LinkScript::steady(24_000)
        .stall_once(23_800, 40)
        .skew(-4000.0);
    let r = drive_link(&mut eng, &mut rt, &script, SEG_FRAMES);
    assert!(
        r.jitter_max_ms >= 25.0,
        "40ms 真停顿必须仍被估出（累计量不得被截断削平），实际峰值 {}ms",
        r.jitter_max_ms
    );
}

#[test]
fn burst_trim_counts_only_frames_actually_dropped() {
    // 裁剪量按「总水位」算（fifo+ready+重采样器滞留），但只有 fifo 能裁。
    // 若 ready 里堆着数据、fifo 是空的，按理论量记账会把“溢出”虚报成上千帧。
    let (mut eng, mut rt) = ReceiverEngine::new(cfg(12.0));
    let pkt = audio_pkt(1, 0, 0, &[0.1; SAMPLES_PER_PKT]);
    eng.on_udp_packet_stamped(&pkt, 0);
    let mut out = vec![0.0f32; SEG_FRAMES * 2];
    rt.mix_into(&mut out); // 同步 epoch，让槽位进入 RT

    // 人为造出「水位很高、但 fifo 只有 100 帧可裁」的状态：
    // ready 里 6000 帧（不能在这里丢），fifo 只有 100 帧。
    {
        let s = &mut rt.slots[0];
        s.fifo.clear();
        s.ready.clear();
        for _ in 0..100 {
            s.fifo.push_back(0.0);
            s.fifo.push_back(0.0);
        }
        for _ in 0..6_000 {
            s.ready.push_back(0.0);
            s.ready.push_back(0.0);
        }
        s.ever_played = true;
        s.overruns = 0;
    }

    let pkt2 = audio_pkt(1, 1, PKT_NS, &[0.1; SAMPLES_PER_PKT]);
    eng.on_udp_packet_stamped(&pkt2, 2 * PKT_NS);
    rt.drain_ring();
    assert_eq!(
        rt.slots[0].overruns, 100,
        "只应统计真正裁掉的 100 帧（fifo 全部），不得按理论超出量虚计（旧实现会记 ~5600）"
    );
}

#[test]
fn link_chaos_keeps_invariants() {
    // 固定种子：延迟随机游走 0–25ms、0.5% 丢包、0.5% 重复，跑 60s。
    //
    // 为什么延迟用**随机游走**而不是逐包独立随机：独立同分布会让后发的包
    // 先到，制造出远超乱序窗（4 包）的重排，实测丢包率被算成 43%——
    // 那不是“链路差”，是“链路坏”，且真实 Wi-Fi 的抖动是缓变的。
    // 游走模型保持到达顺序，只让延迟缓慢起伏，更接近真机。
    for seed in [7u64, 11, 13] {
        let mut rng = XorShift::new(seed);
        let mut pkts = Vec::with_capacity(25_000);
        let mut seq = 0u32;
        let mut delay_ns = 0.0f64;
        for k in 0..24_000u64 {
            let capture = k * PKT_NS;
            delay_ns = (delay_ns + (rng.f64() - 0.5) * 1.5e6).clamp(0.0, 25.0e6);
            if rng.f64() < 0.005 {
                continue;
            }
            let arrival = capture + delay_ns as u64;
            pkts.push(LinkPkt {
                seq,
                capture_ns: capture,
                arrival_ns: arrival,
            });
            if rng.f64() < 0.005 {
                pkts.push(LinkPkt {
                    seq,
                    capture_ns: capture,
                    arrival_ns: arrival + 300_000,
                });
            }
            seq += 1;
        }
        let script = LinkScript { pkts };
        let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
        let r = drive_link(&mut eng, &mut rt, &script, SEG_FRAMES);
        assert!(
            r.buf_mean_ms > 0.0 && r.buf_mean_ms <= 250.0,
            "seed {seed}: 水位越界 {}ms",
            r.buf_mean_ms
        );
        assert!(
            (AUTO_MIN_MS..=AUTO_MAX_MS).contains(&r.target_ms),
            "seed {seed}: 目标越出自适应域 {}ms",
            r.target_ms
        );
        assert!(
            r.loss_pct < 5.0,
            "seed {seed}: 顺序到达的链路不应记大量丢包，实际 {}%",
            r.loss_pct
        );
    }
}

// ---------- 多源（N→1）仿真 ----------
//
// 产品形态是 8 个发送端 → 1 个接收端。单源测试覆盖不到的是**共享资源**：
// 一个 SPSC 环、一个播放回调、8 个槽位轮流取数。下面三条分别验：
// 稳态共存、各自独立的自适应、以及播放线程被抢占 100ms 时的环容量。

/// 8 源理想链路：同一条时间轴上 8 条流，各自水位应独立收敛到目标。
#[test]
fn link_multi_eight_sources_stay_clean() {
    let (mut eng, mut rt) = ReceiverEngine::new(cfg(40.0));
    let streams: Vec<(u32, LinkScript)> = (1..=8)
        .map(|id| (id as u32, LinkScript::steady(4_000)))
        .collect();
    let rows = drive_multi(&mut eng, &mut rt, &streams, SEG_FRAMES);
    assert_eq!(rows.len(), 8, "8 条流都应出现在统计里");
    for (i, r) in rows.iter().enumerate() {
        let n = i + 1;
        assert_eq!(r.underruns, 0, "源 {n} 稳态不应欠载");
        assert_eq!(r.overruns, 0, "源 {n} 不应溢出，实际 {}", r.overruns);
        assert_eq!(r.loss_pct, 0.0, "源 {n} 不应丢包");
        assert!(
            (r.buf_mean_ms - 40.0).abs() < 6.0,
            "源 {n} 水位应贴近 40ms，实际 {:.1}",
            r.buf_mean_ms
        );
    }
}

/// 8 源同时攒包（同一 AP 下同相位最坏）：各自自适应，互不挤占。
#[test]
fn link_multi_independent_bursts_adapt_per_source() {
    let (mut eng, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let streams: Vec<(u32, LinkScript)> = (1..=8)
        .map(|id| (id as u32, LinkScript::steady(6_000).bursts(8, 40)))
        .collect();
    let rows = drive_multi(&mut eng, &mut rt, &streams, SEG_FRAMES);
    for (i, r) in rows.iter().enumerate() {
        let n = i + 1;
        assert_eq!(r.underruns, 0, "源 {n} 适应攒包后不应欠载");
        assert!(
            (10.0..=22.0).contains(&r.jitter_ms),
            "源 {n} 抖动估计应约 17.5ms（不因多源而失真），实际 {}ms",
            r.jitter_ms
        );
        assert!(
            r.target_ms <= 32.0,
            "源 {n} 目标不应被顶到上限，实际 {}ms",
            r.target_ms
        );
        assert_eq!(r.loss_pct, 0.0, "源 {n} 不应丢包");
    }
}

/// 8 源 + 播放线程被抢占 100ms（回调 4800 帧）：环必须扛得住一次排空。
///
/// 一次回调要收 8×40 = 320 个包；环若只有 256 个槽，每轮必丢 64 包，
/// 表现为 loss_pct ≈ 20%——「环满丢的是**最新**包」，比丢旧包更伤。
#[test]
fn link_multi_survives_rt_stall_without_ring_loss() {
    let (mut eng, mut rt) = ReceiverEngine::new(cfg(200.0));
    let streams: Vec<(u32, LinkScript)> = (1..=8)
        .map(|id| (id as u32, LinkScript::steady(4_000)))
        .collect();
    let rows = drive_multi(&mut eng, &mut rt, &streams, 4_800);
    for (i, r) in rows.iter().enumerate() {
        let n = i + 1;
        assert_eq!(
            r.loss_pct, 0.0,
            "源 {n} 不应因环满丢包，实际 {:.2}%（环容量不足）",
            r.loss_pct
        );
        assert_eq!(r.underruns, 0, "源 {n} 水位充足时不应欠载");
    }
}

// ---------- 缺口 PLC & 弱网弹性上限 ----------

#[test]
fn gap_skip_inserts_smooth_plc_without_step_jump() {
    let (mut eng, mut rt) = ReceiverEngine::new(cfg(40.0));
    let mut out = vec![0.0f32; SEG_FRAMES * 2];

    // 先送无损连续两包：不应插入任何 PLC 帧。
    let pos = [0.8f32; SAMPLES_PER_PKT];
    eng.on_udp_packet_stamped(&audio_pkt(1, 0, 0, &pos), 0);
    eng.on_udp_packet_stamped(&audio_pkt(1, 1, PKT_NS, &pos), PKT_NS);
    rt.mix_into(&mut out); // 同步 epoch 到 RT
    rt.drain_ring();
    // 注意：首次 mix_into 已消费了前 2 包到 resampler/ready，清空以单独观测缺口。
    rt.slots[0].fifo.clear();
    rt.slots[0].ready.clear();

    // 注入一次超窗缺口（seq 2..10 丢失，新包幅度翻转到 -0.8）。
    let neg = [-0.8f32; SAMPLES_PER_PKT];
    eng.on_udp_packet_stamped(&audio_pkt(1, 2, 2 * PKT_NS, &pos), 2 * PKT_NS);
    eng.on_udp_packet_stamped(&audio_pkt(1, 10, 10 * PKT_NS, &neg), 10 * PKT_NS);
    rt.drain_ring();

    let fifo = &rt.slots[0].fifo;
    let total_frames = fifo.len() / 2;
    assert_eq!(
        total_frames,
        CHUNK_FRAMES + PLC_FADE_OUT_FRAMES + CHUNK_FRAMES,
        "缺口处应恰好插入 {PLC_FADE_OUT_FRAMES} 帧 PLC，实际总帧数 {total_frames}"
    );

    // 验证跨缺口接缝无大阶跃跳变（无 PLC 时直接从 +0.8 跳到 -0.8，阶跃 1.6）。
    let mut max_step = 0.0f32;
    for i in 1..total_frames {
        let prev = fifo[(i - 1) * 2];
        let cur = fifo[i * 2];
        max_step = max_step.max((cur - prev).abs());
    }
    assert!(
        max_step < 0.08,
        "PLC 淡出 + 淡入应消除大阶跃跳变，实际最大相邻样本差 {max_step}"
    );

    // 验证 PLC 末尾接近 0、新包首帧为 0、淡入后恢复原始幅度 -0.8。
    let plc_end = fifo[(CHUNK_FRAMES + PLC_FADE_OUT_FRAMES - 1) * 2];
    let post_start = fifo[(CHUNK_FRAMES + PLC_FADE_OUT_FRAMES) * 2];
    let post_end = fifo[(total_frames - 1) * 2];
    assert!(plc_end.abs() < 1e-4, "PLC 淡出结尾应归零，实际 {plc_end}");
    assert_eq!(post_start, 0.0, "缺口后首帧应从 0 淡入");
    assert!(
        (post_end - (-0.8)).abs() < 1e-5,
        "淡入完成后应保持原始音频幅度，实际 {post_end}"
    );

    // 验证 PLC 不污染丢包率统计（delivered=4，lost=7：seq 3..=9）。
    assert_eq!(eng.slots[0].delivered, 4);
    assert_eq!(eng.slots[0].lost, 7);
    assert_eq!(eng.slots[0].late, 0);
}

#[test]
fn adaptive_weak_net_relaxes_ceiling_and_recovers() {
    let (mut eng, rt) = ReceiverEngine::new(cfg_auto(AUTO_MAX_MS));
    assert!(
        rt.slots[0].max_target_ms >= AUTO_ELASTIC_MAX_MS,
        "RT 容量必须预分配覆盖弹性上限 {AUTO_ELASTIC_MAX_MS}ms，实际 {}ms",
        rt.slots[0].max_target_ms
    );

    // 预热并在 60ms 起点稳态运行。
    let mut t = 1_000_000u64;
    for seq in 0..400u32 {
        feed(&mut eng, seq, t, t);
        t += STEP_NS;
    }
    assert_eq!(eng.slots[0].auto_ceiling_ms, AUTO_MAX_MS);

    // 前 2 次欠载 boost 仍保持默认 60ms 上限（避免偶发事件拉高延迟上限）。
    let mut next_seq = 400u32;
    for _ in 0..2 {
        eng.force_boost_for_test(0);
        for _ in 0..80 {
            feed(&mut eng, next_seq, t, t);
            t += STEP_NS;
            next_seq += 1;
        }
    }
    assert_eq!(
        eng.slots[0].auto_ceiling_ms, AUTO_MAX_MS,
        "前两次偶发欠载不应放宽 60ms 上限"
    );

    // 持续欠载（达到并超过触发阈值）应放宽弹性上限至 AUTO_ELASTIC_MAX_MS，目标水位同步突破 60ms。
    for _ in 0..15 {
        eng.force_boost_for_test(0);
        for _ in 0..80 {
            feed(&mut eng, next_seq, t, t);
            t += STEP_NS;
            next_seq += 1;
        }
    }
    assert!(
        (eng.slots[0].auto_ceiling_ms - AUTO_ELASTIC_MAX_MS).abs() < 0.01,
        "持续欠载后弹性上限应放宽至 {AUTO_ELASTIC_MAX_MS}ms，实际 {}ms",
        eng.slots[0].auto_ceiling_ms
    );
    assert!(
        target_req(&eng) > AUTO_MAX_MS && target_req(&eng) <= AUTO_ELASTIC_MAX_MS,
        "持续欠载后目标水位应突破 60ms 并受限于 {AUTO_ELASTIC_MAX_MS}ms，实际 {}ms",
        target_req(&eng)
    );

    // 长期健康无欠载（15s 保持 + 45s 慢降）后应完全回落至 60ms。
    for _ in 0..28_000 {
        feed(&mut eng, next_seq, t, t);
        t += STEP_NS;
        next_seq += 1;
    }
    assert!(
        (eng.slots[0].auto_ceiling_ms - AUTO_MAX_MS).abs() < 0.01,
        "长期健康后弹性上限应回落至 {AUTO_MAX_MS}ms，实际 {}ms",
        eng.slots[0].auto_ceiling_ms
    );
    assert!(
        target_req(&eng) <= AUTO_MAX_MS + 0.01,
        "长期健康后目标水位应回到 60ms 以内，实际 {}ms",
        target_req(&eng)
    );
}

#[test]
fn adaptive_sustained_high_loss_relaxes_ceiling() {
    let (mut eng, _rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let mut t = 1_000_000u64;
    let mut seq = 0u32;

    // 预热。
    for _ in 0..2_500 {
        feed(&mut eng, seq, t, t);
        t += STEP_NS;
        seq += 1;
    }
    assert_eq!(eng.slots[0].auto_ceiling_ms, AUTO_MAX_MS);

    // 连续高丢包（每 20 包丢 6 包，越过乱序窗形成真实缺口，持续 >1s）。
    for k in 0..800u32 {
        let drop = (k % 20) >= 14;
        if !drop {
            feed(&mut eng, seq, t, t);
        }
        t += STEP_NS;
        seq += 1;
    }
    assert!(
        eng.slots[0].auto_ceiling_ms > AUTO_MAX_MS
            && eng.slots[0].auto_ceiling_ms <= AUTO_ELASTIC_MAX_MS,
        "持续高丢包应临时放宽上限（60..=100ms），实际 {}ms",
        eng.slots[0].auto_ceiling_ms
    );
}

// ---------- DTX 静音抑制与无缝恢复 ----------

#[test]
fn sender_dtx_enters_silence_after_hold_and_emits_1hz_keepalive() {
    use crate::packet::FLAG_DTX_SILENCE;

    let mut s = SenderEngine::new(cfg(15.0), 11);
    let chunk_frames = 480usize; // 10ms @48k
    let silent = vec![0.0f32; chunk_frames * 2];
    let sub_threshold = vec![5.0e-5f32; chunk_frames * 2]; // < -80 dBFS (1e-4)
    let mut ts = 1_000_000u64;

    // 前 2.99s（299 块）仍在宽限期内，按 400pps 正常发包（4 包/块）。
    let mut hold_pkts = 0usize;
    for i in 0..299 {
        let pcm = if i % 2 == 0 { &silent } else { &sub_threshold };
        let pkts = s.push_pcm(pcm, ts);
        assert_eq!(pkts.len(), 4);
        assert!(!s.is_dtx_silent());
        hold_pkts += pkts.len();
        ts += 10_000_000;
    }
    assert_eq!(hold_pkts, 299 * 4);

    // 第 300 块（满 3.0s）：立刻切入 DTX 并发出 1 个 FLAG_DTX_SILENCE 保活包。
    let entry_pkts = s.push_pcm(&silent, ts);
    ts += 10_000_000;
    assert!(s.is_dtx_silent());
    assert_eq!(entry_pkts.len(), 1);
    let (h, payload) = PacketHeader::decode_packet(&entry_pkts[0]).unwrap();
    assert_eq!(h.flags & FLAG_DTX_SILENCE, FLAG_DTX_SILENCE);
    assert_eq!(h.frames, 1);
    assert_eq!(payload.len(), 8);

    // 接下来 10s 持续静音（1000 块）：仅发出 10 个 1Hz 保活包，而非 4000 个满速包。
    let mut dtx_pkts = 0usize;
    for _ in 0..1000 {
        let pkts = s.push_pcm(&silent, ts);
        for p in &pkts {
            let (hdr, _) = PacketHeader::decode_packet(p).unwrap();
            assert_eq!(hdr.flags & FLAG_DTX_SILENCE, FLAG_DTX_SILENCE);
            assert_eq!(hdr.frames, 1);
        }
        dtx_pkts += pkts.len();
        ts += 10_000_000;
    }
    assert_eq!(dtx_pkts, 10);
    assert!(s.is_dtx_silent());
}

#[test]
fn sender_dtx_resumes_immediately_without_dropping_transient() {
    let mut s = SenderEngine::new(cfg(15.0), 12);
    let chunk_frames = 480usize;
    let silent = vec![0.0f32; chunk_frames * 2];
    let mut ts = 1_000_000u64;

    // 进 DTX。
    for _ in 0..350 {
        s.push_pcm(&silent, ts);
        ts += 10_000_000;
    }
    assert!(s.is_dtx_silent());
    let seq_before = s.stats().sent_packets as u32;

    // 构造一个只在首样本出现瞬态的 10ms 块：必须立刻退出 DTX 并发出完整 4 包。
    let mut transient = vec![0.0f32; chunk_frames * 2];
    transient[0] = 0.05;
    let resumed = s.push_pcm(&transient, ts);
    assert!(!s.is_dtx_silent());
    assert_eq!(resumed.len(), 4);
    let (h0, p0) = PacketHeader::decode_packet(&resumed[0]).unwrap();
    assert_eq!(h0.flags, 0);
    assert_eq!(h0.seq, seq_before);
    assert_eq!(h0.frames, 120);
    assert_eq!(f32::from_le_bytes(p0[0..4].try_into().unwrap()), 0.05);

    // 显式关闭 DTX 后，连续 5s 静音不进入省电态。
    s.set_dtx_enabled(false);
    for _ in 0..500 {
        let pkts = s.push_pcm(&silent, ts);
        assert_eq!(pkts.len(), 4);
        assert!(!s.is_dtx_silent());
        ts += 10_000_000;
    }
}

#[test]
fn receiver_dtx_preserves_slot_zero_loss_zero_underrun_and_clean_resume() {
    let (mut rx, mut rt) = ReceiverEngine::new(cfg_auto(20.0));
    let mut tx = SenderEngine::new(cfg_auto(20.0), 1);

    let chunk_frames = 480usize; // 10ms
    let tone: Vec<f32> = (0..chunk_frames * 2)
        .map(|i| ((i as f32) * 0.05).sin() * 0.2)
        .collect();
    let silent = vec![0.0f32; chunk_frames * 2];
    let mut out = vec![0.0f32; chunk_frames * 2];

    let mut cap_ns = 10_000_000u64;
    let mut arr_ns = 10_000_000u64;
    let drift_ppm = 200.0f64;

    // 1. 正常播 14s（跨过 5s 预热 + 若干 0.5s 桶，让 drift_ff 收敛到 +200ppm）。
    for step in 0..1400u64 {
        for pkt in tx.push_pcm(&tone, cap_ns) {
            let (h, _) = PacketHeader::decode_packet(&pkt).unwrap();
            let dt = (h.capture_ts_ns - cap_ns) as f64;
            let pkt_arr = arr_ns + (dt * (1.0 + drift_ppm * 1e-6)) as u64;
            rx.on_udp_packet_stamped(&pkt, pkt_arr);
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if step % 100 == 99 {
            let _ = rx.events();
        }
        cap_ns += 10_000_000;
        arr_ns += (10_000_000.0 * (1.0 + drift_ppm * 1e-6)) as u64;
    }

    // 记住用户混音设置与稳态指标。
    rx.set_source_gain(1, -6.0);
    rx.set_source_mute(1, true);
    let st_before = rx.stats();
    assert_eq!(st_before.len(), 1);
    assert_eq!(st_before[0].loss_pct, 0.0);
    assert_eq!(st_before[0].underruns, 0);
    let ff_before = f32::from_bits(rx.shared[0].drift_ff_bits.load(Ordering::Relaxed));
    assert!(
        (ff_before - 200.0).abs() < 60.0,
        "前馈应已收敛在 +200ppm 附近，实际 {ff_before}"
    );

    // 2. 连续 12s 静音（3s 宽限 + 9s DTX 1Hz 保活，远超 5s dormancy 窗）。
    for step in 0..1200u64 {
        for pkt in tx.push_pcm(&silent, cap_ns) {
            rx.on_udp_packet_stamped(&pkt, arr_ns);
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if step % 100 == 99 {
            let evs = rx.events();
            assert!(
                !evs.iter()
                    .any(|e| matches!(e, EngineEvent::SourceLeft { .. })),
                "DTX 1Hz 保活期间槽位不得被误回收: {evs:?}"
            );
        }
        cap_ns += 10_000_000;
        arr_ns += (10_000_000.0 * (1.0 + drift_ppm * 1e-6)) as u64;
    }
    assert!(tx.is_dtx_silent());
    let st_dtx = rx.stats();
    assert_eq!(st_dtx.len(), 1, "DTX 期间源槽位应保留");
    assert_eq!(st_dtx[0].gain_db, -6.0, "增益设置应保留");
    assert!(st_dtx[0].muted, "静音状态应保留");
    assert_eq!(st_dtx[0].loss_pct, 0.0, "DTX 不得产生伪丢包");
    assert_eq!(st_dtx[0].underruns, 0, "DTX 自然排空不得计入欠载");

    // 3. 有声恢复（首包模拟 +15ms Wi-Fi 唤醒延迟）：不得拉爆 jitter/loss/drift_ff。
    rx.set_source_mute(1, false);
    arr_ns += 15_000_000;
    let mut resumed_energy = 0.0f32;
    for step in 0..300u64 {
        for pkt in tx.push_pcm(&tone, cap_ns) {
            let (h, _) = PacketHeader::decode_packet(&pkt).unwrap();
            let dt = (h.capture_ts_ns - cap_ns) as f64;
            let pkt_arr = arr_ns + (dt * (1.0 + drift_ppm * 1e-6)) as u64;
            rx.on_udp_packet_stamped(&pkt, pkt_arr);
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        resumed_energy += out.iter().map(|v| v.abs()).sum::<f32>();
        if step % 100 == 99 {
            let _ = rx.events();
        }
        cap_ns += 10_000_000;
        arr_ns += (10_000_000.0 * (1.0 + drift_ppm * 1e-6)) as u64;
    }
    assert!(!tx.is_dtx_silent());
    let st_after = rx.stats();
    assert_eq!(st_after.len(), 1);
    assert_eq!(st_after[0].loss_pct, 0.0, "恢复后不得有丢包");
    assert_eq!(st_after[0].underruns, 0, "恢复后不得有欠载");
    assert!(
        st_after[0].jitter_ms < 5.0,
        "恢复后抖动不得被 9s 静音间隔拉爆，实际 {}ms",
        st_after[0].jitter_ms
    );
    let ff_after = f32::from_bits(rx.shared[0].drift_ff_bits.load(Ordering::Relaxed));
    assert!(
        (ff_after - 200.0).abs() < 80.0,
        "恢复后 drift_ff 应保持准确，实际 {ff_after}"
    );
    assert!(resumed_energy > 1.0, "恢复后应无缝输出音频");
}

#[test]
fn receiver_dtx_still_reclaims_slot_if_keepalive_stops() {
    let (mut rx, mut rt) = ReceiverEngine::new(cfg(20.0));
    let mut tx = SenderEngine::new(cfg(20.0), 1);
    let chunk_frames = 480usize;
    let silent = vec![0.0f32; chunk_frames * 2];
    let mut out = vec![0.0f32; chunk_frames * 2];
    let mut ts = 1_000_000u64;

    // 进 DTX 并送入首个保活包。
    for _ in 0..310 {
        for pkt in tx.push_pcm(&silent, ts) {
            rx.on_udp_packet_stamped(&pkt, ts);
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        ts += 10_000_000;
    }
    assert!(tx.is_dtx_silent());

    // 模拟发送端彻底掉线（连 DTX 保活包也不再到达），超过 5s 后仍应触发 SourceLeft。
    let mut left = false;
    for step in 0..600 {
        out.fill(0.0);
        rt.mix_into(&mut out);
        if step % 100 == 99
            && rx
                .events()
                .iter()
                .any(|e| matches!(e, EngineEvent::SourceLeft { stream_id: 1 }))
        {
            left = true;
            break;
        }
    }
    assert!(left, "DTX 保活也中断超 5s 后必须正常回收槽位");
}

// ---------- 实机 15 分钟日志根治回放（10ms 突发 + 每 60s 一次 115ms 尖峰） ----------

#[test]
fn replay_wifi_10ms_burst_with_periodic_115ms_spikes_4min() {
    // 复现 2026-12-26 实机日志场景：
    // - Windows 有线 10ms WASAPI 攒包（4×2.5ms 包批内 50µs 连发）
    // - 5GHz Wi-Fi 常态 0..16ms 伪随机抖动（固定种子，gapMax ≈ 18–26ms）
    // - 每 60s 出现一次 115ms Wi-Fi 扫描/漫游停顿（60s, 120s, 180s, 240s），总时长 260s
    // - Android Oboe 5ms 播放回调（240 帧），两端 +50ppm 真实晶振差
    let (mut e, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let mut out = vec![0.0f32; 240 * 2];
    let mut rng = XorShift::new(0x2026_1226_0115);
    let base = 10_000_000u64;
    let total_ms = 260_000u64;
    let skew_ppm = 50.0f64;

    // 预生成全部发送端 10ms 批次的到达时间（保持包序，停顿把该批次及随后积压批次推迟 115ms）。
    let mut events_pkt: Vec<(u64, u64, u32)> = Vec::with_capacity(110_000);
    let mut seq = 0u32;
    let mut last_arr = base;
    for burst in 0..(total_ms / 10) {
        let burst_ms = burst * 10;
        let burst_cap = base + burst_ms * 1_000_000;
        let nominal_arr =
            base + ((burst_ms as f64 * 1_000_000.0) * (1.0 + skew_ppm * 1e-6)).round() as u64;
        let jitter_ns = ((rng.f64() * 16.0).round() as u64) * 1_000_000;
        // 每 60s 一次 115ms Wi-Fi 停顿（落在 t = 60s, 120s, 180s, 240s）：
        // 停顿窗口 [s, s+115ms) 内发出的包全部积压到 s+115ms 突发到达。
        let mut stall_until = 0u64;
        for spike_s in [60_000u64, 120_000, 180_000, 240_000] {
            if burst_ms >= spike_s && burst_ms < spike_s + 115 {
                stall_until = base
                    + (((spike_s + 115) as f64 * 1_000_000.0) * (1.0 + skew_ppm * 1e-6)).round()
                        as u64;
                break;
            }
        }
        let mut arr = (nominal_arr + jitter_ns)
            .max(stall_until)
            .max(last_arr + 200_000);
        for j in 0..4u64 {
            events_pkt.push((arr, burst_cap + j * STEP_NS, seq));
            arr += 50_000;
            seq += 1;
        }
        last_arr = arr;
    }

    let mut idx = 0usize;
    let mut quiet_drift_abs_max = 0.0f32;
    let mut underruns_at_70s = 0u64;
    let mut overruns_at_70s = 0u64;
    let mut target_at_175s = 0.0f32;

    for t_ms in (0..total_ms).step_by(5) {
        let t_ns = base + t_ms * 1_000_000;
        while idx < events_pkt.len() && events_pkt[idx].0 <= t_ns {
            let (arr, cap, s) = events_pkt[idx];
            let pkt = audio_pkt(1, s, cap, &[0.1f32; SAMPLES_PER_PKT]);
            e.on_udp_packet_stamped(&pkt, arr);
            idx += 1;
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if t_ms > 0 && t_ms % 1000 == 0 {
            let _ = e.events();
            let st = &e.stats()[0];
            // 统计平稳期（避开前 15s 预热收敛及每次尖峰前后 5s）的 drift 摆幅。
            let near_spike = [60_000u64, 120_000, 180_000, 240_000]
                .iter()
                .any(|&s| t_ms >= s.saturating_sub(2_000) && t_ms <= s + 6_000);
            if t_ms >= 15_000 && !near_spike {
                quiet_drift_abs_max = quiet_drift_abs_max.max(st.drift_ppm.abs());
            }
            if t_ms == 70_000 {
                underruns_at_70s = st.underruns;
                overruns_at_70s = st.overruns;
            }
            if t_ms == 175_000 {
                target_at_175s = st.target_ms;
            }
        }
    }

    let st = &e.stats()[0];
    let later_underruns = st.underruns.saturating_sub(underruns_at_70s);
    let later_overruns = st.overruns.saturating_sub(overruns_at_70s);
    eprintln!(
        "[replay_115ms] total_under={} (after_70s={}), total_over={} (after_70s={}), quiet_drift_max={:.1}ppm, target_175s={:.1}ms, final_target={:.1}ms, final_buf={:.1}ms",
        st.underruns,
        later_underruns,
        st.overruns,
        later_overruns,
        quiet_drift_abs_max,
        target_at_175s,
        st.target_ms,
        st.buffered_ms
    );

    assert!(
        quiet_drift_abs_max < 800.0,
        "平稳期 drift 摆幅必须大幅收敛（<800ppm，旧版 ±6000–8000ppm），实际 {quiet_drift_abs_max:.1}ppm"
    );
    assert!(
        (120.0..=AUTO_ELASTIC_MAX_MS).contains(&target_at_175s),
        "首次 115ms 尖峰后目标水位应在 60s 间隔内保持 ≥120ms，实际 {target_at_175s:.1}ms"
    );
    assert_eq!(
        later_underruns, 0,
        "首次尖峰建立记忆后，后续 3 次 115ms 尖峰必须 0 欠载，实际 {later_underruns}"
    );
    assert_eq!(
        later_overruns, 0,
        "首次尖峰建立记忆后，后续 3 次 115ms 尖峰必须 0 溢出，实际 {later_overruns}"
    );
    assert!(
        st.underruns <= 2,
        "全程仅允许首次无预警尖峰产生极少欠载（≤2），实际 {}",
        st.underruns
    );
}

#[test]
fn replay_clean_wired_low_jitter_stays_low_latency() {
    // 纯平稳低抖动链路（有线：2.5ms 均匀到达 + 0..1ms 极小抖动，60s）：
    // 绝不能被尖峰记忆逻辑误抬高延迟，且 drift 紧贴 0ppm、0 欠载 0 溢出。
    let (mut e, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let mut out = vec![0.0f32; 240 * 2];
    let mut rng = XorShift::new(0xCAFE_1515);
    let base = 10_000_000u64;
    let total_ms = 60_000u64;
    let mut seq = 0u32;
    let mut next_pkt_ns = base;
    let mut max_drift = 0.0f32;

    for t_ms in (0..total_ms).step_by(5) {
        let t_ns = base + t_ms * 1_000_000;
        while next_pkt_ns <= t_ns {
            let jitter_ns = (rng.f64() * 800_000.0) as u64; // 0..0.8ms
            let pkt = audio_pkt(1, seq, next_pkt_ns, &[0.1f32; SAMPLES_PER_PKT]);
            e.on_udp_packet_stamped(&pkt, next_pkt_ns + jitter_ns);
            seq += 1;
            next_pkt_ns += STEP_NS;
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if t_ms > 0 && t_ms % 1000 == 0 {
            let _ = e.events();
            // 5s 预热 + 5s 保持 + 4s 从 20ms 降到 12ms + ~10s 水位排空收敛 → 取 25s 后稳态窗。
            if t_ms >= 25_000 {
                max_drift = max_drift.max(e.stats()[0].drift_ppm.abs());
            }
        }
    }

    let st = &e.stats()[0];
    assert_eq!(st.underruns, 0, "干净有线不应欠载");
    assert_eq!(st.overruns, 0, "干净有线不应溢出");
    assert_eq!(e.slots[0].spike_hold_ms, 0.0, "干净有线不得触发尖峰记忆");
    assert_eq!(e.slots[0].auto_ceiling_ms, AUTO_MAX_MS);
    assert!(
        st.target_ms <= AUTO_MIN_MS + 1.0,
        "干净有线目标水位应落回下限 {AUTO_MIN_MS}ms 附近，实际 {}ms",
        st.target_ms
    );
    assert!(
        max_drift < 150.0,
        "干净有线稳态 drift 应极低（<150ppm），实际 {max_drift:.1}ppm"
    );
}

#[test]
fn replay_dtx_pause_and_resume_does_not_trigger_spike_memory() {
    // 确认 DTX 静音省电暂停 8s 后恢复不会误触发尖峰记忆，且 0 欠载 0 溢出。
    let (mut rx, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    let mut tx = SenderEngine::new(cfg_auto(AUTO_START_MS), 1);
    let chunk_frames = 480usize; // 10ms
    let tone: Vec<f32> = (0..chunk_frames * 2)
        .map(|i| if i % 2 == 0 { 0.2 } else { -0.2 })
        .collect();
    let silent = vec![0.0f32; chunk_frames * 2];
    let mut out = vec![0.0f32; chunk_frames * 2];
    let mut ts = 1_000_000u64;

    // 10s 正常播放（过 5s 预热）
    for step in 0..1000 {
        for pkt in tx.push_pcm(&tone, ts) {
            rx.on_udp_packet_stamped(&pkt, ts);
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if step % 100 == 99 {
            let _ = rx.events();
        }
        ts += 10_000_000;
    }
    // 8s 静音进入 DTX
    for step in 0..800 {
        for pkt in tx.push_pcm(&silent, ts) {
            rx.on_udp_packet_stamped(&pkt, ts);
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if step % 100 == 99 {
            let _ = rx.events();
        }
        ts += 10_000_000;
    }
    assert!(tx.is_dtx_silent());
    // 5s 恢复有声
    for step in 0..500 {
        for pkt in tx.push_pcm(&tone, ts) {
            rx.on_udp_packet_stamped(&pkt, ts);
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if step % 100 == 99 {
            let _ = rx.events();
        }
        ts += 10_000_000;
    }
    let st = &rx.stats()[0];
    assert_eq!(st.underruns, 0, "DTX 静音暂停与恢复不得产生欠载");
    assert_eq!(st.overruns, 0, "DTX 静音暂停与恢复不得产生溢出");
    assert_eq!(rx.slots[0].spike_hold_ms, 0.0, "DTX 恢复不得误触发尖峰记忆");
    assert!(
        st.target_ms <= 25.0,
        "DTX 恢复后目标水位不得膨胀，实际 {}ms",
        st.target_ms
    );
}

#[test]
fn auto_seeded_cold_start_absorbs_first_second_110ms_spike_zero_under_zero_over() {
    // 自动档冷启动注入记忆水位 125ms：第 1 秒即遭遇 110ms 双向 Wi-Fi 尖峰，
    // 必须零欠载（under == 0）、零溢出（over == 0）。
    let (mut e, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    e.seed_auto_target_ms(125.0);
    assert_eq!(e.learned_auto_target_ms(), Some(125.0));

    let mut out = vec![0.0f32; 240 * 2]; // 5ms 回调粒度
    let base = 10_000_000u64;
    let total_ms = 5_000u64;
    let spike_start_ms = 1_000u64;
    let spike_dur_ms = 110u64;
    let mut seq = 0u32;
    let mut next_pkt_ns = base;
    let mut held: Vec<(Vec<u8>, u64)> = Vec::new();

    for t_ms in (0..total_ms).step_by(5) {
        let t_ns = base + t_ms * 1_000_000;
        let in_spike = t_ms >= spike_start_ms && t_ms < spike_start_ms + spike_dur_ms;
        while next_pkt_ns <= t_ns {
            let pkt = audio_pkt(1, seq, next_pkt_ns, &[0.1f32; SAMPLES_PER_PKT]);
            seq += 1;
            if in_spike {
                held.push((pkt, next_pkt_ns));
            } else {
                e.on_udp_packet_stamped(&pkt, t_ns);
            }
            next_pkt_ns += STEP_NS;
        }
        if !in_spike && !held.is_empty() {
            for (pkt, _) in held.drain(..) {
                e.on_udp_packet_stamped(&pkt, t_ns);
            }
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if t_ms > 0 && t_ms % 1000 == 0 {
            let _ = e.events();
        }
    }

    let st = &e.stats()[0];
    assert_eq!(st.underruns, 0, "125ms 冷启动遇 110ms 尖峰不得欠载");
    assert_eq!(st.overruns, 0, "125ms 冷启动遇 110ms 尖峰不得溢出");
    assert!(
        st.target_ms >= 120.0,
        "记忆水位在保持期内应维持在 ~125ms，实际 {}ms",
        st.target_ms
    );
}

#[test]
fn auto_seeded_target_decays_smoothly_on_clean_wired_link() {
    // 从 125ms 记忆冷启动切到纯平稳低抖动有线网：保持期满后必须缓慢平滑回落至低延迟，
    // 不能永久锁死在 125ms，且全程 0 欠载 0 溢出。
    let (mut e, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    e.seed_auto_target_ms(125.0);

    let mut out = vec![0.0f32; 480 * 2]; // 10ms 回调粒度
    let mut rng = XorShift::new(0xBEEF_4321);
    let base = 10_000_000u64;
    // 5s 预热 + 180s 保持 + 250s 按 0.5ms/s 衰减 + 15s 余量 = 450s
    let total_ms = 450_000u64;
    let mut seq = 0u32;
    let mut next_pkt_ns = base;

    for t_ms in (0..total_ms).step_by(10) {
        let t_ns = base + t_ms * 1_000_000;
        while next_pkt_ns <= t_ns {
            let jitter_ns = (rng.f64() * 500_000.0) as u64; // 0..0.5ms
            let pkt = audio_pkt(1, seq, next_pkt_ns, &[0.1f32; SAMPLES_PER_PKT]);
            e.on_udp_packet_stamped(&pkt, next_pkt_ns + jitter_ns);
            seq += 1;
            next_pkt_ns += STEP_NS;
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        if t_ms > 0 && t_ms % 1000 == 0 {
            let _ = e.events();
        }
    }

    let st = &e.stats()[0];
    assert_eq!(st.underruns, 0, "平滑衰减过程不得欠载");
    assert_eq!(st.overruns, 0, "平滑衰减过程不得溢出");
    assert!(
        st.target_ms <= 25.0,
        "平稳有线网持续无尖峰后应自然回落到低延迟（≤25ms），实际 {}ms",
        st.target_ms
    );
    assert_eq!(
        e.learned_auto_target_ms(),
        Some(AUTO_START_MS),
        "可持久化记忆水位应随衰减回落到下限 {AUTO_START_MS}ms"
    );
}

#[test]
fn auto_same_session_reconnect_preserves_learned_target() {
    // 同一 ReceiverEngine 会话内同源断线重连（release_source → 新流加入），
    // 不得把已学到/注入的自动档水位硬重置回 20ms。
    let (mut e, mut rt) = ReceiverEngine::new(cfg_auto(AUTO_START_MS));
    e.seed_auto_target_ms(120.0);

    let mut out = vec![0.0f32; SEG_FRAMES * 2];
    e.on_udp_packet_stamped(
        &audio_pkt(1, 0, 1_000_000, &[0.1; SAMPLES_PER_PKT]),
        1_000_000,
    );
    rt.mix_into(&mut out);
    assert!((rt.slots[0].target_ms - 120.0).abs() < 0.01);

    e.release_source(1);
    e.on_udp_packet_stamped(
        &audio_pkt(2, 0, 2_000_000, &[0.1; SAMPLES_PER_PKT]),
        2_000_000,
    );
    rt.mix_into(&mut out);
    assert!(
        (rt.slots[0].target_ms - 120.0).abs() < 0.01,
        "同会话重连应沿用 120ms 记忆水位，实际 {}ms",
        rt.slots[0].target_ms
    );
}

#[test]
fn fixed_tiers_ignore_auto_seed_completely() {
    // 固定档（15/40/85）完全不受自动档记忆注入影响。
    for tier in [15.0f32, 40.0, 85.0] {
        let (mut e, mut rt) = ReceiverEngine::new(cfg(tier));
        e.seed_auto_target_ms(125.0);
        assert_eq!(e.learned_auto_target_ms(), None);

        let mut out = vec![0.0f32; SEG_FRAMES * 2];
        e.on_udp_packet_stamped(
            &audio_pkt(1, 0, 1_000_000, &[0.1; SAMPLES_PER_PKT]),
            1_000_000,
        );
        rt.mix_into(&mut out);
        let st = &e.stats()[0];
        assert!(
            (st.target_ms - tier).abs() < 0.01,
            "固定档 {tier}ms 不得受记忆注入影响，实际 {}ms",
            st.target_ms
        );
    }
}

#[test]
fn dtx_resume_burst_does_not_count_overruns_while_live_burst_does() {
    let (mut rx, mut rt) = ReceiverEngine::new(cfg(20.0));
    let mut tx = SenderEngine::new(cfg(20.0), 1);
    let chunk_frames = 480usize; // 10ms
    let tone: Vec<f32> = (0..chunk_frames * 2)
        .map(|i| if i % 2 == 0 { 0.25 } else { -0.25 })
        .collect();
    let silent = vec![0.0f32; chunk_frames * 2];
    let mut out = vec![0.0f32; chunk_frames * 2];
    let mut ts = 1_000_000u64;

    // 1) 正常起播并稳定运行 1s。
    for _ in 0..100 {
        for pkt in tx.push_pcm(&tone, ts) {
            rx.on_udp_packet_stamped(&pkt, ts);
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        ts += 10_000_000;
    }
    assert!(rt.slots[0].active);
    assert!(rt.slots[0].ever_played);
    assert_eq!(rx.stats()[0].overruns, 0);

    // 2) 连续 4s 静音进入 DTX 静音待机，RT 排空但无欠载。
    for _ in 0..400 {
        for pkt in tx.push_pcm(&silent, ts) {
            rx.on_udp_packet_stamped(&pkt, ts);
        }
        out.fill(0.0);
        rt.mix_into(&mut out);
        ts += 10_000_000;
    }
    assert!(tx.is_dtx_silent());
    assert!(!rt.slots[0].active);
    assert!(!rt.slots[0].ever_played);
    assert_eq!(rx.stats()[0].underruns, 0);

    // 3) 长静音恢复时一次性涌入 120ms 突发（远超 target + BURST_MARGIN_MS）：
    //    应按冷启动预缓冲定位（计入 preroll_discards），不得误计入 overruns。
    for _ in 0..12 {
        for pkt in tx.push_pcm(&tone, ts) {
            rx.on_udp_packet_stamped(&pkt, ts);
        }
        ts += 10_000_000;
    }
    out.fill(0.0);
    rt.mix_into(&mut out);
    assert!(rt.slots[0].active);
    assert!(rt.slots[0].ever_played);
    assert!(
        rt.slots[0].preroll_discards > 0,
        "DTX 恢复突发应触发预缓冲裁剪"
    );
    let st_after_resume = &rx.stats()[0];
    assert_eq!(
        st_after_resume.overruns, 0,
        "DTX 恢复首个冷启动突发不得误计入 overruns"
    );
    assert_eq!(st_after_resume.underruns, 0);

    // 4) 活流态下再次注入 120ms 突发：必须正常触发裁剪并计入 overruns。
    for _ in 0..12 {
        for pkt in tx.push_pcm(&tone, ts) {
            rx.on_udp_packet_stamped(&pkt, ts);
        }
        ts += 10_000_000;
    }
    out.fill(0.0);
    rt.mix_into(&mut out);
    assert!(
        rx.stats()[0].overruns > 0,
        "活流态连续突发必须正常计入 overruns"
    );
}
