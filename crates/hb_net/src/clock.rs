//! Injectable monotonic clock. Real impl for runtime, fake impl for
//! deterministic tests (keepalive / backoff / grace timing is driven by
//! whatever `Clock` the host or test injects into the configs).

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Instant;

/// Monotonic nanosecond clock. Values are only comparable within one process
/// and one clock instance (never across machines).
pub trait Clock: Send + Sync {
    /// Current time in nanoseconds on this clock's monotonic axis.
    fn now_ns(&self) -> u64;
}

/// Real clock: monotonic, zero point is the first call in the process.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemClock;

static PROCESS_START: OnceLock<Instant> = OnceLock::new();

impl Clock for SystemClock {
    fn now_ns(&self) -> u64 {
        let start = PROCESS_START.get_or_init(Instant::now);
        start.elapsed().as_nanos() as u64
    }
}

/// Fake clock for tests: time only moves when the test advances it, so
/// keepalive/timeout/grace semantics are fully deterministic. Clones share
/// the same time axis (wrap in `Arc` only when a `Clock` trait object is
/// needed).
#[derive(Debug, Default)]
pub struct FakeClock {
    now_ns: Arc<AtomicU64>,
}

impl FakeClock {
    /// Start at t=0.
    pub fn new() -> Self {
        Self::default()
    }

    /// Start at an explicit point.
    pub fn new_at(ns: u64) -> Self {
        Self {
            now_ns: Arc::new(AtomicU64::new(ns)),
        }
    }

    /// Jump the clock forward (does not wake any thread; polled threads pick
    /// up the new time on their next tick).
    pub fn advance_ns(&self, delta: u64) {
        self.now_ns.fetch_add(delta, Ordering::SeqCst);
    }

    /// Set an absolute time.
    pub fn set_ns(&self, ns: u64) {
        self.now_ns.store(ns, Ordering::SeqCst);
    }

    /// Read the current fake time.
    pub fn get_ns(&self) -> u64 {
        self.now_ns.load(Ordering::SeqCst)
    }
}

impl Clone for FakeClock {
    fn clone(&self) -> Self {
        Self {
            now_ns: Arc::clone(&self.now_ns),
        }
    }
}

impl Clock for FakeClock {
    fn now_ns(&self) -> u64 {
        self.get_ns()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn system_clock_moves_forward() {
        let a = SystemClock.now_ns();
        std::thread::sleep(std::time::Duration::from_millis(2));
        let b = SystemClock.now_ns();
        assert!(b > a);
    }

    #[test]
    fn fake_clock_only_moves_when_advanced() {
        let c = FakeClock::new_at(1000);
        assert_eq!(c.now_ns(), 1000);
        assert_eq!(c.now_ns(), 1000);
        c.advance_ns(500);
        assert_eq!(c.now_ns(), 1500);
        c.set_ns(7);
        assert_eq!(c.now_ns(), 7);
        let cloned = c.clone();
        cloned.advance_ns(3);
        assert_eq!(c.now_ns(), 10);
    }
}
