//! Receiver engine: non-RT packet ingest/control plane and RT mixer handle.

use std::collections::VecDeque;
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};

use rtrb::RingBuffer;
use rubato::Resampler;

use super::diagnostics::{
    CB_COUNT, CB_LAST_FRAMES, CB_MAX_FRAMES, CB_OVER_TARGET, FILL_ITERS, RES_ERR_COUNT, now_ns,
};
use super::source::{PktMsg, SlotInfo, SlotShared, SourceRt};
use super::{
    AUTO_BOOST_MS, AUTO_DECAY_HOLD_S, AUTO_DEFICIT_CAP_MS, AUTO_DOWN_MS_PER_S,
    AUTO_ELASTIC_DOWN_MS_PER_S, AUTO_ELASTIC_HOLD_S, AUTO_ELASTIC_LOSS_PCT,
    AUTO_ELASTIC_LOSS_TICKS, AUTO_ELASTIC_MAX_MS, AUTO_ELASTIC_UNDERRUN_TRIGGER, AUTO_HEADROOM_MS,
    AUTO_K, AUTO_MAX_MS, AUTO_MIN_MS, AUTO_REBASE_MS, AUTO_RETUNE_MS, AUTO_SPAN_WINDOW,
    AUTO_SPIKE_DOWN_MS_PER_S, AUTO_SPIKE_HOLD_S, AUTO_TICK_S, AUTO_WARMUP_MS, BURST_MARGIN_MS,
    CATCHUP_MAX_MS, CTRL_ERR_TAU_S, GAIN_MAX_DB, GAIN_MIN_DB, GRACE_FRAMES, HIGH_WATER_MARGIN_MS,
    LEVEL_FLOOR_POWER, PLC_FADE_IN_FRAMES, REORDER_WINDOW, RING_PKTS, SAMPLES_PER_PKT, SEG_FRAMES,
    SR, clamp_target_ms, frames_from_ms, span_peak_to_peak_ms,
};
use crate::packet::{FLAG_DTX_SILENCE, PacketHeader};
use crate::types::{EngineConfig, EngineEvent, MAX_SOURCES, SourceId, SourceStats};

/// RT 端句柄：仅 `mix_into`（播放回调线程独占）。
pub struct ReceiverRt {
    consumer: rtrb::Consumer<PktMsg>,
    pub(super) shared: Arc<Vec<SlotShared>>,
    pub(super) slots: Box<[SourceRt]>,
}

impl ReceiverRt {
    /// 播放回调（RT 线程）调用：混音写进 out（f32 交错，长度=帧数×2）。
    /// 只做 `out[i] += …`，绝不写 0/清空——调用方负责预清零；无锁、无分配。
    pub fn mix_into(&mut self, out: &mut [f32]) {
        let frames = out.len() / 2;
        // 诊断：记下平台实际要求的每次帧数（回调粒度）。
        // 平板异常的关键分辨点：回调若远大于缓冲深度，
        // 单次回调内就会把 ready 抽空（表现为 underruns 持续增长）。
        CB_COUNT.fetch_add(1, Ordering::Relaxed);
        CB_LAST_FRAMES.store(frames as u32, Ordering::Relaxed);
        CB_MAX_FRAMES.fetch_max(frames as u32, Ordering::Relaxed);
        let mut over_target = false;
        for (s, sh) in self.slots.iter().zip(self.shared.iter()) {
            sh.cb_count.fetch_add(1, Ordering::Relaxed);
            sh.cb_frames.store(frames as u32, Ordering::Relaxed);
            if frames > s.target_frames {
                over_target = true;
            }
        }
        if over_target {
            CB_OVER_TARGET.fetch_add(1, Ordering::Relaxed);
        }
        // 在排空环之前同步自适应目标：大尖峰刚结束、突发包涌入的同一回调即可用新目标
        // 计算突发保护上限，避免刚抬高的目标还没生效就被旧上限把有效音频裁掉。
        self.sync_auto_target();
        self.drain_ring();
        if frames == 0 {
            return;
        }
        self.update_control(frames as f64 / SR);
        let mut pos = 0;
        while pos < frames {
            let n = (frames - pos).min(SEG_FRAMES);
            self.mix_segment(out, pos, n);
            pos += n;
        }
        self.publish_stats();
    }

    /// 同步非 RT 控制器算出的自适应目标到 RT 槽位。
    fn sync_auto_target(&mut self) {
        for (s, sh) in self.slots.iter_mut().zip(self.shared.iter()) {
            if sh.epoch.load(Ordering::Relaxed) == 0 || !s.auto_target {
                continue;
            }
            let want = f32::from_bits(sh.target_req_bits.load(Ordering::Relaxed));
            if want > 0.0 {
                let capped = want.min(s.max_target_ms);
                if (capped - s.target_ms).abs() >= AUTO_RETUNE_MS {
                    s.drift.reset();
                    s.err_filt_ms = 0.0;
                }
                if (capped - s.target_ms).abs() > 0.01 {
                    s.target_ms = capped;
                    s.target_frames = frames_from_ms(capped);
                }
            }
        }
    }

    pub(super) fn drain_ring(&mut self) {
        while let Ok(pkt) = self.consumer.pop() {
            let idx = pkt.slot as usize;
            if idx >= self.slots.len() {
                continue;
            }
            let sh = &self.shared[idx];
            let s = &mut self.slots[idx];
            let epoch = sh.epoch.load(Ordering::Relaxed);
            if epoch != s.epoch_seen {
                let init_auto = if s.auto_target && epoch != 0 {
                    let req = f32::from_bits(sh.target_req_bits.load(Ordering::Relaxed));
                    (req > 0.0).then_some(req)
                } else {
                    None
                };
                s.reset(epoch, init_auto);
                if epoch == 0 {
                    // 槽位已回收前滞留的旧包，丢弃。
                    continue;
                }
            }
            // 槽位复用：环里可能还压着上一代流的包（RT 停顿/批量排空时常见）。
            // 只按到达序混音会把旧音频混进新流，按 epoch 丢弃。
            if pkt.epoch != s.epoch_seen {
                continue;
            }
            // 突发保护（2026-10-28 现场裁定 + 21:12 修正）：链路停顿
            // （Wi-Fi 扫描/省电）或播放回调晚启动时，几百毫秒的旧包会在几毫秒
            // 内涌入。此时必须**保留最新音频**（直播沿）、从队首裁掉旧数据：
            // 若保留旧包，等于播放"旧 40ms + 内容跳变"，听感是丢掉一大段。
            let cap = s.target_frames;
            let incoming = pkt.frames as usize;
            if s.level_frames() + incoming > cap + frames_from_ms(BURST_MARGIN_MS) {
                let over = (s.level_frames() + incoming).saturating_sub(cap);
                // 只统计**真正裁掉**的帧：`over` 是按总水位（fifo+ready+重采样器
                // 滞留）算出来的，fifo 可能没有这么多帧可裁（ready 里的是已重采样
                // 的输出，不能在这里丢）。按 over 记账会把“溢出”虚报成上万帧。
                let mut dropped = 0usize;
                for _ in 0..over {
                    if s.fifo.pop_front().is_none() {
                        break;
                    }
                    s.fifo.pop_front();
                    dropped += 1;
                }
                // 还没开始播放就裁掉的积压 = 预缓冲回收（播放设备打开慢
                // 造成的启动积压），不是抖动缓冲溢出。分开记账，避免每次启动
                // 都记一笔几百毫秒的"溢出"。
                if s.ever_played {
                    s.overruns += dropped as u64;
                } else {
                    s.preroll_discards += dropped as u64;
                }
            }
            for f in 0..incoming {
                if s.fifo.len() + 2 > s.fifo_cap_samples {
                    // 容量兜底：仍丢最老一帧（协议 §3）。
                    s.fifo.pop_front();
                    s.fifo.pop_front();
                    if s.ever_played {
                        s.overruns += 1;
                    } else {
                        s.preroll_discards += 1;
                    }
                }
                s.fifo.push_back(pkt.samples[f * 2]);
                s.fifo.push_back(pkt.samples[f * 2 + 1]);
            }
        }
    }

