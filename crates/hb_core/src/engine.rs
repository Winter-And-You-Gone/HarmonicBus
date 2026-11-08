//! 会话引擎（ReceiverEngine / SenderEngine）。行为契约：docs/ffi.md、docs/protocol.md §2/§3。
//!
//! # 公开形态（hb_host 接线说明，总指挥批准范围：docs/ffi.md 授权实现者决定）
//!
//! `mix_into` 跑在播放回调（RT）线程，`on_udp_packet`/控制/统计跑在其他线程——
//! 同一个 `&mut self` 无法同时被两个线程持有，故构造函数返回两个句柄：
//!
//! ```text
//! let (mut engine, mut rt) = ReceiverEngine::new(cfg);
//! // 网络线程独占 engine（Send，非 Sync；TCP/UDP/统计须在同一线程串行调用）：
//! engine.on_udp_packet(&buf);
//! engine.set_source_gain(id, db);
//! engine.stats();  engine.events();
//! // 播放回调线程独占 rt（Send）：
//! rt.mix_into(&mut out);
//! ```
//!
//! 线程分区实现（无任何 Mutex/锁）：
//! - 数据面：rtrb SPSC 环（构造时预分配 256 包），非 RT 端推解码后的样本，RT 端排空。
//! - 控制面：每槽 Arc<SlotShared> 原子量（gain/mute 非 RT 写、RT 读；水位/underrun 等
//!   RT 写、非 RT 读），全部 Relaxed 序，统计值允许瞬时偏差。
//! - RT 路径（`mix_into`）无锁、无分配、无 syscall：所有缓冲构造时预分配，
//!   欠载保持/淡出只做乘加；`mix_into` 只做 `out[i] += 贡献`，绝不写 0（调用方预清零）。
//!
//! 源生命周期：首个 UDP 包触发 SourceJoined；RT 侧检测到连续
//! [`GRACE_FRAMES`]（5s，协议 §1 宽限期）播放不出数据 → 置 dormant，
//! 非 RT 端在下一次 `events()` 时发 SourceLeft 并释放槽位。宿主须周期调用
//! `events()`（协议约定 UI 1Hz 轮询），否则槽位永不释放。
//!
//! 丢包/乱序（协议 §2：seq 缺口即丢包）：非 RT 侧带 4 包乱序窗——窗内乱序包按序
//! 补齐交付、不计丢包；越过窗口的缺口按丢包计数（此时已收到但无法回放的包计 late，
//! 不计丢包，保证 loss 统计不多算）。首包 seq 定基准；重复/迟到包计 late 丢弃。
//! 窗宽 4 是权衡：窗越大单洞造成的交付停滞越久（(窗+1)×2.5ms），越易欠载。
//!
//! PROBE 脉冲（协议 §2 flags bit0）：`SenderEngine::set_probe_interval(n)` 后每 n 个
//! 音频包追加插入一个**额外**探测包（frames=1、载荷 [1.0, 1.0]、占用一个 seq、不消耗
//! 采集时间轴）——契约未规定 probe 是否额外占用 seq，此处选择插入而非替换，避免破坏音频。
//!
//! 抖动统计（jitter_ms）：非 RT 侧用**累积相对延迟的峰峰值**估计网络抖动
//! （r += 到达间隔 − capture_ts 间隔，窗口内 max−min），`capture_ts_ns` 正是
//! 这个估计的时钟基准；RT 侧的水位 MAD 仅作展示回退。
//!
//! 到达时间戳由宿主在 **socket 收到包的那一刻**打，经 `on_udp_packet_stamped`
//! 传入；若改成引擎侧取时，收包线程→引擎线程的排空延迟会被算成网络抖动。
//! 引擎自带的 `on_udp_packet(buf)` 保留给「收即喂」的简单宿主（时间戳=调用时刻）。
//!
//! PI 漂移补偿（协议 §3）：误差 = 目标水位 − 实际水位，ratio = 1 + clamp(Kp·err +
//! Ki·∫err, ±1%)，rubato `SincFixedIn`（120 帧块、2ch）按该比率逐块重采样。
//! 注意 pull 型拓扑里比率语义（ratio = 输出/输入，固定输出需求下输入消耗 = D/ratio）
//! 与直觉相反，已实测 rubato 0.16 确认。积分器带 ±2ms 门限：大误差（预缓冲过冲、
//! 突发丢包）只允许 P 项响应，否则积分器在暂态期绕满会把恢复拖向错误方向；
//! 欠载时重置积分器与比率。±1% 钳位下水位回填速度上限 ~10ms/s（48000×1%），
//! 持续损伤下水位在目标下方锯齿属预期行为；若时钟差超过 1%，高水位硬回拉
//! （目标+30ms 触发，每次回调丢最多 20ms）保证延迟不钉在容量上限。

use std::collections::VecDeque;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

use rtrb::RingBuffer;
use rubato::{
    Resampler, SincFixedIn, SincInterpolationParameters, SincInterpolationType, WindowFunction,
};

use crate::packet::{FLAG_PROBE, HEADER_LEN, MAX_FRAMES_PER_PACKET, PacketHeader};
use crate::types::{
    EngineConfig, EngineEvent, HB_FORMAT, MAX_SOURCES, SenderStats, SourceId, SourceStats,
};

