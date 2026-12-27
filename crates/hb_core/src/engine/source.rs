//! Per-source RT jitter/resample state, non-RT bookkeeping, and cross-thread slot state.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

use rubato::{Resampler, SincFixedIn};

use super::diagnostics::{FILL_ITERS, RES_ERR_COUNT};
use super::resample::{DriftCtrl, build_resampler};
use super::{
    AUTO_ELASTIC_MAX_MS, AUTO_MAX_MS, AUTO_SPAN_WINDOW, AUTO_START_MS, CHUNK_FRAMES, ENV_STEP,
    FF_BUCKET_MIN_PKTS, FF_BUCKET_NS, FF_BUCKET_STRIDE, FF_BUCKET_WINDOW, FF_EMA, FF_MAX_VALID_PPM,
    FF_MIN_BUCKETS, FF_MIN_VALID_PAIRS, FF_SAMPLE_CAP_PPM, GAIN_SMOOTH, PLC_FADE_OUT_FRAMES,
    RATIO_MAX, RATIO_MIN, READY_CAP_FRAMES, REORDER_WINDOW, SAMPLES_PER_PKT, frames_from_ms,
};
use crate::types::SourceId;

/// 环上消息：已解码、已清洗（非有限值→0）、已定槽的音频负载。
/// seq 仅供非 RT 端乱序结算使用，RT 端按到达序混音（协议 §2）。
///
/// `epoch`：入环时该槽位的代数。槽位复用后，环里可能还压着上一代流的包
/// （RT 停顿、批量排空时尤其明显）；只按到达序混音会把这些旧音频混进新流，
/// 必须按 epoch 丢弃。
#[derive(Clone)]
pub(super) struct PktMsg {
    pub(super) slot: u8,
    pub(super) epoch: u32,
    pub(super) seq: u32,
    pub(super) frames: u16,
    pub(super) samples: [f32; SAMPLES_PER_PKT],
}

/// 槽位共享状态：非 RT 写 gain/mute/epoch，RT 写水位/计数/漂移；全 Relaxed。
#[derive(Default)]
pub(super) struct SlotShared {
    /// 0=从未分配；非 RT 每次（重）加入时自增，RT 检测变化即重置本地状态。
    pub(super) epoch: AtomicU32,
    /// 线性增益目标（f32 bits）。
    pub(super) gain_lin_bits: AtomicU32,
    pub(super) muted: AtomicBool,
    /// 宿主内部挂起（源断开后的宽限期）：RT 静音输出，但**不改变** muted。
    ///
    /// 与 muted 分开是必须的：muted 是**接收端用户**的静音控制，界面按钮读它；
    /// 宽限期挂起属于连接管理，若复用同一个标志，断线重连会让卡片上的静音
    /// 按钮自己变红（2026-11-08 用户现场反馈）。
    pub(super) suspended: AtomicBool,
    /// RT：fifo+ready 水位（帧）。
    pub(super) level_frames: AtomicU32,
    /// RT：水位 MAD 的 EWMA（ms，f32 bits）——**仅作展示**，不再当自适应输入。
    pub(super) jitter_mad_bits: AtomicU32,
    /// 网络侧抖动（RFC 3550 式，ms，f32 bits）。非 RT 写，展示用。
    pub(super) jitter_net_bits: AtomicU32,
    /// 非 RT（控制器）→ RT：期望的自适应目标水位（ms，f32 bits）。0=未启用。
    pub(super) target_req_bits: AtomicU32,
    /// RT → 非 RT：当前**实际生效**的目标水位（ms，f32 bits）。
    pub(super) target_ms_bits: AtomicU32,
    /// RT：(ratio-1)*1e6（f32 bits）。
    pub(super) drift_ppm_bits: AtomicU32,
    /// 诊断：PI 当前水位误差（ms，目标−实测）。
    pub(super) ctrl_err_bits: AtomicU32,
    /// 诊断：PI 积分器值（已归一化，KI×integ 就是它对比率的贡献）。
    pub(super) ctrl_integ_bits: AtomicU64,
    /// 诊断：播放回调次数。
    pub(super) cb_count: AtomicU64,
    /// 诊断：最近一次回调要求的帧数。
    pub(super) cb_frames: AtomicU32,
    /// RT：重采样输出电平 EWMA（dBFS，f32 bits）。
    pub(super) level_dbfs_bits: AtomicU32,
    pub(super) underruns: AtomicU64,
    pub(super) overruns: AtomicU64,
    /// RT：该源在本 epoch 内是否已经真正拉过音频（预缓冲期结束）。
    ///
    /// 会话刚建立时播放设备打开要几百毫秒，期间 UDP 环与抖动缓冲里堆的是
    /// "还没开始播放就已经过期"的积压音频。这部分丢弃属于**预缓冲回收**，
    /// 不是抖动缓冲溢出，也不该算成网络丢包——否则每次启动都会在界面上
    /// 记一笔几百毫秒的 `溢出` + 非零丢包率，把健康启动显示成故障。
    /// 非 RT 端据此把"环形队满丢弃"也归到预缓冲，而不是计入 `lost`。
    pub(super) playing: AtomicBool,
    /// RT：静默超宽限时写入"声明 dormant 时的 epoch"（每次发布重申）；
    /// 非 RT 仅当该值等于当前槽位 epoch 才回收——新流复用槽位后陈旧声明自动失效。
    pub(super) dormant_epoch: AtomicU32,
    /// 非 RT（前馈估计器）→ RT：漂移前馈（ppm，f32 bits）。0 = 尚未生效
    /// （预热未过/样本不足），此时 PI 行为与无前馈完全一致。
    pub(super) drift_ff_bits: AtomicU32,
    /// 非 RT → RT：发送端处于 DTX 静音省电态（1Hz 保活）。
    /// RT 侧据此区分合法静音排空与真实网络欠载（不计 underruns）。
    pub(super) dtx_silent: AtomicBool,
    /// 非 RT → RT：每收到一个 FLAG_DTX_SILENCE 保活包递增一次；
    /// RT 侧检测到变化即清零 `silent_frames`，维持槽位存活同时保留真失联后的宽限回收。
    pub(super) dtx_keepalive_seq: AtomicU32,
}

