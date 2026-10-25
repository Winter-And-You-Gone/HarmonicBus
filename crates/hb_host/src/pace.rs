//! High-resolution pacing for the selftest's fake-clock threads.
//!
//! `std::thread::sleep` is subject to the Windows timer resolution (up to
//! 15.6 ms when no process raised it), which would break the 10 ms
//! production-rate emulation of the gate. Calibration detects a coarse
//! timer and falls back to spin-waiting; the selftest only runs a few
//! seconds, so burning one core per paced thread is acceptable there.
//!
//! Deadlines are absolute per-iteration (`start + k × period`), so an
//! occasional late wakeup shifts one iteration instead of accumulating
//! drift against the 48 kHz consumption rate.

use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mode {
    /// Sleeps are granular enough (≤2 ms for a 1 ms request).
    SleepFine,
    /// Timer resolution too coarse: spin for exactness.
    Spin,
}

/// Pacer with one-shot calibration; cheap to copy into each paced thread.
#[derive(Debug, Clone, Copy)]
pub struct Pacer {
    mode: Mode,
}

impl Pacer {
    /// Probe the platform timer twice (a cold thread's first sleep is often
    /// the coarse one) and pick the mode.
    pub fn calibrated() -> Self {
        for _ in 0..2 {
            let t = Instant::now();
            std::thread::sleep(Duration::from_millis(1));
            if t.elapsed() > Duration::from_millis(2) {
                return Self { mode: Mode::Spin };
            }
        }
        Self {
            mode: Mode::SleepFine,
        }
    }

    /// Whether calibration fell back to spin-waiting (printed for context).
    pub fn spins(&self) -> bool {
        self.mode == Mode::Spin
    }

    /// Block until `deadline`; never early, ~1 ms bounded overshoot on a
    /// fine timer, exact-but-busy on a coarse one.
    pub fn sleep_until(&self, deadline: Instant) {
        loop {
            let now = Instant::now();
            if now >= deadline {
                return;
            }
            match self.mode {
                Mode::Spin => std::hint::spin_loop(),
                Mode::SleepFine => {
                    let rem = deadline - now;
                    if rem > Duration::from_millis(2) {
                        std::thread::sleep(rem - Duration::from_millis(1));
                    } else {
                        std::hint::spin_loop();
                    }
                }
            }
        }
    }
}