const SR: f64 = HB_FORMAT.sample_rate as f64;
/// 重采样器输入块 = 最大分包（2.5ms）。
const CHUNK_FRAMES: usize = MAX_FRAMES_PER_PACKET as usize;
/// 单包样本数上限（立体声交错）。
const SAMPLES_PER_PKT: usize = CHUNK_FRAMES * 2;
/// 混音分段（10ms）：限制重采样输出暂存的上限，使 `mix_into` 支持任意长度 out。
const SEG_FRAMES: usize = 480;
/// 欠载保持→淡出的时长上限（10ms，契约"≤10ms 线性淡出"）。
const FADE_FRAMES: usize = 480;
const ENV_STEP: f32 = 1.0 / FADE_FRAMES as f32;
/// 乱序窗（包数）：覆盖 LAN 常见 ±1..3 交错；洞未补齐时交付最多停滞 (窗+1)×2.5ms
/// （窗 4 → 12.5ms），更深的乱序按丢包+late 结算。窗越大单洞停滞越久，越易欠载。
const REORDER_WINDOW: usize = 4;
/// 环容量（包）。
///
/// 按「最坏一次排空要收多少包」定容，不是按平均速率：
/// 播放线程被抢占时，8 个源会在这段窗口里各自继续产包，一次 `drain_ring`
/// 要一次收完。8 源 × 100ms（40 包/源）= 320 包，原 256 会在**每轮**丢 64 包
/// ——实测 loss 19.51%，且连锁导致欠载（少收 20% 音频，缓冲被抽干）。
/// 512 = 8 源 × 160ms，给 100ms 抢占留 60% 余量；约 0.5 MiB。
const RING_PKTS: usize = 512;
/// 源静默宽限期（协议 §1：保留槽位 5s 再释放），以播放帧计。
const GRACE_FRAMES: u64 = SR as u64 * 5;
/// 重采样比率钳位 ±1%（协议 §3 2026-10-27 裁定：真机两端时钟差可超过
/// 0.2%，原 ±2000ppm 会让缓冲钉在容量上限并持续溢出）。
const MAX_DEV: f64 = 0.01;
/// rubato `SincFixedIn::set_resample_ratio` 的允许域是**倒数域**
/// `[1/max_relative, max_relative]`（rubato 0.16.2 asynchro_sinc.rs:527-528），
/// 不是对称的 ±max_relative。钳位下限若取 `1-MAX_DEV`=0.99，会落在
/// 1/1.01≈0.990099 之外，深负误差时每次 set_resample_ratio 都被 rubato
/// 拒绝、比率冻结在旧值。因此下限按倒数域取。
const RATIO_MAX: f64 = 1.0 + MAX_DEV;
const RATIO_MIN: f64 = 1.0 / RATIO_MAX;
/// PI 比例增益（每 ms 水位误差的 ppm 贡献）；±5ms 误差打满 ±2000ppm。
const KP: f64 = 4.0e-4;
/// PI 积分增益（每 ms·s 的 ppm 贡献）；持续 1ms 误差 ~10s 收敛掉 1000ppm 漂移。
const KI: f64 = 1.0e-4;
const INTEG_LIMIT: f64 = MAX_DEV / KI;
/// 漂移前馈：每包瞬时速率 = (到达间隔 − 采集间隔)/采集间隔（ppm），
/// 取滑动窗口的中位数——停顿/攒包产生 ±18000ppm 量级的单包离群，只要占比
/// <50% 就进不了中位数（真机停顿占空比 ~2-4%）。前馈测的是「发送采集钟↔
/// 接收单调钟」的跨设备分量（−2000ppm 现场事故的来源）；DAC↔系统钟残差
/// 仍由 PI 的 I 项吸收，钳位语义不变。
const FF_RATE_WINDOW: usize = 512;
/// 中位数重算周期（包）：400pps 下 80ms。
const FF_RECOMPUTE_EVERY: u32 = 32;
/// 中位数 → 前馈输出的一阶平滑（80ms 步长，时间常数 ≈ 0.4s）。
const FF_EMA: f32 = 0.2;
/// 单样本速率截断（ppm）：只防重尾端值，幅度不影响中位数排名。
const FF_SAMPLE_CAP_PPM: f64 = 10_000.0;
/// 信任中位数前需要的最少样本（≈160ms 的流）。
const FF_MIN_SAMPLES: usize = 64;
/// 积分门限：误差超过 ±2ms 时冻结积分——预缓冲过冲/突发丢包的大误差只允许
/// P 项响应，否则积分器在暂态期间绕上 ±20ms·s，恢复后会把比率拖向错误方向
/// （实测会陷入 欠载↔重缓冲 死循环）。
const INTEG_GATE_MS: f64 = 2.0;
/// 高水位硬回拉：水位超过 目标+30ms 时，每次回调最多丢 20ms 最老帧。
/// 这是 PI 钳位之外的兜底——真机时钟差可能超过 ±1%，不能让缓冲钉在容量上限
/// （现场：buf 109ms、overruns 9840、drift 已顶到 -2000ppm）。
const HIGH_WATER_MARGIN_MS: f32 = 30.0;
const CATCHUP_MAX_MS: f32 = 20.0;
/// 突发保护：单包到来时 FIFO 水位 + 本包超过 目标+40ms 即视为“停顿后的
/// 陈旧积压”，丢弃该包并把 FIFO 裁回目标（现场：Wi-Fi 停顿 605ms 后涌入）。
const BURST_MARGIN_MS: f32 = 40.0;