    /// PI 更新（每次回调一次）：在排空环之后、填充/播放之前测水位并快照，
    /// 统计发布同口径，保证全周期相位一致。
    fn update_control(&mut self, dt_s: f64) {
        for (s, sh) in self.slots.iter_mut().zip(self.shared.iter()) {
            if sh.epoch.load(Ordering::Relaxed) == 0 {
                continue;
            }
            let dormant_epoch = sh.dormant_epoch.load(Ordering::Relaxed);
            if dormant_epoch != 0 && dormant_epoch == s.epoch_seen {
                continue;
            }
            s.measured_frames = s.level_frames();
            if !s.active {
                continue;
            }
            // 误差 = 目标 − 实际（协议 §3 方向），先经一阶低通滤除 10–25ms 攒包锯齿，
            // 再送入 PI 与高水位硬回拉判据。
            let raw_err_ms = (s.target_frames as f64 - s.measured_frames as f64) / (SR / 1000.0);
            let alpha = dt_s / (CTRL_ERR_TAU_S + dt_s);
            s.err_filt_ms += alpha * (raw_err_ms - s.err_filt_ms);

            // Hard high-watermark correction (see HIGH_WATER_MARGIN_MS):
            // 仅当持续高水位（滤波误差也超过 HIGH_WATER_MARGIN_MS，如真机 >1% 时钟差）
            // 或瞬时越过 BURST_MARGIN_MS 时才硬裁队首，避免单个 Wi-Fi 突发峰触发 +960 帧误裁。
            let high = s.target_frames + frames_from_ms(HIGH_WATER_MARGIN_MS);
            let burst_high = s.target_frames + frames_from_ms(BURST_MARGIN_MS);
            if s.measured_frames > high
                && (-s.err_filt_ms > HIGH_WATER_MARGIN_MS as f64 || s.measured_frames > burst_high)
            {
                let drop =
                    (s.measured_frames - s.target_frames).min(frames_from_ms(CATCHUP_MAX_MS));
                // 同 drain_ring：只统计真正裁掉的帧。
                let mut dropped = 0usize;
                for _ in 0..drop {
                    if s.fifo.pop_front().is_none() {
                        break;
                    }
                    s.fifo.pop_front();
                    dropped += 1;
                }
                s.overruns += dropped as u64;
                s.measured_frames = s.level_frames();
                s.err_filt_ms = (s.target_frames as f64 - s.measured_frames as f64) / (SR / 1000.0);
            }
            let ff_ppm = f32::from_bits(sh.drift_ff_bits.load(Ordering::Relaxed));
            let ratio = s.drift.update(s.err_filt_ms as f32, dt_s as f32, ff_ppm);
            s.ratio = ratio;
            // 诊断透出：这三个量能直接区分“误差方向反了”与“积分器饱和”。
            sh.ctrl_err_bits
                .store((s.err_filt_ms as f32).to_bits(), Ordering::Relaxed);
            sh.ctrl_integ_bits
                .store(s.drift.integ.to_bits(), Ordering::Relaxed);
            // 钳位修复后请求值理论上恒在 rubato 允许域内；一旦仍被拒绝（比率会
            // 冻结在旧值）必须可见，计入 RES_ERR。
            if s.resampler.set_resample_ratio(ratio, false).is_err() {
                RES_ERR_COUNT.fetch_add(1, Ordering::Relaxed);
            }
        }
    }

    fn mix_segment(&mut self, out: &mut [f32], pos: usize, n: usize) {
        for (s, sh) in self.slots.iter_mut().zip(self.shared.iter()) {
            if sh.epoch.load(Ordering::Relaxed) == 0 {
                continue;
            }
            let dormant_epoch = sh.dormant_epoch.load(Ordering::Relaxed);
            if dormant_epoch != 0 && dormant_epoch == s.epoch_seen {
                continue;
            }
            s.fill_ready(n);
            // 起播门槛必须用**本槽位当前生效的目标**：自适应会在会话中把它抬到
            // 60ms，若仍按构造时的起点（如 20ms）起播，一次欠载重缓冲后缓冲只
            // 回到 20ms，下次同样的停顿照样抽穿 —— 即“欠载↔重缓冲”循环。
            let target = s.target_frames;
            s.play_segment(&mut out[pos * 2..pos * 2 + n * 2], sh, target);
        }
    }

