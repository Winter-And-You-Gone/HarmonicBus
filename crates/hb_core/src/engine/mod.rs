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

mod diagnostics;
mod receiver;
mod resample;
mod sender;
mod source;
#[cfg(test)]
mod tests;

pub use diagnostics::{diag_callbacks_over_target, diag_counters, now_ns};
pub use receiver::{ReceiverEngine, ReceiverRt};
pub use sender::SenderEngine;

use crate::packet::MAX_FRAMES_PER_PACKET;
use crate::types::HB_FORMAT;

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
/// 缺口跳过（真丢包）时的轻量 PLC 淡出长度（帧）：1.25ms @48kHz（半包）。
/// 远小于最小缺口 (REORDER_WINDOW+1)×2.5ms = 12.5ms，避免人为制造延迟堆积。
const PLC_FADE_OUT_FRAMES: usize = CHUNK_FRAMES / 2;
/// 缺口后首包淡入长度（帧）：0.67ms @48kHz，消除从 0 恢复到首样本的阶跃爆音。
const PLC_FADE_IN_FRAMES: usize = 32;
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
/// PI 比例增益（每 ms 滤波后水位误差的 ppm 贡献）；±5ms 误差 → ±1400ppm，
/// ±18ms 误差即可覆盖 ±5000ppm 跨设备时钟差（水位留在目标+20ms 内）。
const KP: f64 = 2.8e-4;
/// PI 积分增益（每 ms·s 的 ppm 贡献）；与 KP=2.8e-4、CTRL_ERR_TAU_S=0.4s 构成 ~66° 相位裕度，
/// 兼顾快速无过冲收敛与低频抗扰。
const KI: f64 = 2.5e-5;
const INTEG_LIMIT: f64 = MAX_DEV / KI;
/// 水位误差一阶低通时间常数（s）：送入 PI 前滤除 WASAPI 10ms / Wi-Fi 20ms 攒包锯齿
/// （50Hz 衰减 ~42dB），避免平稳期瞬时锯齿被 KP 放大成 ±6000–8000ppm 漂移摆动。
const CTRL_ERR_TAU_S: f64 = 0.4;
/// 漂移前馈：按发送采集时间分桶（0.5s），每桶取最小相对延迟点（下包络），
/// 消除 WASAPI 10ms 攒包与 Wi-Fi A-MPDU 突发投递造成的逐包间隔偏置。
/// 对相隔 FF_BUCKET_STRIDE 桶的下包络点求斜率，剔除超界离群（停顿台阶、
/// 未打戳批量排空）后取中位数并 EMA 平滑。前馈测的是「发送采集钟↔接收单调钟」
/// 的跨设备分量；DAC↔系统钟残差仍由 PI 的 I 项吸收，钳位语义不变。
const FF_BUCKET_NS: u64 = 500_000_000;
/// 每桶至少包含的包数（16 包 = 40ms），避免稀疏断档桶产出噪声点。
const FF_BUCKET_MIN_PKTS: u32 = 16;
/// 下包络桶滑动窗口大小（16 × 0.5s = 8s）。
const FF_BUCKET_WINDOW: usize = 16;
/// 计算斜率时的跨桶步长（2 桶 ≈ 1.0s），避免相邻桶边界效应放大噪声。
const FF_BUCKET_STRIDE: usize = 2;
/// 信任中位数前需要的最少桶数（4 桶 = 2s）。
const FF_MIN_BUCKETS: usize = 4;
/// 有效斜率对的最少数量。
const FF_MIN_VALID_PAIRS: usize = 2;
/// 跨桶斜率合理性上限（ppm）：超过 ±1.5% 视为停顿台阶或未打戳批量排空，剔除。
const FF_MAX_VALID_PPM: f64 = 15_000.0;
/// 中位数 → 前馈输出的一阶平滑（0.5s 步长，时间常数 ≈ 2s）。
const FF_EMA: f32 = 0.25;
/// 前馈单样本截断（ppm），与 ±1% 重采样钳位对齐。
const FF_SAMPLE_CAP_PPM: f64 = 10_000.0;
/// 积分门限：滤波后误差超过 ±4ms 时冻结积分——预缓冲过冲/突发丢包的大误差只允许
/// P 项响应，否则积分器在暂态期间绕满，恢复后会把比率拖向错误方向。
const INTEG_GATE_MS: f64 = 4.0;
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
/// 余量（ms）：覆盖系统调度、Oboe 回调粒度与 20ms 攒包锯齿谷底余量。
/// 纯有线（jitter ≈ 0–2ms）仍受 AUTO_MIN_MS=12ms 下限主导，不会抬高有线延迟。
const AUTO_HEADROOM_MS: f32 = 10.0;
const AUTO_MIN_MS: f32 = 12.0;
/// 自适应上限（ms）。
///
/// 为什么是 60 而不是手动档的 85：本软件是屏幕音频转发，配视频看时
/// 音频延迟就是口型不同步。60ms 已接近可容忍上限；
/// 85 留给“纯听、不在乎同步”的手动场景。
const AUTO_MAX_MS: f32 = 60.0;
/// 弱网/突发弹性上限（ms）：持续欠载、持续高丢包或观测到 >AUTO_MAX_MS 的真实网络尖峰
/// （如手机 5GHz Wi-Fi 周期性 90–120ms 扫描停顿）时，临时放宽至此上限；
/// 静态预分配 FIFO 容量 = 2×150+60 = 360ms（≈135 KiB/槽，8 槽共 ≈1.08 MiB），RT 零分配。
/// 正常有线/无尖峰 5GHz 不会触发。
pub const AUTO_ELASTIC_MAX_MS: f32 = 150.0;
/// 触发上限放宽所需的连续/累计欠载 boost 次数。
const AUTO_ELASTIC_UNDERRUN_TRIGGER: u32 = 3;
/// 视为“高丢包”的单 tick 区间丢包率阈值（%）。
const AUTO_ELASTIC_LOSS_PCT: f32 = 5.0;
/// 触发上限放宽所需的连续高丢包 tick 数（0.1s/tick → 0.5s）。
const AUTO_ELASTIC_LOSS_TICKS: u32 = 5;
/// 弹性上限开始回落前需要保持的无欠载/无高丢包时长（s）。
const AUTO_ELASTIC_HOLD_S: f32 = 15.0;
/// 弹性上限缓慢回落速率（ms/s）。
const AUTO_ELASTIC_DOWN_MS_PER_S: f32 = 2.0;
/// 真实大尖峰（>AUTO_MAX_MS）后的记忆保持时长（s）：覆盖真机 5GHz Wi-Fi
/// 每 25–321s（中位数 66s）的周期性 90–120ms 停顿，避免尖峰刚过就回落被下次击穿。
const AUTO_SPIKE_HOLD_S: f32 = 180.0;
/// 尖峰记忆保持期满后的慢衰减速率（ms/s）：无复发时平滑退回常态低延迟。
const AUTO_SPIKE_DOWN_MS_PER_S: f32 = 0.5;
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
/// 保护兜底；不能让它把常态水位永久拉满。与 AUTO_ELASTIC_MAX_MS 对齐以完整量测 90–120ms 尖峰。
const AUTO_DEFICIT_CAP_MS: f32 = 150.0;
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

fn frames_from_ms(ms: f32) -> usize {
    (ms as f64 * SR / 1000.0) as usize
}