/// RT 侧每源状态：抖动缓冲（fifo）→ rubato → ready → 播放。
/// 全部容量构造时预留，稳态运行零分配。
pub(super) struct SourceRt {
    pub(super) epoch_seen: u32,
    pub(super) target_frames: usize,
    pub(super) target_ms: f32,
    /// 本引擎配置的初始目标（ms）。epoch 变化（槽位复用/重连）时回到它，
    /// 否则新流会继承上一条流被自适应抬上去的目标。
    pub(super) start_ms: f32,
    pub(super) fifo: VecDeque<f32>,
    pub(super) fifo_cap_samples: usize,
    pub(super) ready: VecDeque<f32>,
    pub(super) resampler: SincFixedIn<f32>,
    pub(super) res_out: [Vec<f32>; 2],
    pub(super) chunk_in: [Vec<f32>; 2],
    pub(super) drift: DriftCtrl,
    pub(super) ratio: f64,
    /// 重采样器固有时延（sinc_len/2），计入水位：总缓冲 = fifo + ready + 内部滞留。
    pub(super) delay_frames: usize,
    /// PI 测量点（update 时）的水位快照；统计发布用同一点，避免周期内相位偏差。
    pub(super) measured_frames: usize,
    /// 送入 PI 前的一阶低通滤波水位误差（ms，目标−实测）。
    pub(super) err_filt_ms: f64,
    pub(super) env: f32,
    pub(super) env_target: f32,
    pub(super) hold: [f32; 2],
    pub(super) gain_smooth: f32,
    pub(super) active: bool,
    /// 本 epoch 内是否已经激活过一次（= 已经真正拉过音频）。
    ///
    /// 正常欠载/重缓冲不清零（活流态突发裁剪必须如实计入 `overruns`）；
    /// 仅在进入发送端 DTX 静音待机时复位，使长静音恢复后的首个冷启动突发
    /// 像初次起播一样按预缓冲定位，不误计入 `overruns`。
    pub(super) ever_played: bool,
    /// 激活前回收掉的积压帧（预缓冲回收，不计入 `overruns`）。
    pub(super) preroll_discards: u64,
    pub(super) silent_frames: u64,
    pub(super) underruns: u64,
    pub(super) overruns: u64,
    pub(super) sq_acc: f64,
    pub(super) sq_cnt: u64,
    pub(super) sq_ewma: f64,
    pub(super) sq_seen: bool,
    pub(super) mean_ms: f64,
    pub(super) mad_ms: f64,
    /// 启用自适应目标水位（由 EngineConfig 带入）。
    pub(super) auto_target: bool,
    /// 本实例容量允许的最大目标（ms）。超了就不能再升，
    /// 否则 fifo 容量不够会在 RT 路径上触发扩容分配。
    pub(super) max_target_ms: f32,
    /// RT 侧上次看到的 `dtx_keepalive_seq`。
    pub(super) dtx_keepalive_seen: u32,
}