// ---------------- 自适应目标水位（连续式） ----------------
//
// 为什么不能用水位 MAD 当输入：那个量是“缓冲水位对均值的偏差”，
// 而水位本身正被 PI 控制器拉向 target。拿它去改 target = 在闭环里
// 套一个闭环，会振荡。
//
// 也不能用逐包到达偏差 |D|（RFC 3550 式）：Wi-Fi 驱动把包**攒成一批
// 再投递**时，逐包间隔呈现“几乎 0ms / 突然 17.5ms”交替，|D| 把**缺口和补偿
// 都算成偏差**，于是高估约 2 倍（实测：3ms RTT 的局域网被推到 58ms）。
//
// 正确的不变量是**累积赤字的峰峰值**：
//
//     d(t) = (当前包 capture_ts − 首包 capture_ts) × SR − 已到达帧数
//     jitter = max(d) − min(d)   （滑动窗口）
//
// d 是“相对发送时间线的到达赤字”，用 capture_ts 作钟，与本地时钟无关。
// 攒包时 d 从 0 爬到 17.5 再回 0，峰峰值就是 17.5——不翻倍；
// 真丢包时 d 单调上升（缓冲确实被抽空），也会正确计入。
/// 自适应下限（ms）。再低就抵不住系统调度抖动。
/// 目标 = K × 到达赤字峰峰值 + 余量。
///
/// 峰峰值本身已是“最深抽干”的完整幅度，不是均值，所以 K=1 就够，
/// 不需要像 RFC 3550 的 J（均值）那样 ×3 去覆盖尾部。
const AUTO_K: f32 = 1.0;
/// 余量（ms）：覆盖系统调度与采样错位。
const AUTO_HEADROOM_MS: f32 = 6.0;
const AUTO_MIN_MS: f32 = 12.0;
/// 自适应上限（ms）。
///
/// 为什么是 60 而不是手动档的 85：本软件是屏幕音频转发，配视频看时
/// 音频延迟就是口型不同步。60ms 已接近可容忍上限；
/// 85 留给“纯听、不在乎同步”的手动场景。
const AUTO_MAX_MS: f32 = 60.0;
/// 预热时长（ms）：首包后这么久内不出抖动样本。
///
/// 实测：采集侧启动后头几百毫秒会有 100ms 级的抖动（WASAPI 首次供数不均），
/// 实测：前 3–5 秒还会有百毫秒级波动（采集线程首次被调度），
/// 所以预热取 5s；这段时间目标保持起点值，不跟估计器。
const AUTO_WARMUP_MS: u64 = 5_000;
/// 赤字峰峰值的样本窗口（包）。400pps 下 1024 包 ≈ 2.6s。
const AUTO_SPAN_WINDOW: usize = 1024;
/// 单个赤字样本的上限（ms）。
///
/// 采集侧真停顿（如 600ms）会造成巨大赤字，但那是真断档，交给突发
/// 保护兜底；不能让它把常态水位永久拉满。
const AUTO_DEFICIT_CAP_MS: f32 = 120.0;
/// 累计相对延迟的重基准阈值（ms）。
///
/// `d_arr` 用接收端单调时钟、`d_cap` 用发送端 capture_ts，相减只消掉**常数**
/// 偏移，消不掉两端晶振的**频率差**（真机 50–100ppm 常见）：累计量会单向漂
/// 0.1ms/s 量级，约 20 分钟就撞上 ±AUTO_DEFICIT_CAP_MS 的单样本截断。
/// 一撞截断，峰峰值被削平、`jitter_net` 趋 0、目标掉到下限 → 长会话慢性欠载
/// （8 小时 soak 必现）。峰峰值对常数平移不变，所以越过阈值就整体平移回零，
/// 不损失任何信息。
const AUTO_REBASE_MS: f32 = 40.0;
/// 无欠载多久才开始慢降（s）。
///
/// 除非这么久都没事，否则不降——降得太勤就是“收缩→欠载→重缓冲”循环。
const AUTO_DECAY_HOLD_S: f32 = 5.0;
/// 下降速率上限 ms/s。降要慢——快降会反复“收缩→欠载→重缓冲”。
const AUTO_DOWN_MS_PER_S: f32 = 2.0;
/// 欠载后的快速补偿（ms）：上升立刻生效。
const AUTO_BOOST_MS: f32 = 8.0;
/// 控制器更新周期（s）。
const AUTO_TICK_S: f32 = 0.1;
/// 会话起始目标（ms）。
///
/// 不从最低起步（开局会欠载）、也不从高处慢慢降。
pub const AUTO_START_MS: f32 = 20.0;
/// 目标变化超过这个量就复位 PI 积分器（ms），避免积分饱和带着错误方向。
const AUTO_RETUNE_MS: f32 = 6.0;
/// 增益一阶平滑（每帧系数 @48k，时间常数 ~10ms），防调增益爆音。
const GAIN_SMOOTH: f32 = 0.002;
const GAIN_MIN_DB: f32 = -120.0;
/// 电平 EWMA 的下限：低于 10^(-120/10) 视为静音（与 GAIN_MIN_DB 同口径）。
/// 没有它，静音期 EWMA 会衰减到 f64 次正规数，dBFS 变成 -3000 量级。
const LEVEL_FLOOR_POWER: f64 = 1.0e-12;
const GAIN_MAX_DB: f32 = 40.0;
const TARGET_MIN_MS: f32 = 2.0;
const TARGET_MAX_MS: f32 = 250.0;
/// 重采样输出暂存上限（帧）：分段填充 ≤ SEG+单块最大输出，构造上界，不动态扩容。
const READY_CAP_FRAMES: usize = SEG_FRAMES + 160;

fn clamp_target_ms(ms: f32) -> f32 {
    ms.clamp(TARGET_MIN_MS, TARGET_MAX_MS)
}

/// 窗口内赤字的峰峰值（ms）：环中最大减最小。
///
/// 这就是这段时间内缓冲最深被抽掉多少毫秒。没有样本时返回 0。
fn span_peak_to_peak_ms(ring: &[i32; AUTO_SPAN_WINDOW], len: usize) -> f32 {
    if len == 0 {
        return 0.0;
    }
    let mut lo = i32::MAX;
    let mut hi = i32::MIN;
    for v in ring.iter().take(len) {
        if *v < lo {
            lo = *v;
        }
        if *v > hi {
            hi = *v;
        }
    }
    if hi <= lo {
        return 0.0;
    }
    ((hi - lo) as f64 / (SR / 1000.0)) as f32
}

/// 单调时钟（ns）。抖动测量只关心差值，不关心起点。
fn monotonic_ns() -> u64 {
    static START: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    let start = START.get_or_init(std::time::Instant::now);
    start.elapsed().as_nanos() as u64
}

/// 本引擎的单调时基（ns）。
///
/// 供**跨线程打时间戳**用：收包线程在 socket 收到包的那一刻取一次，连数据一起
/// 交给 [`ReceiverEngine::on_udp_packet_stamped`]。全进程共用一个起点，所以不同
/// 线程取到的值可以直接相减。
pub fn now_ns() -> u64 {
    monotonic_ns()
}

// ---------------- 诊断计数器（仅为排查而存在）----------------
//
// 实地现象：平板上 underruns 与 overruns 同时持续增长（ready 反复被抽空，
// fifo 同时堆满），而同链路 Windows 不复现。要分辨是“回调粒度太大”
// 还是“重采样器报错被静默吞掉”，必须直接数。
static CB_COUNT: AtomicU64 = AtomicU64::new(0);
static CB_LAST_FRAMES: AtomicU32 = AtomicU32::new(0);
static CB_MAX_FRAMES: AtomicU32 = AtomicU32::new(0);
static RES_ERR_COUNT: AtomicU64 = AtomicU64::new(0);
static FILL_ITERS: AtomicU64 = AtomicU64::new(0);
/// 诊断：单次回调请求的帧数**大于该槽位缓冲目标**的回调次数。
///
/// 出现即代表平台契约被破坏：一次回调要播的音频比抖动缓冲能存的还多，无论目标
/// 水位怎么调都必然欠载（切碎了也补不回来）。真机案例：OHAudio 延迟模式传错枚举
/// 值，回调 4458 帧 = 92.9ms，而目标是 20–60ms——症状正是 underruns 与 overruns
/// 同时增长。这里只计数、不打日志（RT 路径禁止 syscall），由诊断面板读出来。
static CB_OVER_TARGET: AtomicU64 = AtomicU64::new(0);

/// 诊断：一次操作里的回调粒度与重采样错误。
/// 返回 (callbacks, last_frames, max_frames, res_errs, fill_iters)。
pub fn diag_counters() -> (u64, u32, u32, u64, u64) {
    (
        CB_COUNT.load(Ordering::Relaxed),
        CB_LAST_FRAMES.load(Ordering::Relaxed),
        CB_MAX_FRAMES.load(Ordering::Relaxed),
        RES_ERR_COUNT.load(Ordering::Relaxed),
        FILL_ITERS.load(Ordering::Relaxed),
    )
}

