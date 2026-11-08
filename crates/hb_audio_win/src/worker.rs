//! Shared stream-worker infrastructure for the capture and playback workers:
//! stream health reporting, the restart backoff, a stop-interruptible sleep
//! and the per-thread COM (MTA) initialization guard.

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::time::Duration;

use crate::AudioError;

/// 采集/播放线程重启退避上限：1s → 2s → 4s → 5s 封顶，避免空转。
pub(crate) const MAX_RESTART_BACKOFF: Duration = Duration::from_secs(5);

/// 流循环退出原因：主动停止（无需重启）还是底层流失效（需要重建）。
pub(crate) enum StreamExit {
    Stopped,
    Failed(String),
}

/// 可被 `stop` 打断的睡眠；返回 true 表示收到停止信号。
pub(crate) fn sleep_unless_stopped(stop: &AtomicBool, d: Duration) -> bool {
    let step = Duration::from_millis(50);
    let mut left = d;
    while !left.is_zero() {
        if stop.load(Ordering::Relaxed) {
            return true;
        }
        let s = left.min(step);
        std::thread::sleep(s);
        left = left.saturating_sub(s);
    }
    stop.load(Ordering::Relaxed)
}

/// 流健康度：由流线程写、上层（watchdog / 界面）读（读写分离）。
///
/// 存在的原因：流线程此前遇到 WASAPI 错误（设备失效、默认设备切换、采样率
/// 被别的程序改、驱动重置）会**静默退出**，会话却仍显示"已连接"、发包为 0，
/// 用户看到的是"连上了但没声音"，日志里也查不到任何痕迹
/// （2026-11-08 现场：sent 冻结在 25560，lvl 冻结在 -63，rtt 仍在跳）。
#[derive(Debug, Default)]
pub struct StreamHealth {
    restarts: AtomicU32,
    last_error: Mutex<Option<String>>,
}

impl StreamHealth {
    pub(crate) fn note_restart(&self) {
        self.restarts.fetch_add(1, Ordering::Relaxed);
    }

    pub(crate) fn note_error(&self, msg: String) {
        if let Ok(mut slot) = self.last_error.lock() {
            *slot = Some(msg);
        }
    }

    /// 流线程因底层流失效而重建的次数。
    pub fn restarts(&self) -> u32 {
        self.restarts.load(Ordering::Relaxed)
    }

    /// 最近一次流错误（成功重建后仍保留，便于事后取证）。
    pub fn last_error(&self) -> Option<String> {
        self.last_error.lock().ok().and_then(|g| g.clone())
    }
}

/// Per-thread COM (MTA) initialization guard: `initialize_mta()` exactly once
/// at construction, the balancing `deinitialize()` on drop (thread exit,
/// including early returns and unwinding).
///
/// wasapi 0.26 的 [`wasapi::initialize_mta`] 直接透传 `CoInitializeEx`：
/// S_OK 与 S_FALSE 都是**成功**（S_FALSE = 本线程此前已初始化过 MTA），按
/// 微软契约两种情况都必须配对一次 CoUninitialize；失败（典型是
/// RPC_E_CHANGED_MODE，线程已处于 STA）时不持有引用计数，Drop 绝不能调用
/// [`wasapi::deinitialize`]。
///
/// 每个 worker / 枚举线程入口各建一个 guard：自愈循环里反复 setup() 只借用
/// 线程级初始化，不会重复 CoInitializeEx。
pub(crate) struct ComMta {
    initialized: bool,
}

impl ComMta {
    pub(crate) fn new() -> Result<Self, AudioError> {
        let hr = wasapi::initialize_mta();
        if hr.is_ok() {
            Ok(Self { initialized: true })
        } else {
            Err(AudioError::Backend(format!(
                "CoInitializeEx(MTA) failed: {hr}"
            )))
        }
    }
}

impl Drop for ComMta {
    fn drop(&mut self) {
        if self.initialized {
            wasapi::deinitialize();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sleep_unless_stopped_returns_early_on_stop() {
        let stop = AtomicBool::new(false);
        // Not stopped: sleeps out the full (tiny) duration, reports false.
        assert!(!sleep_unless_stopped(&stop, Duration::from_millis(1)));
        stop.store(true, Ordering::Relaxed);
        // Stop flag short-circuits the remaining time.
        assert!(sleep_unless_stopped(&stop, Duration::from_millis(60_000)));
    }

    #[test]
    fn stream_health_read_write_round_trip() {
        let health = StreamHealth::default();
        assert_eq!(health.restarts(), 0);
        assert_eq!(health.last_error(), None);
        health.note_restart();
        health.note_restart();
        health.note_error("boom".to_owned());
        assert_eq!(health.restarts(), 2);
        assert_eq!(health.last_error().as_deref(), Some("boom"));
    }
}