impl SourceRt {
    pub(super) fn new(target_ms: f32, auto_target: bool) -> Self {
        let target_frames = frames_from_ms(target_ms);
        // 缓冲容量 = 2×目标 + 60ms（钳位 [60, 250]ms），留足漂移/抖动余量。
        //
        // 自适应时按弹性上限备容量：弱网下目标可临时上浮至 AUTO_ELASTIC_MAX_MS，
        // 而 RT 路径不能扩容（VecDeque 扩容 = 分配）。
        let (sizing_ms, cap_max_ms) = if auto_target {
            (
                target_ms.max(AUTO_ELASTIC_MAX_MS),
                (AUTO_ELASTIC_MAX_MS * 2.0 + 60.0).max(250.0),
            )
        } else {
            (target_ms, 250.0)
        };
        let cap_ms = (sizing_ms * 2.0 + 60.0).clamp(60.0, cap_max_ms);
        // 容量反推出的目标上限： cap = 2×target + 60  ⇒  target = (cap-60)/2。
        let max_target_ms = ((cap_ms - 60.0) / 2.0).max(target_ms);
        let fifo_cap_samples = frames_from_ms(cap_ms) * 2;
        let resampler = build_resampler();
        let out_max = resampler.output_frames_max();
        let delay_frames = resampler.output_delay();
        let mut rt = Self {
            epoch_seen: 0,
            target_frames,
            target_ms,
            start_ms: target_ms,
            fifo: VecDeque::with_capacity(fifo_cap_samples),
            fifo_cap_samples,
            ready: VecDeque::with_capacity(READY_CAP_FRAMES * 2),
            resampler,
            res_out: [vec![0.0; out_max], vec![0.0; out_max]],
            chunk_in: [
                Vec::with_capacity(CHUNK_FRAMES),
                Vec::with_capacity(CHUNK_FRAMES),
            ],
            drift: DriftCtrl::new(),
            ratio: 1.0,
            delay_frames,
            measured_frames: 0,
            err_filt_ms: 0.0,
            env: 0.0,
            env_target: 0.0,
            hold: [0.0; 2],
            gain_smooth: 0.0,
            active: false,
            ever_played: false,
            preroll_discards: 0,
            silent_frames: 0,
            underruns: 0,
            overruns: 0,
            sq_acc: 0.0,
            sq_cnt: 0,
            sq_ewma: 0.0,
            sq_seen: false,
            mean_ms: target_ms as f64,
            mad_ms: 0.0,
            auto_target,
            max_target_ms,
            dtx_keepalive_seen: 0,
        };
        // 容量必须 ≥ 写入上限（fifo 满时先丢最老再 push、ready 上界 = 段 + 单块输出），
        // 否则 RT 路径会触发 VecDeque 扩容分配。
        rt.fifo.reserve_exact(rt.fifo_cap_samples);
        rt.ready.reserve_exact(READY_CAP_FRAMES * 2);
        rt
    }