    /// 把 RT 侧观测批量发布到共享原子（每回调一次，RT 全部为 store，无 RMW）。
    fn publish_stats(&mut self) {
        for (s, sh) in self.slots.iter_mut().zip(self.shared.iter()) {
            if sh.epoch.load(Ordering::Relaxed) == 0 {
                continue;
            }
            sh.target_ms_bits
                .store(s.target_ms.to_bits(), Ordering::Relaxed);

            let level_frames = s.measured_frames as u32;
            sh.level_frames.store(level_frames, Ordering::Relaxed);
            // 非 RT 端的"环满丢弃"据此区分预缓冲回收与真实丢音。
            sh.playing.store(s.ever_played, Ordering::Relaxed);
            sh.drift_ppm_bits
                .store(((s.ratio - 1.0) as f32 * 1e6).to_bits(), Ordering::Relaxed);
            // 每次发布重申 dormancy（携带声明时 epoch）：陈旧声明对新 epoch 自动失效，
            // 也避免一次性置位与非 RT 回收竞态。
            // DTX 静音保活包到达时清零 silent_frames：只要对端 1Hz 保活不断，槽位
            // 保持存活；若对端真失联，5s 后仍正常触发 dormancy 回收。
            let dtx_seq = sh.dtx_keepalive_seq.load(Ordering::Relaxed);
            if dtx_seq != s.dtx_keepalive_seen {
                s.dtx_keepalive_seen = dtx_seq;
                s.silent_frames = 0;
                if !s.active {
                    s.ever_played = false;
                }
            }
            if s.silent_frames >= GRACE_FRAMES {
                sh.dormant_epoch.store(s.epoch_seen, Ordering::Relaxed);
            } else {
                sh.dormant_epoch.store(0, Ordering::Relaxed);
            }
            if s.active {
                // 只在激活期更新抖动估计：预缓冲爬坡不是抖动。
                let lvl_ms = level_frames as f64 / (SR / 1000.0);
                s.mean_ms += 0.05 * (lvl_ms - s.mean_ms);
                s.mad_ms += 0.05 * ((lvl_ms - s.mean_ms).abs() - s.mad_ms);
                sh.jitter_mad_bits
                    .store((s.mad_ms as f32).to_bits(), Ordering::Relaxed);
            }
            if s.sq_cnt > 0 {
                let mean_sq = s.sq_acc / s.sq_cnt as f64;
                s.sq_acc = 0.0;
                s.sq_cnt = 0;
                s.sq_ewma = if s.sq_seen {
                    s.sq_ewma + 0.05 * (mean_sq - s.sq_ewma)
                } else {
                    s.sq_seen = true;
                    mean_sq
                };
                // 静音期 EWMA 会持续指数衰减，若不加下限会滑进 f64 次正规数，
                // dBFS 就出现 -3230 这种不可能的值（现场日志）。钳在
                // LEVEL_FLOOR_POWER（≈-120dBFS）以下即视为静音。
                if s.sq_ewma < LEVEL_FLOOR_POWER {
                    s.sq_ewma = 0.0;
                }
            }
            if !s.active && sh.dtx_silent.load(Ordering::Relaxed) {
                s.sq_ewma = 0.0;
            }
            let dbfs = if s.sq_seen && s.sq_ewma > 0.0 {
                (10.0 * s.sq_ewma.log10()) as f32
            } else {
                -120.0
            };
            sh.level_dbfs_bits.store(dbfs.to_bits(), Ordering::Relaxed);
            sh.underruns.store(s.underruns, Ordering::Relaxed);
            sh.overruns.store(s.overruns, Ordering::Relaxed);
        }
    }
}

/// 接收端引擎（非 RT 端：网络线程独占，Send 非 Sync）。
pub struct ReceiverEngine {
    cfg: EngineConfig,
    /// 自动档记忆/注入的起步水位（ms，夹紧在 `[AUTO_START_MS, AUTO_ELASTIC_MAX_MS]`）。
    /// 仅在 `cfg.auto_target == true` 时使用；固定档位始终为 `None`。
    auto_seed_ms: Option<f32>,
    pub(super) shared: Arc<Vec<SlotShared>>,
    pub(super) producer: rtrb::Producer<PktMsg>,
    pub(super) slots: Box<[SlotInfo]>,
    events: VecDeque<EngineEvent>,
}

impl ReceiverEngine {
    /// 构造并返回 (非 RT 引擎, RT 混音器)。两句柄经 SPSC 环 + 原子量通信。
    pub fn new(cfg: EngineConfig) -> (Self, ReceiverRt) {
        let target_ms = clamp_target_ms(cfg.jitter_target_ms);
        let auto_target = cfg.auto_target;
        let initial_seed = (auto_target && target_ms > super::AUTO_START_MS)
            .then(|| target_ms.clamp(super::AUTO_START_MS, AUTO_ELASTIC_MAX_MS));
        let start_ms = initial_seed.unwrap_or(target_ms);
        let shared: Arc<Vec<SlotShared>> =
            Arc::new((0..MAX_SOURCES).map(|_| SlotShared::default()).collect());
        for sh in shared.iter() {
            // 静音电平不是 0dBFS：原子零值会被误读成满电平。
            sh.level_dbfs_bits
                .store((-120.0f32).to_bits(), Ordering::Relaxed);
        }
        let (producer, consumer) = RingBuffer::new(RING_PKTS);
        let mut slots: Box<[SlotInfo]> = (0..MAX_SOURCES).map(|_| SlotInfo::new()).collect();
        for s in slots.iter_mut() {
            // 控制器起点 = 配置的目标（用户可能选的是 40/85，或自动档注入的记忆水位），
            // 否则第一次 tick 会把用户的选择拉回固定的 20ms。
            if let Some(seeded) = initial_seed {
                s.apply_auto_seed(seeded);
            } else {
                s.start_ms = target_ms;
                s.auto_target_ms = target_ms;
            }
        }
        let engine = Self {
            shared: Arc::clone(&shared),
            producer,
            slots,
            events: VecDeque::new(),
            cfg,
            auto_seed_ms: initial_seed,
        };
        if auto_target {
            // 起点就是控制器的初始目标；先写入请求位，
            // 免得 RT 第一帧拿到 0 而跳回默认。
            for sh in shared.iter() {
                sh.target_req_bits
                    .store(start_ms.to_bits(), Ordering::Relaxed);
                sh.target_ms_bits
                    .store(start_ms.to_bits(), Ordering::Relaxed);
            }
        }
        let rt = ReceiverRt {
            consumer,
            shared,
            slots: (0..MAX_SOURCES)
                .map(|_| SourceRt::new(start_ms, auto_target))
                .collect(),
        };
        (engine, rt)
    }

    /// 注入自动档冷启动记忆水位（ms），夹紧在 `[AUTO_START_MS, AUTO_ELASTIC_MAX_MS]`（20–150ms）。
    ///
    /// 固定档（`auto_target == false`）或非有限值时静默忽略，绝不影响固定档行为。
    /// RT 槽位已在构造时按 `AUTO_ELASTIC_MAX_MS` 静态预分配，本方法零 RT 分配。
    pub fn seed_auto_target_ms(&mut self, target_ms: f32) {
        if !self.cfg.auto_target || !target_ms.is_finite() {
            return;
        }
        let seeded = target_ms.clamp(super::AUTO_START_MS, AUTO_ELASTIC_MAX_MS);
        self.auto_seed_ms = Some(seeded);
        for (s, sh) in self.slots.iter_mut().zip(self.shared.iter()) {
            if !s.joined {
                s.apply_auto_seed(seeded);
                sh.target_req_bits
                    .store(seeded.to_bits(), Ordering::Relaxed);
                sh.target_ms_bits.store(seeded.to_bits(), Ordering::Relaxed);
            }
        }
    }

    /// 返回当前自动档学到的可持久化目标水位（ms），夹紧在 `[AUTO_START_MS, AUTO_ELASTIC_MAX_MS]`。
    /// 固定档或尚未学习/注入时返回 `None`。
    pub fn learned_auto_target_ms(&self) -> Option<f32> {
        if !self.cfg.auto_target {
            return None;
        }
        self.auto_seed_ms
    }

    pub fn cfg(&self) -> &EngineConfig {
        &self.cfg
    }

