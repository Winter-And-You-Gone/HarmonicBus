//! Monotonic clock and lock-free diagnostic counters for RT troubleshooting.

use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};

/// 单调时钟（ns）。抖动测量只关心差值，不关心起点。
pub(super) fn monotonic_ns() -> u64 {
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
pub(super) static CB_COUNT: AtomicU64 = AtomicU64::new(0);
pub(super) static CB_LAST_FRAMES: AtomicU32 = AtomicU32::new(0);
pub(super) static CB_MAX_FRAMES: AtomicU32 = AtomicU32::new(0);
pub(super) static RES_ERR_COUNT: AtomicU64 = AtomicU64::new(0);
pub(super) static FILL_ITERS: AtomicU64 = AtomicU64::new(0);
/// 诊断：单次回调请求的帧数**大于该槽位缓冲目标**的回调次数。
///
/// 出现即代表平台契约被破坏：一次回调要播的音频比抖动缓冲能存的还多，无论目标
/// 水位怎么调都必然欠载（切碎了也补不回来）。真机案例：OHAudio 延迟模式传错枚举
/// 值，回调 4458 帧 = 92.9ms，而目标是 20–60ms——症状正是 underruns 与 overruns
/// 同时增长。这里只计数、不打日志（RT 路径禁止 syscall），由诊断面板读出来。
pub(super) static CB_OVER_TARGET: AtomicU64 = AtomicU64::new(0);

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

/// 诊断：本次进程里「单次回调请求帧数 > 槽位缓冲目标」的回调次数。
///
/// 非零即说明平台回调粒度已经大于抖动缓冲深度——这是必然欠载，不是抖动问题，
/// 调目标水位没有用（见 `CB_OVER_TARGET`）。
pub fn diag_callbacks_over_target() -> u64 {
    CB_OVER_TARGET.load(Ordering::Relaxed)
}