fn frames_from_ms(ms: f32) -> usize {
    (ms as f64 * SR / 1000.0) as usize
}

/// 诊断：本次进程里「单次回调请求帧数 > 槽位缓冲目标」的回调次数。
///
/// 非零即说明平台回调粒度已经大于抖动缓冲深度——这是必然欠载，不是抖动问题，
/// 调目标水位没有用（见 `CB_OVER_TARGET`）。
pub fn diag_callbacks_over_target() -> u64 {
    CB_OVER_TARGET.load(Ordering::Relaxed)
}

/// 环上消息：已解码、已清洗（非有限值→0）、已定槽的音频负载。
/// seq 仅供非 RT 端乱序结算使用，RT 端按到达序混音（协议 §2）。
///
/// `epoch`：入环时该槽位的代数。槽位复用后，环里可能还压着上一代流的包
/// （RT 停顿、批量排空时尤其明显）；只按到达序混音会把这些旧音频混进新流，
/// 必须按 epoch 丢弃。
#[derive(Clone)]
struct PktMsg {
    slot: u8,
    epoch: u32,
    seq: u32,
    frames: u16,
    samples: [f32; SAMPLES_PER_PKT],
}

/// 槽位共享状态：非 RT 写 gain/mute/epoch，RT 写水位/计数/漂移；全 Relaxed。
#[derive(Default)]
struct SlotShared {
    /// 0=从未分配；非 RT 每次（重）加入时自增，RT 检测变化即重置本地状态。
    epoch: AtomicU32,
    /// 线性增益目标（f32 bits）。
    gain_lin_bits: AtomicU32,
    muted: AtomicBool,
    /// 宿主内部挂起（源断开后的宽限期）：RT 静音输出，但**不改变** muted。
    ///
    /// 与 muted 分开是必须的：muted 是**接收端用户**的静音控制，界面按钮读它；
    /// 宽限期挂起属于连接管理，若复用同一个标志，断线重连会让卡片上的静音
    /// 按钮自己变红（2026-11-08 用户现场反馈）。
    suspended: AtomicBool,
    /// RT：fifo+ready 水位（帧）。
    level_frames: AtomicU32,
    /// RT：水位 MAD 的 EWMA（ms，f32 bits）——**仅作展示**，不再当自适应输入。
    jitter_mad_bits: AtomicU32,
    /// 网络侧抖动（RFC 3550 式，ms，f32 bits）。非 RT 写，展示用。
    jitter_net_bits: AtomicU32,
    /// 非 RT（控制器）→ RT：期望的自适应目标水位（ms，f32 bits）。0=未启用。
    target_req_bits: AtomicU32,
    /// RT → 非 RT：当前**实际生效**的目标水位（ms，f32 bits）。
    target_ms_bits: AtomicU32,
    /// RT：(ratio-1)*1e6（f32 bits）。
    drift_ppm_bits: AtomicU32,
    /// 诊断：PI 当前水位误差（ms，目标−实测）。
    ctrl_err_bits: AtomicU32,
    /// 诊断：PI 积分器值（已归一化，KI×integ 就是它对比率的贡献）。
    ctrl_integ_bits: AtomicU64,
    /// 诊断：播放回调次数。
    cb_count: AtomicU64,
    /// 诊断：最近一次回调要求的帧数。
    cb_frames: AtomicU32,
    /// RT：重采样输出电平 EWMA（dBFS，f32 bits）。
    level_dbfs_bits: AtomicU32,
    underruns: AtomicU64,
    overruns: AtomicU64,
    /// RT：该源在本 epoch 内是否已经真正拉过音频（预缓冲期结束）。
    ///
    /// 会话刚建立时播放设备打开要几百毫秒，期间 UDP 环与抖动缓冲里堆的是
    /// "还没开始播放就已经过期"的积压音频。这部分丢弃属于**预缓冲回收**，
    /// 不是抖动缓冲溢出，也不该算成网络丢包——否则每次启动都会在界面上
    /// 记一笔几百毫秒的 `溢出` + 非零丢包率，把健康启动显示成故障。
    /// 非 RT 端据此把"环形队满丢弃"也归到预缓冲，而不是计入 `lost`。
    playing: AtomicBool,
    /// RT：静默超宽限时写入"声明 dormant 时的 epoch"（每次发布重申）；
    /// 非 RT 仅当该值等于当前槽位 epoch 才回收——新流复用槽位后陈旧声明自动失效。
    dormant_epoch: AtomicU32,
    /// 非 RT（前馈估计器）→ RT：漂移前馈（ppm，f32 bits）。0 = 尚未生效
    /// （预热未过/样本不足），此时 PI 行为与无前馈完全一致。
    drift_ff_bits: AtomicU32,
}

/// PI 控制器：输出重采样比率（1.0±1% 钳位；下限受 rubato 倒数域约束）。
struct DriftCtrl {
    integ: f64,
}

impl DriftCtrl {
    fn new() -> Self {
        Self { integ: 0.0 }
    }

    /// err_ms：目标水位−实际水位（契约 §3 的误差方向，ms）。
    /// ff_ppm：漂移前馈（发送采集钟↔接收钟速率差的中位数估计）；I 项只需
    /// 修 DAC↔系统钟残差与估计偏差，跨设备大漂移不再依赖慢积分。
    /// 水位低于目标 → 正误差 → ratio > 1 → 固定输出需求下每回调消耗的输入帧
    /// 变少（D/r）→ 水位回升。注意 pull 型拓扑里比率符号与"输出端速率可变"的
    /// 推型拓扑相反。
    fn update(&mut self, err_ms: f32, dt_s: f32, ff_ppm: f32) -> f64 {
        let err = err_ms as f64;
        if err.abs() <= INTEG_GATE_MS {
            self.integ = (self.integ + err * dt_s as f64).clamp(-INTEG_LIMIT, INTEG_LIMIT);
        }
        let u = ff_ppm as f64 * 1.0e-6 + KP * err + KI * self.integ;
        // 钳合成的比率而不是钳 u：0.99 < 1/1.01，钳 u 会让下半侧越出 rubato 倒数域。
        (1.0 + u).clamp(RATIO_MIN, RATIO_MAX)
    }

    fn reset(&mut self) {
        self.integ = 0.0;
    }
}