    /// 网络线程喂入收到的 UDP 包（含头）。非法包静默丢弃（解析容错，不 panic）。
    ///
    /// 时间戳在这里取（=出队时刻）。能拿到 socket 接收时刻的调用方应改用
    /// [`Self::on_udp_packet_stamped`]，否则宿主线程的排空节拍会被算进网络抖动。
    pub fn on_udp_packet(&mut self, buf: &[u8]) {
        self.on_udp_packet_stamped(buf, now_ns());
    }

    /// 带**到达时间戳**的入口：`arrival_ns` 必须是 socket 收到包那一刻取的
    /// [`now_ns()`]。
    ///
    /// 为什么必须由调用方给：接收端把 UDP 收包线程与引擎所属线程分开（宿主装配），
    /// 中间隔着 mpsc。若在引擎侧才取时间，线程唤醒与批量排空的延迟会整段变成
    /// “到达间隔”——抖动估计把**调度噪声**当成网络抖动。socket 侧打戳之后，
    /// 估计器只看见链路本身。
    ///
    /// 同一时间戳也用于端到端仿真（虚拟时钟），两条路径共用同一份实现。
    pub fn on_udp_packet_stamped(&mut self, buf: &[u8], arrival_ns: u64) {
        let Ok((h, payload)) = PacketHeader::decode_packet(buf) else {
            return;
        };
        if h.flags & FLAG_DTX_SILENCE != 0 {
            let Some(slot) = self.slot_for(h.stream_id) else {
                return;
            };
            self.on_dtx_silence(slot, &h);
            return;
        }
        let mut msg = PktMsg {
            slot: 0,
            // 真正的代数在 `deliver` 里按槽位写入（解码时还不知道落哪个槽）。
            epoch: 0,
            seq: h.seq,
            frames: h.frames,
            samples: [0.0; SAMPLES_PER_PKT],
        };
        for (i, b4) in payload.as_chunks::<4>().0.iter().enumerate() {
            debug_assert!(i < SAMPLES_PER_PKT, "decode 限定 frames ≤ 120");
            let v = f32::from_le_bytes(*b4);
            // 清洗：非有限值置 0，防恶意/损坏包毒化混音输出。
            msg.samples[i] = if v.is_finite() { v } else { 0.0 };
        }
        let Some(slot) = self.slot_for(h.stream_id) else {
            return;
        };
        if self.slots[slot].dtx_silent {
            self.slots[slot].dtx_silent = false;
            self.shared[slot].dtx_silent.store(false, Ordering::Relaxed);
        }
        msg.slot = slot as u8;
        self.observe_network_at(slot, &h, arrival_ns);
        self.admit(slot, msg);
    }

    /// 发送端 DTX 静音省电保活包处理：
    /// - 保持槽位存活（递增 `dtx_keepalive_seq` 复位 RT 静默计数）；
    /// - 标记 `dtx_silent` 避免 RT 缓冲自然排空时误计欠载；
    /// - 同步 seq 但不计 `delivered`/`lost`；
    /// - 复位 `prev_arrival_ns` 与前馈分桶（保留已学到的 `ff_ppm` 与 `rel_ready`），
    ///   防止恢复首包把整段静音间隔误算成网络抖动或漂移尖峰。
    fn on_dtx_silence(&mut self, slot: usize, h: &PacketHeader) {
        {
            let info = &mut self.slots[slot];
            info.dtx_silent = true;
            info.prev_arrival_ns = None;
            info.reset_ff_buckets();
        }
        if !self.slots[slot].have_seq {
            self.slots[slot].have_seq = true;
            self.slots[slot].next_seq = h.seq.wrapping_add(1);
        } else {
            let d = h.seq.wrapping_sub(self.slots[slot].next_seq);
            if d < u32::MAX / 2 {
                self.flush_stash(slot);
                for e in self.slots[slot].stash.iter_mut() {
                    if let Some(m) = e
                        && m.seq.wrapping_sub(h.seq) > u32::MAX / 2
                    {
                        *e = None;
                    }
                }
                self.slots[slot].next_seq = h.seq.wrapping_add(1);
            }
        }
        let sh = &self.shared[slot];
        sh.dtx_silent.store(true, Ordering::Relaxed);
        sh.dtx_keepalive_seq.fetch_add(1, Ordering::Relaxed);
    }