    /// 槽位被新流复用（epoch 变化）：清缓冲、复位 PI/包络/统计。容量保留，不 realloc。
    ///
    /// 自适应模式允许调用方带入当前记忆/初始目标（`initial_auto_target_ms`），
    /// 避免首包入环时把已注入的冷启动水位硬重置回 `start_ms`。固定档位始终使用 `start_ms`。
    pub(super) fn reset(&mut self, epoch: u32, initial_auto_target_ms: Option<f32>) {
        self.epoch_seen = epoch;
        let init_ms = if self.auto_target {
            initial_auto_target_ms
                .filter(|ms| ms.is_finite() && *ms > 0.0)
                .map(|ms| ms.min(self.max_target_ms))
                .unwrap_or(self.start_ms)
        } else {
            self.start_ms
        };
        self.target_ms = init_ms;
        self.target_frames = frames_from_ms(init_ms);
        self.fifo.clear();
        self.ready.clear();
        self.resampler.reset();
        self.ratio = 1.0;
        self.drift.reset();
        self.measured_frames = 0;
        self.err_filt_ms = 0.0;
        self.env = 0.0;
        self.env_target = 0.0;
        self.hold = [0.0; 2];
        self.gain_smooth = 0.0;
        self.active = false;
        self.ever_played = false;
        self.preroll_discards = 0;
        self.silent_frames = 0;
        self.underruns = 0;
        self.overruns = 0;
        self.sq_acc = 0.0;
        self.sq_cnt = 0;
        self.sq_ewma = 0.0;
        self.sq_seen = false;
        self.mean_ms = self.target_ms as f64;
        self.mad_ms = 0.0;
        self.dtx_keepalive_seen = 0;
    }

    /// 管线总缓冲（帧）= fifo + ready + 重采样器内部滞留。
    /// 各处（激活判据、PI、统计）统一用这个口径。
    pub(super) fn level_frames(&self) -> usize {
        (self.fifo.len() + self.ready.len()) / 2 + self.delay_frames
    }

    /// 从 fifo 取 120 帧喂重采样器，产出进 ready；凑不满一段输出或输入不足即停。
    pub(super) fn fill_ready(&mut self, need_frames: usize) {
        while self.ready.len() / 2 < need_frames && self.fifo.len() / 2 >= CHUNK_FRAMES {
            self.chunk_in[0].clear();
            self.chunk_in[1].clear();
            for _ in 0..CHUNK_FRAMES {
                let l = self.fifo.pop_front().unwrap();
                let r = self.fifo.pop_front().unwrap();
                self.chunk_in[0].push(l);
                self.chunk_in[1].push(r);
            }
            let (out0, out1) = self.res_out.split_at_mut(1);
            let res = self.resampler.process_into_buffer(
                &[&self.chunk_in[0], &self.chunk_in[1]],
                &mut [&mut out0[0], &mut out1[0]],
                None,
            );
            FILL_ITERS.fetch_add(1, Ordering::Relaxed);
            let (_, out_used) = match res {
                Ok(v) => v,
                // 常量参数下不会发生；发生则丢本块保继续（不 panic 拖垮 RT 线程）。
                // 诊断：这里静默丢掉了已经从 fifo 取出的 CHUNK_FRAMES 帧，
                // 若频繁发生就是“fifo 堆满 + ready 抽空”的直接原因。
                Err(_) => {
                    RES_ERR_COUNT.fetch_add(1, Ordering::Relaxed);
                    continue;
                }
            };
            for j in 0..out_used.min(self.res_out[0].len()) {
                self.ready.push_back(self.res_out[0][j]);
                self.ready.push_back(self.res_out[1][j]);
            }
        }
    }

    pub(super) fn step_env(&mut self) {
        if self.env < self.env_target {
            self.env = (self.env + ENV_STEP).min(self.env_target);
        } else if self.env > self.env_target {
            self.env = (self.env - ENV_STEP).max(self.env_target);
        }
    }