fn build_resampler() -> SincFixedIn<f32> {
    let params = SincInterpolationParameters {
        sinc_len: 64,
        f_cutoff: rubato::calculate_cutoff(64, WindowFunction::BlackmanHarris2),
        interpolation: SincInterpolationType::Cubic,
        oversampling_factor: 128,
        window: WindowFunction::BlackmanHarris2,
    };
    // max_relative 1.01 → 允许比率 [1/1.01, 1.01]（倒数域），覆盖钳位域
    // [RATIO_MIN, RATIO_MAX]。
    SincFixedIn::<f32>::new(1.0, 1.01, params, CHUNK_FRAMES, 2)
        .expect("resampler params are constant-valid")
}

/// RT 侧每源状态：抖动缓冲（fifo）→ rubato → ready → 播放。
/// 全部容量构造时预留，稳态运行零分配。
struct SourceRt {
    epoch_seen: u32,
    target_frames: usize,
    target_ms: f32,
    /// 本引擎配置的初始目标（ms）。epoch 变化（槽位复用/重连）时回到它，
    /// 否则新流会继承上一条流被自适应抬上去的目标。
    start_ms: f32,
    fifo: VecDeque<f32>,
    fifo_cap_samples: usize,
    ready: VecDeque<f32>,
    resampler: SincFixedIn<f32>,
    res_out: [Vec<f32>; 2],
    chunk_in: [Vec<f32>; 2],
    drift: DriftCtrl,
    ratio: f64,
    /// 重采样器固有时延（sinc_len/2），计入水位：总缓冲 = fifo + ready + 内部滞留。
    delay_frames: usize,
    /// PI 测量点（update 时）的水位快照；统计发布用同一点，避免周期内相位偏差。
    measured_frames: usize,
    env: f32,
    env_target: f32,
    hold: [f32; 2],
    gain_smooth: f32,
    active: bool,
    /// 本 epoch 内是否已经激活过一次（= 已经真正拉过音频）。
    ///
    /// 只在第一次激活时置位，欠载/重缓冲不清零：一旦真正开始播放，之后的
    /// 突发裁剪就是"抖动缓冲溢出"，要如实计入 `overruns`。
    ever_played: bool,
    /// 激活前回收掉的积压帧（预缓冲回收，不计入 `overruns`）。
    preroll_discards: u64,
    silent_frames: u64,
    underruns: u64,
    overruns: u64,
    sq_acc: f64,
    sq_cnt: u64,
    sq_ewma: f64,
    sq_seen: bool,
    mean_ms: f64,
    mad_ms: f64,
    /// 启用自适应目标水位（由 EngineConfig 带入）。
    auto_target: bool,
    /// 本实例容量允许的最大目标（ms）。超了就不能再升，
    /// 否则 fifo 容量不够会在 RT 路径上触发扩容分配。
    max_target_ms: f32,
}