    /// 网络侧抖动观测 + 自适应目标水位控制器。
    ///
    /// RFC 3550 的做法：对每个包算
    /// `D = (到达时间差) − (发送时间戳差)`，再 `J += (|D| − J)/16`。
    /// 相减把两端时钟偏移消掉了，剩下的就是网络侧抖动。
    ///
    /// `now_ns` 由调用方注入（真实路径取单调时钟，仿真路径取虚拟时钟），
    /// 控制器因此可以被确定性测试，不依赖真实 sleep。
    pub(super) fn observe_network_at(&mut self, slot: usize, h: &PacketHeader, now_ns: u64) {
        let info = &mut self.slots[slot];

        // 相对延迟累积：每包 r += (到达间隔 − capture_ts 间隔)。
        //
        //     r_i = (arrival_i − arrival_0) − (capture_i − capture_0)
        //
        // 相减消掉两端时钟偏差，只剩网络侧的相对延迟。
        // **峰峰值**（max − min）就是这段时间里缓冲最深被抽掉多少——
        // 正是目标水位要覆盖的量。
        //
        // 为什么不能用逐包 |D| 的平均/百分位：攒包时一个批次里
        // 同时产生“+17.5ms 缺口”和“−17.5ms 密集到达”，|D| 把两边都算成偏差，
        // 峰峰值只算净位移——实测旧方法把 3ms RTT 局域网推到 58ms。
        let mut fresh = false;
        // 本包是否完成了一次前馈重算（每 FF_RECOMPUTE_EVERY 包一次）。
        let mut ff_fresh = false;
        // 注意：不要用 `prev_capture_ns != 0` 当“已初始化”判据。
        // capture_ts 为 0 是完全合法的发送端时间戳（合成源、以 0 起算的时钟），
        // 一旦首包恰好是 0，判据永远为假 → 此后所有包都不出样本 →
        // 自适应控制器整个失效（目标停在起点，欠载也不会抬）。实测复现。
        // 两者总是成对写入，`prev_arrival_ns.is_some()` 就足以表示“有基准”。
        if let Some(prev_arr) = info.prev_arrival_ns
            && h.capture_ts_ns > info.prev_capture_ns
        {
            let d_arr = now_ns.saturating_sub(prev_arr) as f64;
            let d_cap = (h.capture_ts_ns - info.prev_capture_ns) as f64;
            info.rel_delay_frames += (d_arr - d_cap) * SR / 1.0e9;

            // 频差重基准：累计量会因两端晶振频率差单向漂移（见 AUTO_REBASE_MS）。
            // 平移后窗口内的相对形状不变，峰峰值不受影响。
            let limit = AUTO_REBASE_MS as f64 * SR / 1000.0;
            if info.rel_delay_frames.abs() > limit {
                let shift = info.rel_delay_frames.round() as i32;
                for v in info.span_ring.iter_mut() {
                    *v = v.saturating_sub(shift);
                }
                info.rel_delay_frames -= shift as f64;
            }

            // 预热：首包后 AUTO_WARMUP_MS 内不出样本。
            //
            // 开局那几包的到达间隔受进程启动、缓冲填充影响，会产生
            // 百毫秒级的假尖峰（实测开局 jitter 144ms），把目标顶到上限后
            // 要好几十秒才能慢降回来。
            if info.rel_warmup == 0 {
                info.rel_warmup_ts = now_ns;
            }
            info.rel_warmup += 1;
            let warm = now_ns.saturating_sub(info.rel_warmup_ts) > AUTO_WARMUP_MS * 1_000_000;
            if warm && !info.rel_ready {
                // 预热结束的一瞬间：**把累积量归零并清空窗口**。
                //
                // 预热期间 rel_delay_frames 一直在累加，里面装着启动瞬态的全部偏移；
                // 若直接拿它当第一个样本，峰峰值会被这个偏移撞到百毫秒级
                // （实测 139ms），把目标顶到上限。归零后只看稳态的真实波动。
                info.rel_delay_frames = 0.0;
                info.span_pos = 0;
                info.span_len = 0;
                info.reset_ff_buckets();
                info.rel_ready = true;
            }
            if info.rel_ready {
                // 单样本截断：真断档不该把常态水位永久拉满。
                let cap = AUTO_DEFICIT_CAP_MS as f64 * SR / 1000.0;
                let capped = info.rel_delay_frames.clamp(-cap, cap) as i32;
                info.span_ring[info.span_pos] = capped;
                info.span_pos = (info.span_pos + 1) % AUTO_SPAN_WINDOW;
                if info.span_len < AUTO_SPAN_WINDOW {
                    info.span_len += 1;
                }
                // 漂移前馈采样：按采集时间分 0.5s 桶取下包络（最小相对延迟）求斜率，
                // 避免 WASAPI 10ms / Wi-Fi A-MPDU 攒包使逐包间隔偏置到 +10000ppm。
                if info.observe_ff_sample(now_ns, h.capture_ts_ns) {
                    ff_fresh = true;
                }
            }
            fresh = true;
            // 基准只跟着「capture 时间前进」的包走。
            info.prev_arrival_ns = Some(now_ns);
            info.prev_capture_ns = h.capture_ts_ns;
        } else if info.prev_arrival_ns.is_none()
            // 回绕安全写法：capture_ts 来自网络包（内容不可信），不得对它做裸加法
            // （u64::MAX 附近的值在 debug 构建会溢出 panic，release 静默回绕）。
            || info.prev_capture_ns.wrapping_sub(h.capture_ts_ns) > 1_000_000_000
        {
            // 首包，或发送端时钟重置（同槽位重连、capture_ts 大幅回退）：
            // 重取基准，避免此后所有包都因“时间戳未前进”被永久跳过。
            info.prev_arrival_ns = Some(now_ns);
            info.prev_capture_ns = h.capture_ts_ns;
            info.reset_ff_buckets();
        }
        // 其余情况 = 乱序或重复包：既不产生样本，也**不回拨基准**。
        //
        // 之前这里无条件写回 prev_arrival/prev_capture，乱序包会把基准拨回更早的
        // capture_ts（重复包则是同一时间戳配更晚的到达时刻），随后那包算出的
        // “缺口”是假的。实测：1% 重复包就把峰峰值顶到 6ms，且偏移会随时间累积；
        // 乱序则留下一次性的常数偏移。两者都不是抖动，不该抬高水位。

        if ff_fresh {
            let ff = info.ff_ppm;
            self.shared[slot]
                .drift_ff_bits
                .store(ff.to_bits(), Ordering::Relaxed);
        }
        if !fresh {
            info.last_ctrl_ns = now_ns;
            return;
        }

        // 控制器以 AUTO_TICK_S 为节拍（由包到达驱动，不另开线程）。
        let elapsed = now_ns.saturating_sub(info.last_ctrl_ns);
        if info.last_ctrl_ns != 0 && (elapsed as f32) < AUTO_TICK_S * 1.0e9 {
            return;
        }
        let dt_s = if info.last_ctrl_ns == 0 {
            AUTO_TICK_S
        } else {
            ((elapsed as f32) / 1.0e9).clamp(AUTO_TICK_S, 1.0)
        };
        info.last_ctrl_ns = now_ns;

        // 抖动估计 = 窗口内赤字的峰峰值（ms）。
        info.jitter_net_ms = span_peak_to_peak_ms(&info.span_ring, info.span_len);
        self.shared[slot]
            .jitter_net_bits
            .store(info.jitter_net_ms.to_bits(), Ordering::Relaxed);
        if !self.cfg.auto_target {
            return;
        }

        // 区间丢包率：用于判定持续高丢包弱网态，决定是否临时放宽上限。
        let d_deliv = info.delivered.saturating_sub(info.prev_tick_delivered);
        let d_lost = info.lost.saturating_sub(info.prev_tick_lost);
        info.prev_tick_delivered = info.delivered;
        info.prev_tick_lost = info.lost;
        let d_total = d_deliv + d_lost;
        let high_loss =
            d_total >= 4 && (d_lost as f32 * 100.0 / d_total as f32) >= AUTO_ELASTIC_LOSS_PCT;
        if high_loss {
            info.high_loss_ticks = info.high_loss_ticks.saturating_add(1);
        } else {
            info.high_loss_ticks = 0;
        }

        // 真实大尖峰记忆（如手机 5GHz Wi-Fi 周期性 90–120ms 扫描停顿）：
        // 预热后一旦观测到 >AUTO_MAX_MS 的真实网络尖峰，立刻抬升记忆下限与弹性上限，
        // 保持 AUTO_SPIKE_HOLD_S（180s）后再按 0.5ms/s 慢衰减；无尖峰的干净链路永不触发。
        let spike_now = info.rel_ready && info.jitter_net_ms > AUTO_MAX_MS;
        if spike_now {
            let needed = (AUTO_K * info.jitter_net_ms + AUTO_HEADROOM_MS)
                .clamp(AUTO_MAX_MS, AUTO_ELASTIC_MAX_MS);
            info.spike_hold_ms = info.spike_hold_ms.max(needed);
            info.spike_quiet_s = 0.0;
            info.healthy_s = 0.0;
            info.auto_ceiling_ms = info.auto_ceiling_ms.max(info.spike_hold_ms);
        } else if info.spike_hold_ms > 0.0 {
            if info.auto_boost {
                info.spike_quiet_s = 0.0;
            } else {
                info.spike_quiet_s += dt_s;
                if info.spike_quiet_s >= AUTO_SPIKE_HOLD_S {
                    info.spike_hold_ms =
                        (info.spike_hold_ms - AUTO_SPIKE_DOWN_MS_PER_S * dt_s).max(0.0);
                }
            }
        }

        // 弱网弹性上限：健康有线/无尖峰 5GHz 保持 AUTO_MAX_MS（60ms）不变；
        // 持续欠载、持续高丢包或大尖峰时临时放宽至 AUTO_ELASTIC_MAX_MS（150ms），
        // 长期健康无欠载/高丢包/大尖峰后缓慢回落至 AUTO_MAX_MS。
        let min_ceiling = AUTO_MAX_MS.max(info.spike_hold_ms);
        if info.auto_boost {
            info.weak_underrun_streak = info.weak_underrun_streak.saturating_add(1);
            if info.weak_underrun_streak >= AUTO_ELASTIC_UNDERRUN_TRIGGER {
                info.auto_ceiling_ms =
                    (info.auto_ceiling_ms + AUTO_BOOST_MS).min(AUTO_ELASTIC_MAX_MS);
            }
        } else if info.high_loss_ticks >= AUTO_ELASTIC_LOSS_TICKS {
            info.healthy_s = 0.0;
            info.auto_ceiling_ms = (info.auto_ceiling_ms + AUTO_BOOST_MS).min(AUTO_ELASTIC_MAX_MS);
        } else if info.healthy_s >= AUTO_ELASTIC_HOLD_S {
            info.weak_underrun_streak = 0;
            if info.auto_ceiling_ms > min_ceiling {
                info.auto_ceiling_ms =
                    (info.auto_ceiling_ms - AUTO_ELASTIC_DOWN_MS_PER_S * dt_s).max(min_ceiling);
            }
        }

        // 基线由峰峰值（与大尖峰记忆下限取大）给出：它描述“这段时间缓冲最深被抽多少”，
        // 目标覆盖它 + 余量。为什么还要保留 AIMD boost：
        // 估计器只能看到「已发生」的到达，一旦真欠载（用户已听到爆音），
        // 就得立刻加上去，不能等下一个窗口。
        let ceiling = info.auto_ceiling_ms.max(min_ceiling);
        let want = (AUTO_K * info.jitter_net_ms + AUTO_HEADROOM_MS)
            .max(info.spike_hold_ms)
            .clamp(AUTO_MIN_MS, ceiling);
        let cur = info.auto_target_ms;
        let next = if info.auto_boost {
            info.auto_boost = false;
            info.healthy_s = 0.0;
            if spike_now {
                want.max((cur + AUTO_BOOST_MS).min(ceiling))
            } else {
                (cur + AUTO_BOOST_MS).min(ceiling)
            }
        } else {
            info.healthy_s += dt_s;
            if want > cur {
                // 真实大尖峰（>AUTO_MAX_MS）直接一步到位，避免 1.3s 爬坡期间把涌入的
                // 突发音频误裁掉或被同组后续尖峰连续击穿；常规小波动仍按 AUTO_BOOST_MS 限幅。
                if spike_now {
                    want
                } else {
                    (cur + AUTO_BOOST_MS).min(want)
                }
            } else if info.healthy_s >= AUTO_DECAY_HOLD_S && cur > want {
                // 慢降：下降太快会反复“收缩→欠载→重缓冲”。
                cur - (AUTO_DOWN_MS_PER_S * dt_s).min(cur - want)
            } else {
                cur
            }
        };
        info.auto_target_ms = next;
        self.shared[slot]
            .target_req_bits
            .store(next.to_bits(), Ordering::Relaxed);
        self.shared[slot]
            .jitter_net_bits
            .store(info.jitter_net_ms.to_bits(), Ordering::Relaxed);
        // 记住会话内学到的最高自动档目标（夹紧在 [AUTO_START_MS, AUTO_ELASTIC_MAX_MS]），
        // 同源重连时直接沿用，同时随慢衰减自然回落。
        let learned = self
            .slots
            .iter()
            .filter(|s| s.joined)
            .map(|s| s.auto_target_ms)
            .fold(super::AUTO_START_MS, f32::max)
            .clamp(super::AUTO_START_MS, AUTO_ELASTIC_MAX_MS);
        self.auto_seed_ms = Some(learned);
    }