    /// 播放一段：激活（预缓冲到位）→ 消费 ready（env/gain 平滑）→
    /// 欠载时保持上一帧电平线性淡出并计一次 underrun。
    pub(super) fn play_segment(&mut self, seg: &mut [f32], sh: &SlotShared, target_frames: usize) {
        let suspended = sh.suspended.load(Ordering::Relaxed);
        let gain_target = if sh.muted.load(Ordering::Relaxed) || suspended {
            0.0
        } else {
            f32::from_bits(sh.gain_lin_bits.load(Ordering::Relaxed))
        };
        // suspended（宿主挂起/显式 release）是硬静音：不等增益平滑斜坡——
        // release 后残留缓冲必须立刻无声（平滑斜坡在 10ms 量级仍有余音）。
        // muted 是用户操作，保留平滑防爆音。
        let g_of = |env: f32, smooth: f32| if suspended { 0.0 } else { env * smooth };
        let mut produced = 0usize;
        loop {
            if !self.active {
                if self.level_frames() >= target_frames {
                    self.active = true;
                    self.ever_played = true;
                    self.env_target = 1.0;
                    // 增益平滑只负责"变化不爆音"；(re)激活的淡入由 env 包络负责，
                    // 故 gain_smooth 直接落在当前目标上，否则激活初期电平偏低。
                    self.gain_smooth = gain_target;
                } else {
                    // 重缓冲等待期：若上一段淡出未完成，继续线性淡到零（不产出新音频）。
                    while produced < seg.len() / 2 {
                        self.step_env();
                        self.gain_smooth += (gain_target - self.gain_smooth) * GAIN_SMOOTH;
                        let g = g_of(self.env, self.gain_smooth);
                        if g > 0.0 {
                            seg[produced * 2] += self.hold[0] * g;
                            seg[produced * 2 + 1] += self.hold[1] * g;
                        }
                        produced += 1;
                    }
                    break;
                }
            }
            if self.ready.len() < 2 {
                // 欠载事件：本段剩余帧保持电平淡出，之后转入预缓冲静默。
                // 若对端处于 DTX 静音省电态，这是合法排空而非网络欠载：不计 underruns，
                // 并复位 ever_played，使静音恢复后的首个冷启动突发不误计 overruns。
                self.active = false;
                if sh.dtx_silent.load(Ordering::Relaxed) {
                    self.ever_played = false;
                } else {
                    self.underruns += 1;
                }
                self.env_target = 0.0;
                // 重置积分器：欠载多为网络断续而非漂移，陈旧积分会拖慢重缓冲。
                // 比率回 **1+前馈** 而不是 1.0：时钟差是流属性，重缓冲不该丢掉
                // 这个知识——回 1.0 的话，恢复后 PI 要从零重新追漂移，追上之前
                // 水位一路下滑，容易在重缓冲后立刻二次欠载。前馈未生效（0）时
                // 行为与旧实现一致。
                self.drift.reset();
                self.err_filt_ms = 0.0;
                let ff = f32::from_bits(sh.drift_ff_bits.load(Ordering::Relaxed)) as f64 * 1.0e-6;
                let ratio = (1.0 + ff).clamp(RATIO_MIN, RATIO_MAX);
                self.ratio = ratio;
                let _ = self.resampler.set_resample_ratio(ratio, false);
                while produced < seg.len() / 2 {
                    self.step_env();
                    self.gain_smooth += (gain_target - self.gain_smooth) * GAIN_SMOOTH;
                    let g = g_of(self.env, self.gain_smooth);
                    if g > 0.0 {
                        seg[produced * 2] += self.hold[0] * g;
                        seg[produced * 2 + 1] += self.hold[1] * g;
                    }
                    produced += 1;
                }
                break;
            }
            let l = self.ready.pop_front().unwrap();
            let r = self.ready.pop_front().unwrap();
            self.hold = [l, r];
            self.step_env();
            self.gain_smooth += (gain_target - self.gain_smooth) * GAIN_SMOOTH;
            let g = g_of(self.env, self.gain_smooth);
            seg[produced * 2] += l * g;
            seg[produced * 2 + 1] += r * g;
            self.sq_acc += (l * l + r * r) as f64;
            self.sq_cnt += 2;
            produced += 1;
            if produced == seg.len() / 2 {
                break;
            }
        }
        if !self.active && self.env <= 0.0 {
            self.silent_frames += (seg.len() / 2) as u64;
        } else {
            self.silent_frames = 0;
        }
    }
}

/// 非 RT 端槽位簿记（丢包/乱序/会话信息）。
pub(super) struct SlotInfo {
    pub(super) joined: bool,
    pub(super) stream_id: SourceId,
    pub(super) name: String,
    pub(super) gain_db: f32,
    pub(super) muted: bool,
    pub(super) epoch: u32,
    pub(super) have_seq: bool,
    pub(super) next_seq: u32,
    /// 乱序窗内等待按序交付的包；构造上 stash.len() == REORDER_WINDOW 时永不溢出。
    pub(super) stash: Vec<Option<PktMsg>>,
    pub(super) delivered: u64,
    pub(super) lost: u64,
    /// 开始播放前因环形队满而回收的包：属于启动预缓冲，不计入丢包率。
    pub(super) preroll_dropped: u64,
    pub(super) late: u64,
    pub(super) underruns_snapshot: u64,
    pub(super) rtt_ms: f32,

