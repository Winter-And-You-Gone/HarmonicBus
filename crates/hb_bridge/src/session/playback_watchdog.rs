//! Caller-level playback watchdog for receiver sessions.
//!
//! `hb_audio_android` deliberately does not rebuild a dead Oboe stream in-worker
//! (oboe-rs transfers the callback closure into C++ ownership with no move-back
//! API; rebuilding in-worker would alias `ReceiverRt`). Instead, on stream
//! death (`Error::Disconnected`, route change, AudioFlinger `AT::remove`, or
//! callback stall) the Oboe supervisor exits cleanly, `is_finished()` becomes
//! `true`, and dropping the handle returns `ReceiverRt` to `rt_slot`.
//!
//! This module watches the active playback handle on a dedicated non-RT thread
//! (`hb-bridge-rx-watchdog`), drops dead handles, takes `ReceiverRt` back from
//! `rt_slot`, and re-opens playback with bounded exponential backoff that is
//! immediately interruptible by `stop()`.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, TryLockError};
use std::time::{Duration, Instant};

use super::snapshot::RxShared;

/// Default watchdog poll interval when the stream is healthy.
pub(crate) const WATCHDOG_POLL: Duration = Duration::from_millis(250);

/// Backoff schedule for consecutive rebuild attempts (`0.2s -> 0.5s -> 1s -> 2s -> 5s` cap).
pub(crate) const REBUILD_BACKOFF_STEPS: &[Duration] = &[
    Duration::from_millis(200),
    Duration::from_millis(500),
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(5),
];

/// Uniform health surface across `hb_audio_win`, `hb_audio_android`, and
/// `hb_audio_ohos` output handles (and fake handles in unit tests).
pub(crate) trait PlaybackHandle: Send + 'static {
    fn is_finished(&self) -> bool;
    fn restarts(&self) -> u32;
    fn last_error(&self) -> Option<String>;
}

/// Shared playback ownership between `ReceiverCore::switch_output_device`,
/// `ReceiverCore::stop`, and the watchdog thread.
pub(crate) struct PlaybackSlot<H> {
    pub handle: Option<H>,
    pub device: Option<String>,
    pub device_mode: bool,
}

/// Interruptible stop signal shared between `ReceiverCore::stop` and the
/// playback watchdog so backoff sleeps terminate immediately on shutdown.
pub(crate) struct StopSignal {
    stop: Arc<AtomicBool>,
    mu: Mutex<bool>,
    cv: Condvar,
}

impl StopSignal {
    pub(crate) fn new(stop: Arc<AtomicBool>) -> Self {
        Self {
            stop,
            mu: Mutex::new(false),
            cv: Condvar::new(),
        }
    }

    pub(crate) fn notify(&self) {
        self.stop.store(true, Ordering::SeqCst);
        let mut stopped = self.mu.lock().unwrap_or_else(|p| p.into_inner());
        *stopped = true;
        self.cv.notify_all();
    }

    pub(crate) fn is_stopped(&self) -> bool {
        self.stop.load(Ordering::SeqCst)
    }

    /// Sleep up to `dur`, waking immediately if [`Self::notify`] is called.
    /// Returns `true` if stopped.
    pub(crate) fn wait_interruptible(&self, dur: Duration) -> bool {
        if self.is_stopped() {
            return true;
        }
        let deadline = Instant::now() + dur;
        let mut stopped = self.mu.lock().unwrap_or_else(|p| p.into_inner());
        loop {
            if *stopped || self.is_stopped() {
                return true;
            }
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            let (guard, result) = self
                .cv
                .wait_timeout(stopped, deadline.saturating_duration_since(now))
                .unwrap_or_else(|p| p.into_inner());
            stopped = guard;
            if *stopped || self.is_stopped() {
                return true;
            }
            if result.timed_out() {
                return false;
            }
        }
    }
}

/// Bounded exponential backoff state machine.
#[derive(Debug)]
pub(crate) struct RebuildBackoff {
    steps: &'static [Duration],
    attempt: usize,
}

impl RebuildBackoff {
    pub(crate) fn new(steps: &'static [Duration]) -> Self {
        Self { steps, attempt: 0 }
    }

    pub(crate) fn next_delay(&mut self) -> Duration {
        if self.steps.is_empty() {
            return Duration::from_secs(1);
        }
        let idx = self.attempt.min(self.steps.len() - 1);
        self.attempt = self.attempt.saturating_add(1);
        self.steps[idx]
    }