impl SourceRt {
    fn new(target_ms: f32, auto_target: bool) -> Self {
        let target_frames = frames_from_ms(target_ms);
        // 缓冲容量 = 2×目标 + 60ms（钳位 [60, 250]ms），留足漂移/抖动余量。
        //
        // 自适应时应按**上限**备容量：目标会在会话中上浮，而 RT 路径
        // 不能扩容（VecDeque 扩容 = 分配）。
        let sizing_ms = if auto_target {
            target_ms.max(AUTO_MAX_MS)
        } else {
            target_ms
        };
        let cap_ms = (sizing_ms * 2.0 + 60.0).clamp(60.0, 250.0);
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
        };
        // 容量必须 ≥ 写入上限（fifo 满时先丢最老再 push、ready 上界 = 段 + 单块输出），
        // 否则 RT 路径会触发 VecDeque 扩容分配。
        rt.fifo.reserve_exact(rt.fifo_cap_samples);
        rt.ready.reserve_exact(READY_CAP_FRAMES * 2);
        rt
    }

    /// 槽位被新流复用（epoch 变化）：清缓冲、复位 PI/包络/统计。容量保留，不 realloc。
    fn reset(&mut self, epoch: u32) {
        self.epoch_seen = epoch;
        // 新的一代流：目标回到本引擎的初始值，别继承上一代被抬高的水位。
        self.target_ms = self.start_ms;
        self.target_frames = frames_from_ms(self.start_ms);
        self.fifo.clear();
        self.ready.clear();
        self.resampler.reset();
        self.ratio = 1.0;
        self.drift.reset();
        self.measured_frames = 0;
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
    }

    /// 管线总缓冲（帧）= fifo + ready + 重采样器内部滞留。
    /// 各处（激活判据、PI、统计）统一用这个口径。
    fn level_frames(&self) -> usize {
        (self.fifo.len() + self.ready.len()) / 2 + self.delay_frames
    }

    /// 从 fifo 取 120 帧喂重采样器，产出进 ready；凑不满一段输出或输入不足即停。
    fn fill_ready(&mut self, need_frames: usize) {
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

    fn step_env(&mut self) {
        if self.env < self.env_target {
            self.env = (self.env + ENV_STEP).min(self.env_target);
        } else if self.env > self.env_target {
            self.env = (self.env - ENV_STEP).max(self.env_target);
        }
    }

    /// 播放一段：激活（预缓冲到位）→ 消费 ready（env/gain 平滑）→
    /// 欠载时保持上一帧电平线性淡出并计一次 underrun。
    fn play_segment(&mut self, seg: &mut [f32], sh: &SlotShared, target_frames: usize) {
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
                self.active = false;
                self.underruns += 1;
                self.env_target = 0.0;
                // 重置积分器：欠载多为网络断续而非漂移，陈旧积分会拖慢重缓冲。
                // 比率回 **1+前馈** 而不是 1.0：时钟差是流属性，重缓冲不该丢掉
                // 这个知识——回 1.0 的话，恢复后 PI 要从零重新追漂移，追上之前
                // 水位一路下滑，容易在重缓冲后立刻二次欠载。前馈未生效（0）时
                // 行为与旧实现一致。
                self.drift.reset();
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

/// RT 端句柄：仅 `mix_into`（播放回调线程独占）。
pub struct ReceiverRt {
    consumer: rtrb::Consumer<PktMsg>,
    shared: Arc<Vec<SlotShared>>,
    slots: Box<[SourceRt]>,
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

    fn drain_ring(&mut self) {
        while let Ok(pkt) = self.consumer.pop() {
            let idx = pkt.slot as usize;
            if idx >= self.slots.len() {
                continue;
            }
            let sh = &self.shared[idx];
            let s = &mut self.slots[idx];
            let epoch = sh.epoch.load(Ordering::Relaxed);
            if epoch != s.epoch_seen {
                s.reset(epoch);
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
            // Hard high-watermark correction (see HIGH_WATER_MARGIN_MS):
            // drop the oldest frames so latency cannot pin at the FIFO
            // capacity when the clock mismatch exceeds the PI clamp.
            let high = s.target_frames + frames_from_ms(HIGH_WATER_MARGIN_MS);
            if s.measured_frames > high {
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
            }
            // 误差 = 目标 − 实际（协议 §3 方向）
            let err_ms = (s.target_frames as f64 - s.measured_frames as f64) / (SR / 1000.0);
            let ff_ppm = f32::from_bits(sh.drift_ff_bits.load(Ordering::Relaxed));
            let ratio = s.drift.update(err_ms as f32, dt_s as f32, ff_ppm);
            s.ratio = ratio;
            // 诊断透出：这三个量能直接区分“误差方向反了”与“积分器饱和”。
            sh.ctrl_err_bits
                .store((err_ms as f32).to_bits(), Ordering::Relaxed);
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
            // 自适应：把控制器算出的目标实时应用到本实例。
            //
            // 目标变了就是 PI 的误差基准变了：差得多时复位积分器，
            // 否则积分会带着旧方向的饱和值把恢复拖向错误方向。
            if s.auto_target {
                let want = f32::from_bits(sh.target_req_bits.load(Ordering::Relaxed));
                if want > 0.0 {
                    let capped = want.min(s.max_target_ms);
                    if (capped - s.target_ms).abs() >= AUTO_RETUNE_MS {
                        s.drift.reset();
                    }
                    if (capped - s.target_ms).abs() > 0.01 {
                        s.target_ms = capped;
                        s.target_frames = frames_from_ms(capped);
                    }
                }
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

/// 非 RT 端槽位簿记（丢包/乱序/会话信息）。
struct SlotInfo {
    joined: bool,
    stream_id: SourceId,
    name: String,
    gain_db: f32,
    muted: bool,
    epoch: u32,
    have_seq: bool,
    next_seq: u32,
    /// 乱序窗内等待按序交付的包；构造上 stash.len() == REORDER_WINDOW 时永不溢出。
    stash: Vec<Option<PktMsg>>,
    delivered: u64,
    lost: u64,
    /// 开始播放前因环形队满而回收的包：属于启动预缓冲，不计入丢包率。
    preroll_dropped: u64,
    late: u64,
    underruns_snapshot: u64,
    rtt_ms: f32,

    // ---- 自适应抖动缓冲（非 RT 侧，网络线程独占）----
    /// 上一包到达时刻（单调时钟 ns）。None = 还没收到过包。
    prev_arrival_ns: Option<u64>,
    /// 上一包的发送端 capture_ts_ns（用于消掉发送节奏）。
    prev_capture_ns: u64,
    /// 当前抖动估计 = 累积赤字的峰峰值（ms）。
    jitter_net_ms: f32,
    /// 相对延迟样本环（帧）：累积的 (到达间隔 − capture 间隔)。
    span_ring: [i32; AUTO_SPAN_WINDOW],
    /// 环写入位置。
    span_pos: usize,
    /// 环中有效样本数。
    span_len: usize,
    /// 当前累积相对延迟（帧）。
    rel_delay_frames: f64,
    /// 预热计数（仅用于判首包）。
    rel_warmup: u32,
    /// 预热起点时刻（ns）。
    rel_warmup_ts: u64,
    /// 预热已完成（累积已归零，可开始出样本）。
    rel_ready: bool,
    /// 漂移前馈：每包瞬时速率样本环（ppm），[`FF_RATE_WINDOW`] 容量。
    ff_rate_ring: std::collections::VecDeque<f64>,
    /// 中位数排序暂存（预分配，避免每 80ms 分配）。
    ff_scratch: Vec<f64>,
    /// 当前平滑后的前馈估计（ppm）。
    ff_ppm: f32,
    /// 重算周期计数。
    ff_pkt_count: u32,
    /// 控制器当前选定的目标水位（ms）。
    auto_target_ms: f32,
    /// 控制器起点（ms）：本引擎配置的目标。换源/重连后回到它，
    /// 而不是固定的 20ms——用户可能选的是 40/85。
    start_ms: f32,
    /// 距上次控制器更新的次数与时间累计（ns）。
    last_ctrl_ns: u64,
    /// 上一次回调里 RT 报的欠载数：增加即触发快速上调。
    underruns_seen: u64,
    /// 下一次控制器 tick 立即上调目标（欠载后置位）。
    auto_boost: bool,
    /// 距上次欠载以来的健康时长（s）。
    healthy_s: f32,
}

impl SlotInfo {
    fn new() -> Self {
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
            ff_rate_ring: std::collections::VecDeque::with_capacity(FF_RATE_WINDOW),
            ff_scratch: Vec::with_capacity(FF_RATE_WINDOW),
            ff_ppm: 0.0,
            ff_pkt_count: 0,
            auto_target_ms: AUTO_START_MS,
            start_ms: AUTO_START_MS,
            last_ctrl_ns: 0,
            underruns_seen: 0,
            auto_boost: false,
            healthy_s: 0.0,
        }
    }

    fn reset_for_release(&mut self) {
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
        self.ff_rate_ring.clear();
        self.ff_ppm = 0.0;
        self.ff_pkt_count = 0;
        self.auto_target_ms = self.start_ms;
        self.last_ctrl_ns = 0;
        self.underruns_seen = 0;
        self.auto_boost = false;
        self.healthy_s = 0.0;
    }

    /// 重算漂移前馈：速率样本环取中位数，EMA 平滑后即新估计。
    /// 调用方（[`ReceiverEngine::observe_network_at`]）负责发布到共享原子。
    fn refresh_drift_ff(&mut self) {
        if self.ff_rate_ring.len() < FF_MIN_SAMPLES {
            return;
        }
        self.ff_scratch.clear();
        self.ff_scratch.extend(self.ff_rate_ring.iter().copied());
        self.ff_scratch
            .sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        let median = self.ff_scratch[self.ff_scratch.len() / 2] as f32;
        self.ff_ppm += FF_EMA * (median - self.ff_ppm);
    }
}

/// 接收端引擎（非 RT 端：网络线程独占，Send 非 Sync）。
pub struct ReceiverEngine {
    cfg: EngineConfig,
    shared: Arc<Vec<SlotShared>>,
    producer: rtrb::Producer<PktMsg>,
    slots: Box<[SlotInfo]>,
    events: VecDeque<EngineEvent>,
}

impl ReceiverEngine {
    /// 构造并返回 (非 RT 引擎, RT 混音器)。两句柄经 SPSC 环 + 原子量通信。
    pub fn new(cfg: EngineConfig) -> (Self, ReceiverRt) {
        let target_ms = clamp_target_ms(cfg.jitter_target_ms);
        let auto_target = cfg.auto_target;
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
            // 控制器起点 = 配置的目标（用户可能选的是 40/85），
            // 否则第一次 tick 会把用户的选择拉回固定的 20ms。
            s.start_ms = target_ms;
            s.auto_target_ms = target_ms;
        }
        let engine = Self {
            shared: Arc::clone(&shared),
            producer,
            slots,
            events: VecDeque::new(),
            cfg,
        };
        if auto_target {
            // 起点就是控制器的初始目标；先写入请求位，
            // 免得 RT 第一帧拿到 0 而跳回默认。
            for sh in shared.iter() {
                sh.target_req_bits
                    .store(target_ms.to_bits(), Ordering::Relaxed);
            }
        }
        let rt = ReceiverRt {
            consumer,
            shared,
            slots: (0..MAX_SOURCES)
                .map(|_| SourceRt::new(target_ms, auto_target))
                .collect(),
        };
        (engine, rt)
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
        msg.slot = slot as u8;
        self.observe_network_at(slot, &h, arrival_ns);
        self.admit(slot, msg);
    }

    /// 网络侧抖动观测 + 自适应目标水位控制器。
    ///
    /// RFC 3550 的做法：对每个包算
    /// `D = (到达时间差) − (发送时间戳差)`，再 `J += (|D| − J)/16`。
    /// 相减把两端时钟偏移消掉了，剩下的就是网络侧抖动。
    ///
    /// `now_ns` 由调用方注入（真实路径取单调时钟，仿真路径取虚拟时钟），
    /// 控制器因此可以被确定性测试，不依赖真实 sleep。
    fn observe_network_at(&mut self, slot: usize, h: &PacketHeader, now_ns: u64) {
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
                // 漂移前馈采样：每包瞬时速率（见 FF_RATE_WINDOW 契约）。
                // 不回归累积量——重基准与停顿台阶会污染斜率；逐包速率的
                // 中位数对两者都稳健。d_cap ≥ 1ns（capture 严格前进才进本分支）。
                //
                // 到达间隔合理性包络 [0.1, 20]×d_cap：过密（收即喂宿主的批量
                // 排空把间隔压成微秒、攒包批内压缩）与过疏（链路停顿）的样本
                // 都不反映时钟速率，剔除。未打戳宿主的样本会全部落在包络外
                // → 前馈自动保持 0，退化为纯 PI，与旧行为完全兼容；打戳宿主
                // 的批内压缩样本同样被剔除，批间正常样本照常入环。
                let lo = d_cap * 0.1;
                let hi = d_cap * 20.0;
                if d_arr >= lo && d_arr <= hi {
                    let rate_ppm = ((d_arr - d_cap) / d_cap) * 1.0e6;
                    info.ff_rate_ring
                        .push_back(rate_ppm.clamp(-FF_SAMPLE_CAP_PPM, FF_SAMPLE_CAP_PPM));
                    if info.ff_rate_ring.len() > FF_RATE_WINDOW {
                        info.ff_rate_ring.pop_front();
                    }
                    info.ff_pkt_count += 1;
                    if info.ff_pkt_count >= FF_RECOMPUTE_EVERY {
                        info.ff_pkt_count = 0;
                        info.refresh_drift_ff();
                        ff_fresh = true;
                    }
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

        // 基线由峰峰值给出：它描述“这段时间缓冲最深被抽多少”，
        // 目标覆盖它 + 余量。为什么还要保留 AIMD boost：
        // 估计器只能看到「已发生」的到达，一旦真欠载（用户已听到爆音），
        // 就得立刻加上去，不能等下一个窗口。
        let want = (AUTO_K * info.jitter_net_ms + AUTO_HEADROOM_MS).clamp(AUTO_MIN_MS, AUTO_MAX_MS);
        let cur = info.auto_target_ms;
        let next = if info.auto_boost {
            info.auto_boost = false;
            info.healthy_s = 0.0;
            (cur + AUTO_BOOST_MS).min(AUTO_MAX_MS)
        } else {
            info.healthy_s += dt_s;
            // 快升：基线比当前高就立刻跟上，但**每 tick 最多 +AUTO_BOOST_MS**。
            // 不限幅的话，一个噪声样本就能把目标直接顶到上限，
            // 而慢降只有 2ms/s，要好十秒才能回来。
            if want > cur {
                (cur + AUTO_BOOST_MS).min(want)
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
    fn slot_for(&mut self, id: SourceId) -> Option<usize> {
        if let Some(i) = self.slot_index_of(id) {
            return Some(i);
        }
        let i = self.slots.iter().position(|s| !s.joined)?;
        let info = &mut self.slots[i];
        info.stream_id = id;
        info.reset_for_release();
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
        // 不清的话：新流会继承旧目标（旧流被抬高到 60ms 就一直 60ms），
        // 旧欠载计数还会让 `events()` 第一次轮询误判“新流在欠载”，
        // 发一条 UnderrunBurst 并触发 +8ms boost。
        let start = clamp_target_ms(self.cfg.jitter_target_ms);
        {
            let sh = &self.shared[i];
            sh.playing.store(false, Ordering::Relaxed);
            sh.level_frames.store(0, Ordering::Relaxed);
            sh.underruns.store(0, Ordering::Relaxed);
            sh.overruns.store(0, Ordering::Relaxed);
            sh.dormant_epoch.store(0, Ordering::Relaxed);
            sh.drift_ff_bits.store(0, Ordering::Relaxed);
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
        msg.slot = slot as u8;
        msg.epoch = self.slots[slot].epoch;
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
    fn admit(&mut self, slot: usize, msg: PktMsg) {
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
            let msg_seq = msg.seq;
            self.deliver(slot, msg);
            self.slots[slot].next_seq = msg_seq.wrapping_add(1);
            self.flush_stash(slot);
        }
    }
}

/// 发送端引擎（采集回调后的发送线程调用；非 RT，允许分配）。
pub struct SenderEngine {
    cfg: EngineConfig,
    stream_id: SourceId,
    seq: u32,
    probe_every: u32,
    pkts_since_probe: u32,
    /// 上一轮 push 的落单半帧（奇数样本数时暂存，凑下一帧）。
    carry: Option<f32>,
    sent_packets: u64,
    rtt_ms: f32,
    rtt_seen: bool,
    sq_ewma: f64,
    sq_seen: bool,
}

impl SenderEngine {
    pub fn new(cfg: EngineConfig, stream_id: SourceId) -> Self {
        Self {
            cfg,
            stream_id,
            seq: 0,
            probe_every: 0,
            pkts_since_probe: 0,
            carry: None,
            sent_packets: 0,
            rtt_ms: 0.0,
            rtt_seen: false,
            sq_ewma: 0.0,
            sq_seen: false,
        }
    }

    pub fn cfg(&self) -> &EngineConfig {
        &self.cfg
    }

    /// PROBE 注入：每 `every_packets` 个音频包后插入一个探测包；0=关闭。
    pub fn set_probe_interval(&mut self, every_packets: u32) {
        self.probe_every = every_packets;
        self.pkts_since_probe = 0;
    }

    /// 喂 PCM（f32 交错）+ 本块起始单调钟时间戳；返回切好的完整 UDP 包（含头）。
    /// 按 120 帧切块（协议 §2 默认分包）；奇数落单样本暂存到下次凑帧。
    pub fn push_pcm(&mut self, pcm: &[f32], ts_ns: u64) -> Vec<Box<[u8]>> {
        let mut packets = Vec::new();
        let mut payload: Vec<u8> = Vec::with_capacity(CHUNK_FRAMES * HB_FORMAT.frame_bytes());
        let mut chunk_frames: u16 = 0;
        let mut offset_frames: u64 = 0;
        let mut samples = self.carry.take().into_iter().chain(pcm.iter().copied());
        while let Some(l) = samples.next() {
            let Some(r) = samples.next() else {
                self.carry = Some(l);
                break;
            };
            payload.extend_from_slice(&l.to_le_bytes());
            payload.extend_from_slice(&r.to_le_bytes());
            chunk_frames += 1;
            if chunk_frames == MAX_FRAMES_PER_PACKET {
                let ts = ts_ns + offset_frames * 1_000_000_000 / 48_000;
                packets.push(self.build_packet(0, chunk_frames, ts, &payload));
                payload.clear();
                offset_frames += CHUNK_FRAMES as u64;
                chunk_frames = 0;
                self.pkts_since_probe += 1;
                self.maybe_emit_probe(&mut packets, ts_ns, offset_frames);
            }
        }
        if chunk_frames > 0 {
            let ts = ts_ns + offset_frames * 1_000_000_000 / 48_000;
            packets.push(self.build_packet(0, chunk_frames, ts, &payload));
            offset_frames += chunk_frames as u64;
            self.pkts_since_probe += 1;
            self.maybe_emit_probe(&mut packets, ts_ns, offset_frames);
        }
        if !pcm.is_empty() {
            let sumsq: f64 = pcm
                .iter()
                .map(|&x| {
                    let v = x as f64;
                    v * v
                })
                .sum();
            let mean_sq = sumsq / pcm.len() as f64;
            self.sq_ewma = if self.sq_seen {
                self.sq_ewma + 0.2 * (mean_sq - self.sq_ewma)
            } else {
                self.sq_seen = true;
                mean_sq
            };
            // 同接收端：静音期不让 EWMA 滑进次正规数（dBFS 会变成 -3000）。
            if self.sq_ewma < LEVEL_FLOOR_POWER {
                self.sq_ewma = 0.0;
            }
        }
        packets
    }

    /// pong：RTT=(t4−t1)（协议 §1）。调用方须保证 t4 与 t1 同钟域且 ≥ t1；
    /// 非法样本（倒退）忽略。
    pub fn on_pong(&mut self, t1_ns: u64, t4_ns: u64) {
        if t4_ns < t1_ns {
            return;
        }
        let rtt_ms = (t4_ns - t1_ns) as f32 / 1e6;
        self.rtt_ms = if self.rtt_seen {
            self.rtt_ms + 0.25 * (rtt_ms - self.rtt_ms)
        } else {
            self.rtt_seen = true;
            rtt_ms
        };
    }

    pub fn stats(&self) -> SenderStats {
        let level_dbfs = if self.sq_seen && self.sq_ewma > 0.0 {
            (10.0 * self.sq_ewma.log10()) as f32
        } else {
            -120.0
        };
        SenderStats {
            stream_id: self.stream_id,
            rtt_ms: self.rtt_ms,
            sent_packets: self.sent_packets,
            level_dbfs,
        }
    }

    fn build_packet(&mut self, flags: u8, frames: u16, ts_ns: u64, payload: &[u8]) -> Box<[u8]> {
        let mut hdr = [0u8; HEADER_LEN];
        PacketHeader {
            flags,
            stream_id: self.stream_id,
            seq: self.seq,
            capture_ts_ns: ts_ns,
            frames,
        }
        .encode_into(&mut hdr);
        let mut buf = Vec::with_capacity(HEADER_LEN + payload.len());
        buf.extend_from_slice(&hdr);
        buf.extend_from_slice(payload);
        self.seq = self.seq.wrapping_add(1);
        self.sent_packets += 1;
        buf.into_boxed_slice()
    }

    fn maybe_emit_probe(&mut self, packets: &mut Vec<Box<[u8]>>, ts_ns: u64, offset_frames: u64) {
        if self.probe_every == 0 || self.pkts_since_probe < self.probe_every {
            return;
        }
        let ts = ts_ns + offset_frames * 1_000_000_000 / 48_000;
        let pulse: [f32; 2] = [1.0, 1.0];
        let mut payload = [0u8; 8];
        payload[0..4].copy_from_slice(&pulse[0].to_le_bytes());
        payload[4..8].copy_from_slice(&pulse[1].to_le_bytes());
        packets.push(self.build_packet(FLAG_PROBE, 1, ts, &payload));
        self.pkts_since_probe = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::packet::PacketError;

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
        // ±1% 钳位：10ms 误差 → 4000ppm（未触顶）；30ms → 触顶 1%。
        assert!(
            (d.update(10.0, 0.01, 0.0) - 1.004).abs() < 1e-12,
            "+10ms 误差应为 +4000ppm"
        );
        assert!(
            (d.update(30.0, 0.01, 0.0) - 1.01).abs() < 1e-12,
            "+30ms 应打满 +1%"
        );
        assert!(
            (d.update(-30.0, 0.01, 0.0) - RATIO_MIN).abs() < 1e-12,
            "-30ms 应打满倒数域下限（0.99 会被 rubato 拒绝）"
        );
        d = DriftCtrl::new();
        let mut prev = 1.0;
        for _ in 0..2000 {
            let r = d.update(0.1, 0.01, 0.0); // 持续 0.1ms 误差 → 积分增长
            assert!(r >= prev - 1e-12);
            prev = r;
        }
        assert!(prev > 1.0002, "积分项应把比率推过 +100ppm，实际 {prev}");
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
}