    /// 仅测试：模拟一次欠载事件（真实路径里由 RT 报 underruns）。
    #[cfg(test)]
    pub(crate) fn force_boost_for_test(&mut self, slot: usize) {
        self.slots[slot].auto_boost = true;
    }

    pub fn set_source_gain(&mut self, id: SourceId, db: f32) {
        let Some(i) = self.slot_index_of(id) else {
            return;
        };
        let db = db.clamp(GAIN_MIN_DB, GAIN_MAX_DB);
        self.slots[i].gain_db = db;
        let lin = 10f32.powf(db / 20.0);
        self.shared[i]
            .gain_lin_bits
            .store(lin.to_bits(), Ordering::Relaxed);
    }

    pub fn set_source_mute(&mut self, id: SourceId, muted: bool) {
        let Some(i) = self.slot_index_of(id) else {
            return;
        };
        self.slots[i].muted = muted;
        self.shared[i].muted.store(muted, Ordering::Relaxed);
    }

    /// 宿主内部：宽限期挂起某个源（断线但槽位保留时静音输出）。
    ///
    /// **不碰 `muted`**：那个是接收端用户的静音控制，会显示在卡片按钮上。
    /// 断线重连是连接管理，不该让用户的静音按钮自己变化。
    pub fn set_source_suspended(&mut self, id: SourceId, suspended: bool) {
        let Some(i) = self.slot_index_of(id) else {
            return;
        };
        self.shared[i].suspended.store(suspended, Ordering::Relaxed);
    }

    /// 宿主内部：宽限期结束，真正释放该源的槽位（`SourceExpired`）。
    ///
    /// 之前宿主只清自己的 map，槽位要等“5 秒没有可播数据”才被 dormancy 回收；
    /// 只要 UDP 还有包就不会回收，于是静音卡片一直挂着。
    pub fn release_source(&mut self, id: SourceId) {
        let Some(i) = self.slot_index_of(id) else {
            return;
        };
        let stream_id = self.slots[i].stream_id;
        self.slots[i].reset_for_release();
        self.shared[i].muted.store(false, Ordering::Relaxed);
        // 上一代流的漂移前馈随之失效：不清的话，同槽位新流会在预热期
        // 继承旧钟差（PI 虽能纠正，但起点就是错的）。
        self.shared[i].drift_ff_bits.store(0, Ordering::Relaxed);
        self.shared[i].dtx_silent.store(false, Ordering::Relaxed);
        self.shared[i].dtx_keepalive_seq.store(0, Ordering::Relaxed);
        // 显式 release 立即静音：RT 增益路径对 suspended 置零，残留缓冲不再出声。
        // 不能用 dormant_epoch 表达——RT 的 publish 每个回调都会按 silent_frames
        // 重写它，一次性声明会被冲掉。槽位复用时 slot_for 会把 suspended 复位。
        self.shared[i].suspended.store(true, Ordering::Relaxed);
        self.shared[i]
            .gain_lin_bits
            .store(1.0f32.to_bits(), Ordering::Relaxed);
        self.events.push_back(EngineEvent::SourceLeft { stream_id });
    }