    // ---- 自适应抖动缓冲（非 RT 侧，网络线程独占）----
    /// 上一包到达时刻（单调时钟 ns）。None = 还没收到过包。
    pub(super) prev_arrival_ns: Option<u64>,
    /// 上一包的发送端 capture_ts_ns（用于消掉发送节奏）。
    pub(super) prev_capture_ns: u64,
    /// 当前抖动估计 = 累积赤字的峰峰值（ms）。
    pub(super) jitter_net_ms: f32,
    /// 相对延迟样本环（帧）：累积的 (到达间隔 − capture 间隔)。
    pub(super) span_ring: [i32; AUTO_SPAN_WINDOW],
    /// 环写入位置。
    pub(super) span_pos: usize,
    /// 环中有效样本数。
    pub(super) span_len: usize,
    /// 当前累积相对延迟（帧）。
    pub(super) rel_delay_frames: f64,
    /// 预热计数（仅用于判首包）。
    pub(super) rel_warmup: u32,
    /// 预热起点时刻（ns）。
    pub(super) rel_warmup_ts: u64,
    /// 预热已完成（累积已归零，可开始出样本）。
    pub(super) rel_ready: bool,
    /// 漂移前馈：预热后锚点（capture_ts_ns / arrival_ns）。
    pub(super) ff_anchor_cap_ns: Option<u64>,
    pub(super) ff_anchor_arr_ns: u64,
    /// 当前 0.5s 桶的起始采集偏移、最小相对延迟点及其包数。
    pub(super) ff_bucket_start_dc: i64,
    pub(super) ff_bucket_min_dc: i64,
    pub(super) ff_bucket_min_r: i64,
    pub(super) ff_bucket_pkts: u32,
    /// 已封口的下包络桶环（(min_dc_ns, min_r_ns)），容量 [`FF_BUCKET_WINDOW`]。
    pub(super) ff_buckets: std::collections::VecDeque<(i64, i64)>,
    /// 中位数排序暂存（预分配）。
    pub(super) ff_scratch: Vec<f64>,
    /// 当前平滑后的前馈估计（ppm）。
    pub(super) ff_ppm: f32,
    /// 控制器当前选定的目标水位（ms）。
    pub(super) auto_target_ms: f32,
    /// 控制器起点（ms）：本引擎配置的目标。换源/重连后回到它，
    /// 而不是固定的 20ms——用户可能选的是 40/85。
    pub(super) start_ms: f32,
    /// 距上次控制器更新的次数与时间累计（ns）。
    pub(super) last_ctrl_ns: u64,
    /// 上一次回调里 RT 报的欠载数：增加即触发快速上调。
    pub(super) underruns_seen: u64,
    /// 下一次控制器 tick 立即上调目标（欠载后置位）。
    pub(super) auto_boost: bool,
    /// 距上次欠载以来的健康时长（s）。
    pub(super) healthy_s: f32,
    /// 当前自适应上限（ms）：正常态为 AUTO_MAX_MS，弱网/大尖峰下临时放宽至 AUTO_ELASTIC_MAX_MS。
    pub(super) auto_ceiling_ms: f32,
    /// 大尖峰（>AUTO_MAX_MS）记忆保持的目标下限（ms）；0 = 当前无尖峰记忆。
    pub(super) spike_hold_ms: f32,
    /// 距上次大尖峰或欠载以来的平稳时长（s），满 AUTO_SPIKE_HOLD_S 后开始慢衰减。
    pub(super) spike_quiet_s: f32,
    /// 弱网欠载 boost 计数（长期健康后清零）。
    pub(super) weak_underrun_streak: u32,
    /// 连续高丢包 tick 计数。
    pub(super) high_loss_ticks: u32,
    /// 上一次控制器 tick 时的 delivered/lost 快照，用于算区间丢包率。
    pub(super) prev_tick_delivered: u64,
    pub(super) prev_tick_lost: u64,
    /// 上一交付包末尾短段（立体声交错），供缺口跳过时做零分配淡出 PLC。
    pub(super) last_tail: [f32; PLC_FADE_OUT_FRAMES * 2],
    pub(super) last_tail_frames: u16,
    /// 该源当前是否处于发送端 DTX 静音省电态。
    pub(super) dtx_silent: bool,
}

