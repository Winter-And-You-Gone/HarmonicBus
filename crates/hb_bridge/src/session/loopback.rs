//! End-to-end loopback test: one process, one [`ReceiverCore`] (synthetic
//! playback pull, no device) and one [`SenderCore`] in no-capture mode,
//! over real 127.0.0.1 TCP + UDP with ephemeral ports. A feeder thread
//! injects a real-time-paced sine via `feed_pcm` (the production capture
//! cadence) and the test asserts, against the published snapshot state (what
//! the FRB stream pushers would deliver to Dart): the receiver sees the peer
//! source (name + buffered audio) with RTT > 0, and the sender sees a
//! connected session with RTT > 0.
//!
//! Determinism note: real-time UDP loopback is the established pattern here
//! (hb_host selftest gate); assertions are deadline-based with early success
//! exit, never fixed sleeps.

use std::net::{Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use super::pcm_ring::PcmRingTx;
use super::receiver::PlaybackMode;
use super::sender::CaptureMode;
use super::snapshot::{RxShared, TxShared};
use super::{ReceiverCore, ReceiverOptions, SenderCore, SenderOptions};

const RX_NAME: &str = "bridge-rx";
const TX_NAME: &str = "bridge-tx-a";
/// Jitter target: wired tier (docs/latency-budget.md).
const JITTER_MS: f32 = 15.0;
/// Sine amplitude (well below clipping).
const AMP: f32 = 0.25;
const SINE_HZ: f64 = 440.0;
/// Deadline for the sessions to reach the asserted steady state. The ping
/// period is 1 s and stats flow at 1 Hz each way, so a few seconds is
/// typical; the bound leaves room for slow machines.
const STEADY_DEADLINE: Duration = Duration::from_secs(12);
/// Extra streaming time after steady state (gain command needs one more
/// 1 Hz stats publish to become visible).
const SOAK: Duration = Duration::from_millis(500);

fn loopback(port: u16) -> SocketAddr {
    SocketAddr::from((Ipv4Addr::LOCALHOST, port))
}

/// Poll `probe` every 50 ms until it returns `Some(value)` or the deadline
/// passes (then `None`).
fn wait_until<T>(deadline: Instant, mut probe: impl FnMut() -> Option<T>) -> Option<T> {
    loop {
        if let Some(v) = probe() {
            return Some(v);
        }
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// Spawn the PCM feeder: one 480-frame sine chunk every 10 ms (production
/// capture cadence) with a monotonic fake capture clock. Stops when `stop`
/// is set; the 1 s ring absorbs pacing jitter like the capture path would.
fn spawn_feeder(
    feed: Arc<Mutex<Option<PcmRingTx>>>,
    stop: Arc<AtomicBool>,
) -> std::thread::JoinHandle<()> {
    std::thread::Builder::new()
        .name("hb-bridge-test-feed".into())
        .spawn(move || {
            let mut frame: u64 = 0;
            let mut phase: f64 = 0.0;
            loop {
                if stop.load(Ordering::SeqCst) {
                    break;
                }
                let mut chunk = vec![0.0f32; 480 * 2];
                for s in chunk.as_chunks_mut::<2>().0 {
                    let v = (2.0 * std::f64::consts::PI * phase).sin() as f32 * AMP;
                    s[0] = v;
                    s[1] = v;
                    phase += SINE_HZ / 48_000.0;
                }
                let ts_ns = frame * 1_000_000_000 / 48_000;
                if let Some(tx) = feed.lock().unwrap().as_mut() {
                    tx.push(&chunk, ts_ns);
                }
                frame += 480;
                std::thread::sleep(Duration::from_millis(10));
            }
        })
        .expect("spawn feeder thread")
}

#[test]
fn receiver_and_sender_sessions_interoperate_over_udp_loopback() {
    let rx = ReceiverCore::start(ReceiverOptions {
        name: RX_NAME.into(),
        jitter_target_ms: JITTER_MS,
        auto_target: false,
        group: String::new(),
        password: String::new(),
        ctrl_bind: loopback(0), // ephemeral: never collides with a running host
        audio_bind: loopback(0),
        advertise: false,
        output_device: None,
        playback: PlaybackMode::Synthetic {
            period: Duration::from_millis(10),
            frames: 480,
        },
    })
    .expect("receiver session starts");

    let tx = SenderCore::start(SenderOptions {
        peer_ctrl: rx.ctrl_addr(),
        name: TX_NAME.into(),
        group: String::new(),
        password: String::new(),
        capture: CaptureMode::None,
    })
    .expect("sender session starts (no capture)");

    let deadline = Instant::now() + STEADY_DEADLINE;
    let tx_shared = tx.shared();
    let rx_shared = rx.shared();
    let feeder_stop = Arc::new(AtomicBool::new(false));
    let feeder = spawn_feeder(tx.feed_handle(), Arc::clone(&feeder_stop));

    // (1) TCP session established (production wiring also streams no PCM
    // before `Connected`).
    let session_id = wait_until(deadline, || {
        (tx_shared.session_id.load(Ordering::SeqCst) > 0
            && tx_shared.connected.load(Ordering::SeqCst))
        .then(|| tx_shared.session_id.load(Ordering::SeqCst))
    })
    .unwrap_or_else(|| panic!("sender never connected: {}", tx_shared_dbg(&tx_shared)));

    // (2) Sender snapshot steady state: packets flying, pong RTT > 0.
    let tx_steady = wait_until(deadline, || {
        let sent = tx_shared.sent_packets.load(Ordering::Relaxed);
        let rtt = f32::from_bits(tx_shared.rtt_bits.load(Ordering::Relaxed));
        (sent > 0 && rtt > 0.0).then_some((sent, rtt))
    })
    .unwrap_or_else(|| {
        panic!(
            "sender never reached steady state: {}",
            tx_shared_dbg(&tx_shared)
        )
    });

    // (3) Receiver snapshot: the peer source is present (hello name),
    // buffered audio flowing, and the peer-reported RTT landed (> 0).
    let rx_steady = wait_until(deadline, || {
        let sources = rx_shared.sources.lock().unwrap().clone();
        let st = sources.iter().find(|s| s.name == TX_NAME)?;
        (st.buffered_ms > 0.0 && st.rtt_ms > 0.0).then_some((
            st.stream_id,
            st.rtt_ms,
            st.buffered_ms,
        ))
    })
    .unwrap_or_else(|| {
        panic!(
            "receiver never saw the peer source: {}",
            rx_shared_dbg(&rx_shared)
        )
    });

    let (stream_id, rtt_ms, buffered_ms) = rx_steady;
    assert!(
        rtt_ms > 0.0,
        "receiver snapshot RTT must exceed 0 (peer stats path), got {rtt_ms}"
    );
    assert!(
        buffered_ms > 0.0,
        "receiver snapshot must show buffered audio, got {buffered_ms} ms"
    );
    assert_eq!(stream_id, session_id, "session id must match on both sides");
    assert!(tx_steady.1 > 0.0, "sender pong RTT must exceed 0");

    // (4) Control path: gain commands reach the engine stats view while
    // streaming (unknown ids are ignored, matching the engine contract).
    rx.set_source_gain(stream_id, -6.0);
    rx.set_source_mute(stream_id, false);
    let applied = wait_until(deadline, || {
        let sources = rx_shared.sources.lock().unwrap().clone();
        sources
            .iter()
            .find(|s| s.stream_id == stream_id)
            .map(|s| s.gain_db)
            .filter(|g| (*g + 6.0).abs() < 1e-4)
    });
    assert!(
        applied.is_some(),
        "set_source_gain must reach the engine stats view"
    );

    // (5) Keep streaming briefly, then stop the feeder and check the
    // capture→sender ring never dropped under real-time pacing. Also assert
    // the per-packet arrival-gap stats were collected (AudioRelay-style
    // latency metric): packet interval ≈ 2.5–10 ms on loopback.
    std::thread::sleep(SOAK);
    feeder_stop.store(true, Ordering::SeqCst);
    feeder.join().expect("feeder thread joins");
    assert_eq!(
        tx_shared.pcm_drops.load(Ordering::Relaxed),
        0,
        "capture→sender ring must not drop under real-time test pacing"
    );
    let max_gap_ms = rx_shared.max_arrival_gap_us.load(Ordering::Relaxed) as f32 / 1000.0;
    let avg_gap_ms = rx_shared.avg_arrival_gap_us.load(Ordering::Relaxed) as f32 / 1000.0;
    assert!(
        max_gap_ms > 0.0 && max_gap_ms < 200.0,
        "arrival-gap stats must be collected with a sane max, got max {max_gap_ms} ms"
    );
    assert!(
        avg_gap_ms > 0.0 && avg_gap_ms < 50.0,
        "arrival-gap average must be sane on loopback, got {avg_gap_ms} ms"
    );

    // (6) Stop is idempotent on both sessions and flips `running` off.
    tx.stop();
    tx.stop();
    rx.stop();
    rx.stop();
    assert!(!tx_shared.running.load(Ordering::SeqCst));
    assert!(!rx_shared.running.load(Ordering::SeqCst));
}

fn tx_shared_dbg(shared: &TxShared) -> String {
    format!(
        "running {} connected {} session {} sent {} rtt {:.3}",
        shared.running.load(Ordering::SeqCst),
        shared.connected.load(Ordering::SeqCst),
        shared.session_id.load(Ordering::SeqCst),
        shared.sent_packets.load(Ordering::Relaxed),
        f32::from_bits(shared.rtt_bits.load(Ordering::Relaxed)),
    )
}

fn rx_shared_dbg(shared: &RxShared) -> String {
    format!(
        "running {} sources {:?}",
        shared.running.load(Ordering::SeqCst),
        *shared.sources.lock().unwrap()
    )
}

/// 运行中切换设备（2026-10-29）：无设备会话（`CaptureMode::None`，安卓 JNI
/// 供源与测试用的路径）必须明确报错而不是静默忽略；这是"能不能切"的契约
/// 边界，UI 依赖这个错误来决定是否提示用户。
#[test]
fn capture_device_switch_is_rejected_without_device_capture() {
    let rx = ReceiverCore::start(ReceiverOptions {
        name: "rx-switch".into(),
        jitter_target_ms: JITTER_MS,
        auto_target: false,
        group: String::new(),
        password: String::new(),
        ctrl_bind: loopback(0),
        audio_bind: loopback(0),
        advertise: false,
        output_device: None,
        playback: PlaybackMode::Synthetic {
            period: Duration::from_millis(10),
            frames: 480,
        },
    })
    .expect("receiver session starts");
    let tx = SenderCore::start(SenderOptions {
        peer_ctrl: rx.ctrl_addr(),
        name: "tx-switch".into(),
        group: String::new(),
        password: String::new(),
        capture: CaptureMode::None,
    })
    .expect("sender session starts");

    // 无设备采集：切采集设备必须报错（平台供源，改不了）。
    assert!(
        tx.switch_capture_device(Some("Speakers".into())).is_err(),
        "device-less sender must reject capture-device switches"
    );
    // Synthetic 播放：同样没有可切换的设备。
    assert!(
        rx.switch_output_device(Some("Speakers".into())).is_err(),
        "synthetic playback must reject output-device switches"
    );

    tx.stop();
    rx.stop();
}