    /// 补充控制（ffi.md 未列，宿主可选）：hello 后回填展示名（进 SourceStats）。
    pub fn set_source_name(&mut self, id: SourceId, name: &str) {
        let Some(i) = self.slot_index_of(id) else {
            return;
        };
        self.slots[i].name = name.to_owned();
    }

    /// 补充控制（ffi.md 未列，宿主可选）：对端 TCP `stats` 消息回报的 RTT。
    pub fn note_peer_rtt(&mut self, id: SourceId, rtt_ms: f32) {
        let Some(i) = self.slot_index_of(id) else {
            return;
        };
        self.slots[i].rtt_ms = rtt_ms;
    }

    /// UI 1Hz 轮询：取出事件，同时回收静默超宽限的槽位（发 SourceLeft）。
    pub fn events(&mut self) -> Vec<EngineEvent> {
        for (i, info) in self.slots.iter_mut().enumerate() {
            if !info.joined {
                continue;
            }
            let sh = &self.shared[i];
            let dormant_epoch = sh.dormant_epoch.load(Ordering::Relaxed);
            if dormant_epoch != 0 && dormant_epoch == info.epoch {
                let id = info.stream_id;
                info.reset_for_release();
                // 漂移前馈随槽位回收失效（同 release_source 的理由）。
                sh.drift_ff_bits.store(0, Ordering::Relaxed);
                sh.dtx_silent.store(false, Ordering::Relaxed);
                sh.dtx_keepalive_seq.store(0, Ordering::Relaxed);
                self.events
                    .push_back(EngineEvent::SourceLeft { stream_id: id });
            } else {
                let now = sh.underruns.load(Ordering::Relaxed);
                // 欠载 = 缓冲真的穿了：自适应目标要立刻上调，
                // 而不是等到滑动平均慢慢跟上来。
                if now > info.underruns_seen {
                    info.underruns_seen = now;
                    info.auto_boost = true;
                }
                if now > info.underruns_snapshot {
                    let count = (now - info.underruns_snapshot) as u32;
                    info.underruns_snapshot = now;
                    self.events.push_back(EngineEvent::UnderrunBurst {
                        stream_id: info.stream_id,
                        count,
                    });
                }
            }
        }
        self.events.drain(..).collect()
    }

    pub fn stats(&self) -> Vec<SourceStats> {
        self.slots
            .iter()
            .enumerate()
            .filter(|(_, s)| s.joined)
            .map(|(i, s)| {
                let sh = &self.shared[i];
                let f32_of = |a: &AtomicU32| f32::from_bits(a.load(Ordering::Relaxed));
                let total = s.delivered + s.lost;
                SourceStats {
                    stream_id: s.stream_id,
                    name: s.name.clone(),
                    gain_db: s.gain_db,
                    muted: s.muted,
                    level_dbfs: f32_of(&sh.level_dbfs_bits),
                    buffered_ms: sh.level_frames.load(Ordering::Relaxed) as f32
                        / (SR / 1000.0) as f32,
                    jitter_ms: {
                        let net = f32_of(&sh.jitter_net_bits);
                        // 尚未采到网络抖动时退回水位 MAD，
                        // 避免界面刚开始显示 0.00ms 假象。
                        if net > 0.0 {
                            net
                        } else {
                            f32_of(&sh.jitter_mad_bits)
                        }
                    },
                    target_ms: f32_of(&sh.target_ms_bits),
                    rtt_ms: s.rtt_ms,
                    loss_pct: if total > 0 {
                        100.0 * s.lost as f32 / total as f32
                    } else {
                        0.0
                    },
                    underruns: sh.underruns.load(Ordering::Relaxed),
                    overruns: sh.overruns.load(Ordering::Relaxed),
                    drift_ppm: f32_of(&sh.drift_ppm_bits),
                    ctrl_err_ms: f32_of(&sh.ctrl_err_bits),
                    ctrl_integ: f64::from_bits(sh.ctrl_integ_bits.load(Ordering::Relaxed)) as f32,
                    // 诊断：两个来源同时报（Arc 共享 vs 全局静态），
                    // 能一次区分“mix_into 没跑”与“Arc 两份”。
                    cb_count: CB_COUNT.load(Ordering::Relaxed),
                    cb_frames: CB_LAST_FRAMES.load(Ordering::Relaxed),
                    res_err: RES_ERR_COUNT.load(Ordering::Relaxed),
                    fill_iters: FILL_ITERS.load(Ordering::Relaxed),
                }
            })
            .collect()
    }

    fn slot_index_of(&self, id: SourceId) -> Option<usize> {
        self.slots
            .iter()
            .position(|s| s.joined && s.stream_id == id)
    }

    /// 已加入则复用；未加入找空槽并广播 SourceJoined（epoch 自增触发 RT 复位）。
    /// 槽满（协议 busy 由 TCP 层负责）丢弃包。
    pub(super) fn slot_for(&mut self, id: SourceId) -> Option<usize> {
        if let Some(i) = self.slot_index_of(id) {
            return Some(i);
        }
        let i = self.slots.iter().position(|s| !s.joined)?;
        let start = if self.cfg.auto_target {
            self.auto_seed_ms
                .unwrap_or_else(|| clamp_target_ms(self.cfg.jitter_target_ms))
        } else {
            clamp_target_ms(self.cfg.jitter_target_ms)
        };
        let info = &mut self.slots[i];
        info.stream_id = id;
        info.reset_for_release();
        if self.cfg.auto_target && start > super::AUTO_START_MS {
            info.apply_auto_seed(start);
        }
        info.joined = true; // reset_for_release 清了 joined，这里恢复
        info.epoch = info.epoch.wrapping_add(1);
        if info.epoch == 0 {
            // epoch 0 是 RT 侧“未分配”哨兵（drain_ring/update_control/mix_segment/
            // publish_stats 都按 0 跳过），回绕时跳过不用。
            info.epoch = 1;
        }
        self.shared[i].epoch.store(info.epoch, Ordering::Relaxed);
        // 复用槽位：共享侧的“上一代流”状态必须清掉。
        //
        // 不清的话：旧欠载计数会让 `events()` 第一次轮询误判“新流在欠载”，
        // 发一条 UnderrunBurst 并触发 +8ms boost。
        // 目标水位使用 `start`：无记忆时回 `cfg.jitter_target_ms`（20ms），
        // 自动档已注入或学到记忆水位时直接沿用，避免重连冷启动被第一下尖峰击穿。
        {
            let sh = &self.shared[i];
            sh.playing.store(false, Ordering::Relaxed);
            sh.level_frames.store(0, Ordering::Relaxed);
            sh.underruns.store(0, Ordering::Relaxed);
            sh.overruns.store(0, Ordering::Relaxed);
            sh.dormant_epoch.store(0, Ordering::Relaxed);
            sh.drift_ff_bits.store(0, Ordering::Relaxed);
            sh.dtx_silent.store(false, Ordering::Relaxed);
            sh.dtx_keepalive_seq.store(0, Ordering::Relaxed);
            sh.jitter_net_bits
                .store(0.0f32.to_bits(), Ordering::Relaxed);
            sh.jitter_mad_bits
                .store(0.0f32.to_bits(), Ordering::Relaxed);
            sh.target_ms_bits.store(start.to_bits(), Ordering::Relaxed);
            // 自适应：目标请求位回到起点；固定档位保持 0（RT 不看它）。
            sh.target_req_bits.store(
                if self.cfg.auto_target {
                    start.to_bits()
                } else {
                    0
                },
                Ordering::Relaxed,
            );
        }
        self.shared[i]
            .gain_lin_bits
            .store(1.0f32.to_bits(), Ordering::Relaxed);
        self.shared[i].muted.store(false, Ordering::Relaxed);
        self.shared[i].suspended.store(false, Ordering::Relaxed);
        self.events.push_back(EngineEvent::SourceJoined {
            stream_id: id,
            name: String::new(),
        });
        Some(i)
    }

