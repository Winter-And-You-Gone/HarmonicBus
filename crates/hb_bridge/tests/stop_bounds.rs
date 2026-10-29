//! Stop-path bounds and the capture-device switch contract.
//!
//! Regression cover for the "停止发送 keeps spinning" field report:
//!
//! * `switch_capture_device` used to take the ring producer out of the
//!   parking slot and then call `open_capture`, which takes it again **while
//!   the caller still held that mutex** — a self-deadlock (std mutexes are not
//!   reentrant). The switch held the session lock, so the following `stop()`
//!   blocked on it forever and the UI spun.
//! * Capture setup waits had no timeout, so a wedged endpoint froze whoever
//!   opened it (start or switch).
//!
//! Both cases are turned into a failure here instead of a hang: every call
//! runs on a helper thread and the test waits with a bounded timeout.

use std::sync::mpsc;
use std::time::{Duration, Instant};

use hb_bridge::api::sender::SenderSession;

/// Runs `f` on a helper thread and gives up after `secs`. A deadlock surfaces
/// as `None` (test failure) instead of blocking the harness forever.
fn with_timeout<T: Send + 'static>(secs: u64, f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(f());
    });
    rx.recv_timeout(Duration::from_secs(secs)).ok()
}

/// A device name that cannot exist: WASAPI enumeration finds nothing, so the
/// worker reports the failure immediately. The point of the test is the upper
/// bound, not the specific error text.
#[test]
fn unopenable_capture_device_fails_fast() {
    let started = Instant::now();
    let result = SenderSession::start(
        "127.0.0.1:46000".into(),
        "probe-tx".into(),
        Some("HarmonicBus No Such Endpoint".into()),
        String::new(),
        String::new(),
    );
    let elapsed = started.elapsed();

    assert!(
        result.is_err(),
        "opening a non-existent capture endpoint must fail"
    );
    // The bounded ready wait is 5 s; anything close to that means the wait
    // did not time out but hung.
    assert!(
        elapsed < Duration::from_secs(8),
        "sender start blocked for {elapsed:?}"
    );
}

/// Switching the capture endpoint while running must return, and a `stop()`
/// right after it must stay bounded. Skips silently when the machine has no
/// loopback-capable endpoint (headless CI): there is nothing to switch.
#[test]
fn switch_then_stop_is_bounded() {
    let Ok(session) = SenderSession::start(
        "127.0.0.1:46000".into(),
        "probe-tx".into(),
        None,
        String::new(),
        String::new(),
    ) else {
        eprintln!("no default capture endpoint on this machine; skipping");
        return;
    };

    let switched = {
        let s = session.clone();
        with_timeout(5, move || s.switch_capture_device(None))
    };
    assert!(switched.is_some(), "switch_capture_device deadlocked");
    assert!(
        switched.unwrap().is_ok(),
        "switching to the default endpoint must succeed while running"
    );

    let stopped = with_timeout(5, move || session.stop());
    assert!(stopped.is_some(), "stop() deadlocked after a switch");
    assert!(stopped.unwrap().is_ok(), "stop() failed after a switch");
}