impl SlotInfo {
    pub(super) fn new() -> Self {
        Self {
            joined: false,
            stream_id: 0,
            name: String::new(),
            gain_db: 0.0,
            muted: false,
            epoch: 0,
            have_seq: false,
            next_seq: 0,
            stash: (0..REORDER_WINDOW).map(|_| None).collect(),
            delivered: 0,
            lost: 0,
            preroll_dropped: 0,
            late: 0,
            underruns_snapshot: 0,
            rtt_ms: 0.0,
            prev_arrival_ns: None,
            prev_capture_ns: 0,
            jitter_net_ms: 0.0,
            span_ring: [0; AUTO_SPAN_WINDOW],
            span_pos: 0,
            span_len: 0,
            rel_delay_frames: 0.0,
            rel_warmup: 0,
            rel_warmup_ts: 0,
            rel_ready: false,
            ff_anchor_cap_ns: None,
            ff_anchor_arr_ns: 0,
            ff_bucket_start_dc: 0,
            ff_bucket_min_dc: 0,
            ff_bucket_min_r: 0,
            ff_bucket_pkts: 0,
            ff_buckets: std::collections::VecDeque::with_capacity(FF_BUCKET_WINDOW),
            ff_scratch: Vec::with_capacity(FF_BUCKET_WINDOW),
            ff_ppm: 0.0,
            auto_target_ms: AUTO_START_MS,
            start_ms: AUTO_START_MS,
            last_ctrl_ns: 0,
            underruns_seen: 0,
            auto_boost: false,
            healthy_s: 0.0,
            auto_ceiling_ms: AUTO_MAX_MS,
            spike_hold_ms: 0.0,
            spike_quiet_s: 0.0,
            weak_underrun_streak: 0,
            high_loss_ticks: 0,
            prev_tick_delivered: 0,
            prev_tick_lost: 0,
            last_tail: [0.0; PLC_FADE_OUT_FRAMES * 2],
            last_tail_frames: 0,
            dtx_silent: false,
        }
    }

    /// 注入自适应冷启动记忆水位：高于常态上限（AUTO_MAX_MS）时同步抬升
    /// `auto_ceiling_ms` 与 `spike_hold_ms`，保留 180s 保持 + 0.5ms/s 慢衰减机制。
    pub(super) fn apply_auto_seed(&mut self, seeded_ms: f32) {
        self.start_ms = seeded_ms;
        self.auto_target_ms = seeded_ms;
        self.healthy_s = 0.0;
        self.spike_quiet_s = 0.0;
        if seeded_ms > AUTO_MAX_MS {
            let capped = seeded_ms.min(AUTO_ELASTIC_MAX_MS);
            self.auto_ceiling_ms = capped;
            self.spike_hold_ms = capped;
        } else {
            self.auto_ceiling_ms = AUTO_MAX_MS;
            self.spike_hold_ms = 0.0;
        }
    }

    pub(super) fn reset_for_release(&mut self) {
        self.joined = false;
        self.have_seq = false;
        self.next_seq = 0;
        self.stash.fill(None);
        self.name.clear();
        self.gain_db = 0.0;
        self.muted = false;
        self.delivered = 0;
        self.lost = 0;
        self.preroll_dropped = 0;
        self.late = 0;
        self.underruns_snapshot = 0;
        self.rtt_ms = 0.0;
        self.prev_arrival_ns = None;
        self.prev_capture_ns = 0;
        self.jitter_net_ms = 0.0;
        self.span_ring = [0; AUTO_SPAN_WINDOW];
        self.span_pos = 0;
        self.span_len = 0;
        self.rel_delay_frames = 0.0;
        self.rel_warmup = 0;
        self.rel_warmup_ts = 0;
        self.rel_ready = false;
        self.reset_ff_buckets();
        self.ff_ppm = 0.0;
        self.auto_target_ms = self.start_ms;
        self.last_ctrl_ns = 0;
        self.underruns_seen = 0;
        self.auto_boost = false;
        self.healthy_s = 0.0;
        self.auto_ceiling_ms = AUTO_MAX_MS;
        self.spike_hold_ms = 0.0;
        self.spike_quiet_s = 0.0;
        self.weak_underrun_streak = 0;
        self.high_loss_ticks = 0;
        self.prev_tick_delivered = 0;
        self.prev_tick_lost = 0;
        self.last_tail = [0.0; PLC_FADE_OUT_FRAMES * 2];
        self.last_tail_frames = 0;
        self.dtx_silent = false;
    }