    pub(crate) fn reset(&mut self) {
        self.attempt = 0;
    }
}

fn set_last_error(shared: &RxShared, msg: String) {
    if let Ok(mut slot) = shared.playback_last_error.lock() {
        *slot = Some(msg);
    }
}

/// Run the caller-level playback watchdog loop until `stop_signal` fires.
///
/// Lock discipline (prevents deadlocks with `ReceiverCore::stop` and
/// `switch_output_device`):
/// - Never locks `ReceiverCore::inner`.
/// - Uses `switch_lock.try_lock()` so `stop()` holding `switch_lock` while
///   joining this thread can never deadlock.
/// - Never holds `playback` mutex while dropping a dead handle or calling
///   `opener` (which may block up to platform ready timeout and takes `rt_slot`
///   on failure).
#[allow(clippy::too_many_arguments)]
pub(crate) fn run_playback_watchdog<H, Rt, F>(
    playback: Arc<Mutex<PlaybackSlot<H>>>,
    rt_slot: Arc<Mutex<Option<Rt>>>,
    switch_lock: Arc<Mutex<()>>,
    stop_signal: Arc<StopSignal>,
    shared: Arc<RxShared>,
    poll_interval: Duration,
    backoff_steps: &'static [Duration],
    mut opener: F,
) where
    H: PlaybackHandle,
    Rt: Send + 'static,
    F: FnMut(&Option<String>, Rt, Arc<Mutex<Option<Rt>>>) -> anyhow::Result<H>,
{
    let mut backoff = RebuildBackoff::new(backoff_steps);
    let mut next_retry_at: Option<Instant> = None;
    let mut caller_restarts: u32 = 0;
    let mut last_backend_restarts: u32 = 0;

    loop {
        if stop_signal.is_stopped() {
            break;
        }

        let switch_guard = match switch_lock.try_lock() {
            Ok(g) => g,
            Err(TryLockError::WouldBlock) => {
                // `switch_output_device` or `stop()` is active; yield cleanly.
                if stop_signal.wait_interruptible(Duration::from_millis(25)) {
                    break;
                }
                continue;
            }
            Err(TryLockError::Poisoned(p)) => p.into_inner(),
        };

        if stop_signal.is_stopped() {
            drop(switch_guard);
            break;
        }

        enum Action<H> {
            Healthy,
            Died { dead: H, reason: String },
            WaitBackoff(Duration),
            Rebuild { device: Option<String> },
            Exit,
        }

        let action = {
            let mut slot = playback.lock().unwrap_or_else(|p| p.into_inner());
            if !slot.device_mode {
                Action::Exit
            } else if let Some(h) = slot.handle.as_ref() {
                let backend_restarts = h.restarts();
                if backend_restarts != last_backend_restarts {
                    last_backend_restarts = backend_restarts;
                    shared.playback_restarts.store(
                        caller_restarts.saturating_add(backend_restarts),
                        Ordering::Relaxed,
                    );
                }
                if h.is_finished() {
                    let reason = h
                        .last_error()
                        .unwrap_or_else(|| "playback worker exited unexpectedly".to_owned());
                    let dead = slot.handle.take().expect("checked Some above");
                    Action::Died { dead, reason }
                } else {
                    Action::Healthy
                }
            } else if let Some(when) = next_retry_at {
                let now = Instant::now();
                if when > now {
                    Action::WaitBackoff(when.saturating_duration_since(now).min(poll_interval))
                } else {
                    Action::Rebuild {
                        device: slot.device.clone(),
                    }
                }
            } else {
                Action::Rebuild {
                    device: slot.device.clone(),
                }
            }
        };

        let sleep_for = match action {
            Action::Exit => {
                drop(switch_guard);
                break;
            }
            Action::Healthy => {
                backoff.reset();
                next_retry_at = None;
                shared.playback_rebuilding.store(false, Ordering::Relaxed);
                poll_interval
            }
            Action::Died { dead, reason } => {
                set_last_error(&shared, reason.clone());
                shared.playback_rebuilding.store(true, Ordering::Relaxed);
                let delay = backoff.next_delay();
                eprintln!(
                    "hb_bridge rx: playback stream died ({reason}), rebuilding in {} ms",
                    delay.as_millis()
                );
                // Dropping the dead handle joins its supervisor (bounded) so
                // `ParkedRt::drop` returns `ReceiverRt` to `rt_slot`.
                drop(dead);
                next_retry_at = Some(Instant::now() + delay);
                delay
            }
            Action::WaitBackoff(rem) => rem,
            Action::Rebuild { device } => {
                let rt = rt_slot.lock().unwrap_or_else(|p| p.into_inner()).take();
                match rt {
                    None => {
                        set_last_error(
                            &shared,
                            "mixer handle not yet returned by previous playback worker".to_owned(),
                        );
                        shared.playback_rebuilding.store(true, Ordering::Relaxed);
                        let delay = backoff.next_delay();
                        eprintln!(
                            "hb_bridge rx: playback rebuild waiting for mixer handle, retry in {} ms",
                            delay.as_millis()
                        );
                        next_retry_at = Some(Instant::now() + delay);
                        delay
                    }
                    Some(rt) => match opener(&device, rt, Arc::clone(&rt_slot)) {
                        Ok(new_handle) => {
                            {
                                let mut slot = playback.lock().unwrap_or_else(|p| p.into_inner());
                                slot.handle = Some(new_handle);
                            }
                            caller_restarts = caller_restarts.saturating_add(1);
                            last_backend_restarts = 0;
                            shared
                                .playback_restarts
                                .store(caller_restarts, Ordering::Relaxed);
                            shared.playback_rebuilding.store(false, Ordering::Relaxed);
                            backoff.reset();
                            next_retry_at = None;
                            eprintln!(
                                "hb_bridge rx: playback stream rebuilt (restarts={caller_restarts})"
                            );
                            poll_interval
                        }
                        Err(e) => {
                            let msg = format!("rebuild failed: {e:#}");
                            set_last_error(&shared, msg);
                            shared.playback_rebuilding.store(true, Ordering::Relaxed);
                            let delay = backoff.next_delay();
                            eprintln!(
                                "hb_bridge rx: playback rebuild failed ({e:#}), retry in {} ms",
                                delay.as_millis()
                            );
                            next_retry_at = Some(Instant::now() + delay);
                            delay
                        }
                    },
                }
            }
        };

        drop(switch_guard);
        if stop_signal.wait_interruptible(sleep_for) {
            break;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;

    /// Fake mixer state: tracks an identity/counter to prove the exact same
    /// `Rt` instance is preserved across rebuilds and never leaked or cloned.
    #[derive(Debug)]
    struct FakeRt {
        session_tag: u64,
        mix_calls: usize,
    }

    struct FakeHandle {
        finished: Arc<AtomicBool>,
        error: Mutex<Option<String>>,
        rt: Option<FakeRt>,
        park: Arc<Mutex<Option<FakeRt>>>,
    }

    impl FakeHandle {
        fn new(rt: FakeRt, park: Arc<Mutex<Option<FakeRt>>>) -> (Self, Arc<AtomicBool>) {
            let finished = Arc::new(AtomicBool::new(false));
            (
                Self {
                    finished: Arc::clone(&finished),
                    error: Mutex::new(None),
                    rt: Some(rt),
                    park,
                },
                finished,
            )
        }

        fn with_error(self, msg: &str) -> Self {
            *self.error.lock().unwrap() = Some(msg.to_owned());
            self
        }
    }

    impl Drop for FakeHandle {
        fn drop(&mut self) {
            if let Some(rt) = self.rt.take()
                && let Ok(mut slot) = self.park.lock()
            {
                *slot = Some(rt);
            }
        }
    }

    impl PlaybackHandle for FakeHandle {
        fn is_finished(&self) -> bool {
            self.finished.load(Ordering::Acquire)
        }

        fn restarts(&self) -> u32 {
            0
        }

        fn last_error(&self) -> Option<String> {
            self.error.lock().unwrap().clone()
        }
    }

    #[test]
    fn backoff_progresses_and_caps_then_resets() {
        let mut b = RebuildBackoff::new(REBUILD_BACKOFF_STEPS);
        assert_eq!(b.next_delay(), Duration::from_millis(200));
        assert_eq!(b.next_delay(), Duration::from_millis(500));
        assert_eq!(b.next_delay(), Duration::from_secs(1));
        assert_eq!(b.next_delay(), Duration::from_secs(2));
        assert_eq!(b.next_delay(), Duration::from_secs(5));
        // Capped at 5s on subsequent failures.
        assert_eq!(b.next_delay(), Duration::from_secs(5));
        assert_eq!(b.next_delay(), Duration::from_secs(5));
        // Reset restores initial step.
        b.reset();
        assert_eq!(b.next_delay(), Duration::from_millis(200));
    }

    #[test]
    fn watchdog_rebuilds_dead_stream_and_preserves_rt_state() {
        static FAST_BACKOFF: &[Duration] = &[Duration::from_millis(10), Duration::from_millis(20)];

        let rt_slot = Arc::new(Mutex::new(None));
        let initial_rt = FakeRt {
            session_tag: 0xBEEF,
            mix_calls: 42,
        };
        let (handle, finished_flag) = FakeHandle::new(initial_rt, Arc::clone(&rt_slot));
        let handle = handle.with_error("output stream error: Disconnected");

        let playback = Arc::new(Mutex::new(PlaybackSlot {
            handle: Some(handle),
            device: None,
            device_mode: true,
        }));
        let switch_lock = Arc::new(Mutex::new(()));
        let stop = Arc::new(AtomicBool::new(false));
        let stop_signal = Arc::new(StopSignal::new(Arc::clone(&stop)));
        let shared = Arc::new(RxShared::default());

        let open_attempts = Arc::new(AtomicUsize::new(0));
        let open_attempts_c = Arc::clone(&open_attempts);

        let thread = std::thread::spawn({
            let playback = Arc::clone(&playback);
            let rt_slot = Arc::clone(&rt_slot);
            let switch_lock = Arc::clone(&switch_lock);
            let stop_signal = Arc::clone(&stop_signal);
            let shared = Arc::clone(&shared);
            move || {
                run_playback_watchdog(
                    playback,
                    rt_slot,
                    switch_lock,
                    stop_signal,
                    shared,
                    Duration::from_millis(10),
                    FAST_BACKOFF,
                    move |_dev, mut rt, park| {
                        let n = open_attempts_c.fetch_add(1, Ordering::SeqCst);
                        if n == 0 {
                            // First rebuild fails: must return rt to park slot!
                            *park.lock().unwrap() = Some(rt);
                            anyhow::bail!("audio service restarting");
                        }
                        rt.mix_calls += 1;
                        let (h, _) = FakeHandle::new(rt, park);
                        Ok(h)
                    },
                );
            }
        });

        // Simulate Oboe stream death.
        finished_flag.store(true, Ordering::Release);

        // Wait up to 2s for rebuild to succeed.
        let deadline = Instant::now() + Duration::from_secs(2);
        while shared.playback_restarts.load(Ordering::Relaxed) < 1 {
            assert!(
                Instant::now() < deadline,
                "watchdog did not rebuild in time"
            );
            std::thread::sleep(Duration::from_millis(10));
        }

        assert!(!shared.playback_rebuilding.load(Ordering::Relaxed));
        assert!(open_attempts.load(Ordering::SeqCst) >= 2);
        assert!(
            shared
                .playback_last_error
                .lock()
                .unwrap()
                .as_deref()
                .is_some(),
            "last_error should be retained for post-mortem"
        );

        stop_signal.notify();
        thread.join().unwrap();

        // Drop the rebuilt handle and verify the exact same FakeRt returned
        // intact with preserved state (no leak, no double-use).
        drop(playback.lock().unwrap().handle.take());
        let final_rt = rt_slot
            .lock()
            .unwrap()
            .take()
            .expect("FakeRt must be returned to parking slot on drop");
        assert_eq!(final_rt.session_tag, 0xBEEF);
        assert_eq!(final_rt.mix_calls, 43);
    }

    #[test]
    fn stop_interrupts_long_backoff_immediately() {
        static LONG_BACKOFF: &[Duration] = &[Duration::from_secs(30)];

        let rt_slot = Arc::new(Mutex::new(None));
        let (handle, finished_flag) = FakeHandle::new(
            FakeRt {
                session_tag: 1,
                mix_calls: 0,
            },
            Arc::clone(&rt_slot),
        );
        finished_flag.store(true, Ordering::Release);

        let playback = Arc::new(Mutex::new(PlaybackSlot {
            handle: Some(handle),
            device: None,
            device_mode: true,
        }));
        let switch_lock = Arc::new(Mutex::new(()));
        let stop = Arc::new(AtomicBool::new(false));
        let stop_signal = Arc::new(StopSignal::new(Arc::clone(&stop)));
        let shared = Arc::new(RxShared::default());

        let thread = std::thread::spawn({
            let playback = Arc::clone(&playback);
            let rt_slot = Arc::clone(&rt_slot);
            let switch_lock = Arc::clone(&switch_lock);
            let stop_signal = Arc::clone(&stop_signal);
            let shared = Arc::clone(&shared);
            move || {
                run_playback_watchdog(
                    playback,
                    rt_slot,
                    switch_lock,
                    stop_signal,
                    shared,
                    Duration::from_millis(10),
                    LONG_BACKOFF,
                    |_dev, rt, park| {
                        *park.lock().unwrap() = Some(rt);
                        anyhow::bail!("still down")
                    },
                );
            }
        });

        // Wait until watchdog enters the 30s backoff sleep.
        let deadline = Instant::now() + Duration::from_secs(2);
        while !shared.playback_rebuilding.load(Ordering::Relaxed) {
            assert!(
                Instant::now() < deadline,
                "watchdog did not enter rebuilding"
            );
            std::thread::sleep(Duration::from_millis(5));
        }

        let stop_started = Instant::now();
        stop_signal.notify();
        thread.join().unwrap();
        assert!(
            stop_started.elapsed() < Duration::from_millis(500),
            "stop must interrupt 30s backoff immediately, took {:?}",
            stop_started.elapsed()
        );
        // Rt was safely returned when the dead handle was dropped.
        assert!(rt_slot.lock().unwrap().is_some());
    }

    #[test]
    fn watchdog_retries_cleanly_when_rt_return_is_delayed() {
        static FAST_BACKOFF: &[Duration] = &[Duration::from_millis(10)];

        let rt_slot: Arc<Mutex<Option<FakeRt>>> = Arc::new(Mutex::new(None));
        // Start with handle=None and rt_slot=None (simulates wedged old worker
        // that hasn't dropped ParkedRt yet).
        let playback: Arc<Mutex<PlaybackSlot<FakeHandle>>> = Arc::new(Mutex::new(PlaybackSlot {
            handle: None,
            device: None,
            device_mode: true,
        }));
        let switch_lock = Arc::new(Mutex::new(()));
        let stop = Arc::new(AtomicBool::new(false));
        let stop_signal = Arc::new(StopSignal::new(Arc::clone(&stop)));
        let shared = Arc::new(RxShared::default());

        let thread = std::thread::spawn({
            let playback = Arc::clone(&playback);
            let rt_slot = Arc::clone(&rt_slot);
            let switch_lock = Arc::clone(&switch_lock);
            let stop_signal = Arc::clone(&stop_signal);
            let shared = Arc::clone(&shared);
            move || {
                run_playback_watchdog(
                    playback,
                    rt_slot,
                    switch_lock,
                    stop_signal,
                    shared,
                    Duration::from_millis(10),
                    FAST_BACKOFF,
                    |_dev, rt, park| {
                        let (h, _) = FakeHandle::new(rt, park);
                        Ok(h)
                    },
                );
            }
        });

        // Wait until watchdog reports waiting for mixer handle.
        let deadline = Instant::now() + Duration::from_secs(2);
        while !shared.playback_rebuilding.load(Ordering::Relaxed) {
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(5));
        }

        // Now the old worker finally returns FakeRt to the parking slot.
        *rt_slot.lock().unwrap() = Some(FakeRt {
            session_tag: 0xCAFE,
            mix_calls: 7,
        });

        let deadline = Instant::now() + Duration::from_secs(2);
        while shared.playback_restarts.load(Ordering::Relaxed) < 1 {
            assert!(
                Instant::now() < deadline,
                "watchdog should rebuild once rt returns"
            );
            std::thread::sleep(Duration::from_millis(10));
        }

        stop_signal.notify();
        thread.join().unwrap();
        drop(playback.lock().unwrap().handle.take());
        let rt = rt_slot.lock().unwrap().take().unwrap();
        assert_eq!(rt.session_tag, 0xCAFE);
        assert_eq!(rt.mix_calls, 7);
    }
}