    fn deliver(&mut self, slot: usize, mut msg: PktMsg) {
        let info = &mut self.slots[slot];
        let frames = (msg.frames as usize).min(SAMPLES_PER_PKT / 2);
        let tail_cap = info.last_tail.len() / 2;
        if frames > 0 {
            let take = frames.min(tail_cap);
            let start = (frames - take) * 2;
            info.last_tail[..take * 2].copy_from_slice(&msg.samples[start..start + take * 2]);
            info.last_tail_frames = take as u16;
        }
        msg.slot = slot as u8;
        msg.epoch = info.epoch;
        match self.producer.push(msg) {
            Ok(()) => self.slots[slot].delivered += 1,
            // RT 端停滞（环满）。开始播放前环满 = 播放设备还没打开，属于预缓冲
            // 回收；开始播放之后环满才是真实丢音（计入丢包率）。
            Err(_) => {
                if self.shared[slot].playing.load(Ordering::Relaxed) {
                    self.slots[slot].lost += 1;
                } else {
                    self.slots[slot].preroll_dropped += 1;
                }
            }
        }
    }

    /// 缺口跳过时推入一段零堆分配、确定性的余弦淡出 PLC 短包（反向回放上一包尾部）。
    /// 不计入 delivered/lost/late，避免污染丢包率统计；环满时静默放弃。
    fn push_gap_plc(&mut self, slot: usize, gap_seq: u32) {
        let info = &self.slots[slot];
        let n = info.last_tail_frames as usize;
        if n == 0 {
            return;
        }
        let mut plc = PktMsg {
            slot: slot as u8,
            epoch: info.epoch,
            seq: gap_seq,
            frames: n as u16,
            samples: [0.0; SAMPLES_PER_PKT],
        };
        let inv_n = 1.0 / n as f32;
        for i in 0..n {
            let src = n - 1 - i;
            let w = 0.5 * (1.0 + (core::f32::consts::PI * (i + 1) as f32 * inv_n).cos());
            plc.samples[i * 2] = info.last_tail[src * 2] * w;
            plc.samples[i * 2 + 1] = info.last_tail[src * 2 + 1] * w;
        }
        let _ = self.producer.push(plc);
    }

    /// 缺口后首包做极短线性淡入，与 PLC 尾部的 0 电平衔接，消除恢复瞬间的阶跃爆音。
    fn apply_fade_in(msg: &mut PktMsg) {
        let n = (msg.frames as usize).min(PLC_FADE_IN_FRAMES);
        if n == 0 {
            return;
        }
        let inv_n = 1.0 / n as f32;
        for i in 0..n {
            let w = i as f32 * inv_n;
            msg.samples[i * 2] *= w;
            msg.samples[i * 2 + 1] *= w;
        }
    }

    fn flush_stash(&mut self, slot: usize) {
        loop {
            let next = self.slots[slot].next_seq;
            let hit = self.slots[slot]
                .stash
                .iter()
                .position(|e| matches!(e, Some(m) if m.seq == next));
            match hit {
                Some(p) => {
                    let m = self.slots[slot].stash[p].take().unwrap();
                    self.deliver(slot, m);
                    self.slots[slot].next_seq = next.wrapping_add(1);
                }
                None => break,
            }
        }
    }

    fn stash_insert(&mut self, slot: usize, msg: PktMsg) {
        let info = &mut self.slots[slot];
        if info
            .stash
            .iter()
            .any(|e| matches!(e, Some(m) if m.seq == msg.seq))
        {
            info.late += 1;
            return;
        }
        match info.stash.iter().position(|e| e.is_none()) {
            Some(p) => info.stash[p] = Some(msg),
            // d ≤ REORDER_WINDOW 时按构造不可能满；防御性计丢。
            None => info.lost += 1,
        }
    }

    /// 乱序窗结算：交付 msg（若与 next_seq 相接），按序冲刷 stash。
    pub(super) fn admit(&mut self, slot: usize, mut msg: PktMsg) {
        if !self.slots[slot].have_seq {
            // 首包定基准：交付后 next 指向下一序号，不产生伪缺口。
            let seq = msg.seq;
            self.slots[slot].have_seq = true;
            self.deliver(slot, msg);
            self.slots[slot].next_seq = seq.wrapping_add(1);
            return;
        }
        let next = self.slots[slot].next_seq;
        let d = msg.seq.wrapping_sub(next);
        if d == 0 {
            self.deliver(slot, msg);
            self.slots[slot].next_seq = next.wrapping_add(1);
            self.flush_stash(slot);
        } else if d > u32::MAX / 2 {
            // 迟到/重复包：早已被跳过或交付过，计 late 不计丢包。
            self.slots[slot].late += 1;
        } else if d as usize <= REORDER_WINDOW {
            self.stash_insert(slot, msg);
            self.flush_stash(slot);
        } else {
            // 跳出乱序窗：放弃缺口。已收到但落在缺口内的包计 late（不多计丢包）。
            let gap_end = msg.seq;
            let mut stranded = 0u64;
            for e in self.slots[slot].stash.iter_mut() {
                if let Some(m) = e
                    && m.seq.wrapping_sub(next) < d
                {
                    stranded += 1;
                    *e = None;
                }
            }
            let info = &mut self.slots[slot];
            info.late += stranded;
            info.lost += d as u64 - stranded;
            info.next_seq = gap_end;
            // 缺口跳过（真丢包）：插入短余弦淡出 PLC 并对新包做短淡入，消除爆音。
            self.push_gap_plc(slot, next);
            Self::apply_fade_in(&mut msg);
            let msg_seq = msg.seq;
            self.deliver(slot, msg);
            self.slots[slot].next_seq = msg_seq.wrapping_add(1);
            self.flush_stash(slot);
        }
    }
}