    /// 清空前馈分桶与锚点（预热结束或发送端时钟重置时调用）。
    pub(super) fn reset_ff_buckets(&mut self) {
        self.ff_anchor_cap_ns = None;
        self.ff_anchor_arr_ns = 0;
        self.ff_bucket_start_dc = 0;
        self.ff_bucket_min_dc = 0;
        self.ff_bucket_min_r = 0;
        self.ff_bucket_pkts = 0;
        self.ff_buckets.clear();
    }

    /// 喂入一个预热后包的 (arrival_ns, capture_ts_ns)，按采集时间分 0.5s 桶
    /// 取最小相对延迟点（下包络）。封口并成功更新 `ff_ppm` 时返回 true。
    pub(super) fn observe_ff_sample(&mut self, arr_ns: u64, cap_ns: u64) -> bool {
        let Some(anchor_cap) = self.ff_anchor_cap_ns else {
            self.ff_anchor_cap_ns = Some(cap_ns);
            self.ff_anchor_arr_ns = arr_ns;
            self.ff_bucket_start_dc = 0;
            self.ff_bucket_min_dc = 0;
            self.ff_bucket_min_r = 0;
            self.ff_bucket_pkts = 1;
            return false;
        };
        if cap_ns < anchor_cap {
            self.reset_ff_buckets();
            self.ff_anchor_cap_ns = Some(cap_ns);
            self.ff_anchor_arr_ns = arr_ns;
            self.ff_bucket_pkts = 1;
            return false;
        }
        let dc = (cap_ns - anchor_cap) as i64;
        let da = arr_ns as i128 - self.ff_anchor_arr_ns as i128;
        let r = (da - dc as i128).clamp(i64::MIN as i128, i64::MAX as i128) as i64;
        if dc < self.ff_bucket_start_dc {
            return false;
        }
        if dc - self.ff_bucket_start_dc >= FF_BUCKET_NS as i64 {
            let mut updated = false;
            if self.ff_bucket_pkts >= FF_BUCKET_MIN_PKTS {
                self.ff_buckets
                    .push_back((self.ff_bucket_min_dc, self.ff_bucket_min_r));
                if self.ff_buckets.len() > FF_BUCKET_WINDOW {
                    self.ff_buckets.pop_front();
                }
                updated = self.refresh_drift_ff();
            }
            self.ff_bucket_start_dc = dc;
            self.ff_bucket_min_dc = dc;
            self.ff_bucket_min_r = r;
            self.ff_bucket_pkts = 1;
            return updated;
        }
        if self.ff_bucket_pkts == 0 || r < self.ff_bucket_min_r {
            self.ff_bucket_min_dc = dc;
            self.ff_bucket_min_r = r;
        }
        self.ff_bucket_pkts = self.ff_bucket_pkts.saturating_add(1);
        false
    }

    /// 重算漂移前馈：对下包络桶按跨步 FF_BUCKET_STRIDE 求斜率，剔除超界离群后
    /// 取中位数并 EMA 平滑。调用方负责把 `ff_ppm` 发布到共享原子。
    pub(super) fn refresh_drift_ff(&mut self) -> bool {
        if self.ff_buckets.len() < FF_MIN_BUCKETS {
            return false;
        }
        self.ff_scratch.clear();
        let min_dt = (FF_BUCKET_NS / 2) as i64;
        for i in 0..self.ff_buckets.len().saturating_sub(FF_BUCKET_STRIDE) {
            let (dc0, r0) = self.ff_buckets[i];
            let (dc1, r1) = self.ff_buckets[i + FF_BUCKET_STRIDE];
            let dt = dc1 - dc0;
            if dt < min_dt {
                continue;
            }
            let rate_ppm = ((r1 - r0) as f64 / dt as f64) * 1.0e6;
            if rate_ppm.abs() <= FF_MAX_VALID_PPM {
                self.ff_scratch
                    .push(rate_ppm.clamp(-FF_SAMPLE_CAP_PPM, FF_SAMPLE_CAP_PPM));
            }
        }
        if self.ff_scratch.len() < FF_MIN_VALID_PAIRS {
            return false;
        }
        self.ff_scratch
            .sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        let median = self.ff_scratch[self.ff_scratch.len() / 2] as f32;
        self.ff_ppm += FF_EMA * (median - self.ff_ppm);
        true
    }
}
