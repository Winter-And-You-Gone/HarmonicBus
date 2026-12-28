//! Sender-side session for the Flutter app: `ControlClient` handshake /
//! keepalive / reconnect + `SenderEngine` + UDP audio, wired like
//! `crates/hb_host/src/sender.rs` (docs/ffi.md RT discipline): the capture
//! callback only pushes into a preallocated SPSC ring; the sender thread pops
//! chunks, packs via `push_pcm` and sends; a monitor thread drains control
//! events and publishes the connection view at 10 Hz.
//!
//! Audio never crosses the FFI. Capture runs inside this crate
//! ([`CaptureMode::Device`], WASAPI loopback) or not at all
//! ([`CaptureMode::None`]: PCM injected via the feed ring — tests on every
//! platform; in production the Android Kotlin capture host through the JNI
//! seam, `super::android_feed`).

use std::net::{IpAddr, SocketAddr};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU32, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use anyhow::Context;

use hb_audio_win::CaptureHandle;
use hb_core::engine::SenderEngine;
use hb_core::types::{EngineConfig, WIFI_TARGET_MS};
use hb_net::{AudioSocket, ClientConfig, ClientEvent, ConnectFailReason, ControlClient};

use super::pcm_ring::{PcmRingTx, pcm_ring};
use super::snapshot::{SILENCE_DBFS, TxShared};

/// 音频管线停顿判定阈值：运行中超过这个时长没有 PCM 就报警。
///
/// 采集层在设备静音时会合成静音块，所以"这段时间没有任何 PCM"等价于
/// **管线断了**，不是"系统没在放歌"。
const STALL_SECS: u64 = 3;

/// 1 s of frames in the capture→sender ring (worst-case absorption while the
/// sender thread stalls; same sizing as the host wiring).
const RING_FRAMES: usize = 48_000;
/// Scratch capacity for one popped chunk.
const SCRATCH_SAMPLES: usize = 16_384;
/// Monitor poll tick (control events → connection view).
const MONITOR_TICK: Duration = Duration::from_millis(100);
/// After disconnect, keep streaming into the grace window so brief network
/// blips resume with uninterrupted sequence space. Beyond this duration, pause
/// UDP sends until the control link reconnects instead of blasting a dead IP.
const DISCONNECT_SEND_GRACE: Duration = Duration::from_secs(hb_net::TIMEOUT_SECS);
/// Maximum packets emitted from one `push_pcm` call without inter-batch pacing
/// (4 × 2.5 ms = 10 ms, matching Windows WASAPI cadence — zero change on Windows).
const PACING_BURST_THRESHOLD: usize = 4;
/// Delay between the two halves of an oversized capture chunk (e.g. OHOS
/// `OH_AVScreenCapture` 20 ms = 8 packets → 4 + 4 spaced by 10 ms).
const PACING_DELAY: Duration = Duration::from_millis(10);
/// Wake-up slice during the pacing wait so stop or newly arrived chunks flush
/// immediately instead of adding extra latency.
const PACING_SLICE: Duration = Duration::from_millis(2);

/// Where the PCM fed to `SenderEngine::push_pcm` comes from.
#[derive(Debug, Clone)]
pub(crate) enum CaptureMode {
    /// WASAPI loopback capture of a render device (production Windows path).
    /// `None` inside means the default render device; `Some(name)` matches a
    /// friendly name from `hb_audio_win::list_capture_devices`.
    #[cfg(not(any(target_os = "android", target_env = "ohos")))]
    Device { device: Option<String> },
    /// No capture inside this crate: PCM arrives via the feed ring — tests
    /// (any platform) and the mobile production paths, where the platform
    /// capture host feeds PCM through a native seam
    /// (`session::android_feed` for Android's JNI host, docs/ffi.md
    /// 「Android JNI」; `session::ohos_feed` for HarmonyOS' NAPI host).
    #[cfg_attr(not(any(target_os = "android", target_env = "ohos")), allow(dead_code))]
    None,
}

/// Everything `SenderCore::start` needs.
pub(crate) struct SenderOptions {
    /// Receiver TCP control address (hello/welcome; audio UDP port comes
    /// back in the welcome).
    pub peer_ctrl: SocketAddr,
    pub name: String,
    /// Group to join ("" = 默认群组); the receiver refuses any other group.
    pub group: String,
    /// Group password ("" = none). Only used to answer a server challenge.
    pub password: String,
    pub capture: CaptureMode,
}

/// Worker resources, taken out of [`SenderCore::inner`] by `stop`.
struct TxRunning {
    capture: Option<CaptureHandle>,
    monitor_thread: JoinHandle<()>,
    sender_thread: JoinHandle<()>,
    /// Producer parking slot; `None` for device-less sessions.
    capture_park: Option<CapturePark>,
}

/// Sender session. All methods are `&self` and thread-safe; `Drop` runs the
/// full stop path.
/// Owns the capture-side ring producer inside the capture callback and hands
/// it back to the parking slot when the callback is dropped (i.e. when the
/// capture worker stops). Parallel to the receiver's `ParkedRt`: a live
/// capture-device switch drops the old worker, gets the producer back, and
/// feeds the new worker with it — the sender thread, its SPSC consumer, the
/// engine and the UDP session are never rebuilt.
///
/// The RT path only does an `Option::as_mut`, so no lock is added to the
/// audio callback (docs/ffi.md RT rules).
#[cfg_attr(any(target_os = "android", target_env = "ohos"), allow(dead_code))]
struct ParkedCaptureTx {
    tx: Option<PcmRingTx>,
    park: Option<Arc<Mutex<Option<PcmRingTx>>>>,
}

#[cfg_attr(any(target_os = "android", target_env = "ohos"), allow(dead_code))]
impl ParkedCaptureTx {
    fn push(&mut self, pcm: &[f32], ts_ns: u64) {
        if let Some(tx) = self.tx.as_mut() {
            let _ = tx.push(pcm, ts_ns);
        }
    }
}

#[cfg_attr(any(target_os = "android", target_env = "ohos"), allow(dead_code))]
impl Drop for ParkedCaptureTx {
    fn drop(&mut self) {
        if let (Some(tx), Some(park)) = (self.tx.take(), self.park.take())
            && let Ok(mut slot) = park.lock()
        {
            *slot = Some(tx);
        }
    }
}

/// Parked capture-side ring producer between capture workers (see
/// [`ParkedCaptureTx`]). `None` in [`CaptureMode::None`] (tests / JNI feed).
type CapturePark = Arc<Mutex<Option<PcmRingTx>>>;

/// Session-scoped Wi-Fi bgscan suppression (best-effort). Non-`Engaged`
/// outcomes stay silent by contract: NoWifi = wired machine, Failed =
/// policy-controlled radio; the mitigation is an optimization, never a
/// session-setup gate.
fn engage_wifi_guard() -> Option<hb_audio_win::wifi_tuning::WifiScanGuard> {
    match hb_audio_win::wifi_tuning::engage_wifi_scan_guard() {
        hb_audio_win::wifi_tuning::WifiScanGuardOutcome::Engaged(g) => Some(g),
        _ => None,
    }
}

pub(crate) struct SenderCore {
    stop: Arc<AtomicBool>,
    shared: Arc<TxShared>,
    client: Arc<ControlClient>,
    /// Receiver control endpoint; surfaced by the diagnostics panel.
    peer: Mutex<SocketAddr>,
    /// Receiver IP read by the sender thread for UDP audio packets; updated
    /// atomically alongside `peer` / `client.update_peer`.
    peer_ip: Arc<Mutex<IpAddr>>,
    /// `Some` only in [`CaptureMode::None`]: the feed-side ring producer.
    /// Arc-shared so non-RT injectors (tests / future JNI host) can hold a
    /// handle of their own.
    feed: Arc<Mutex<Option<PcmRingTx>>>,
    inner: Mutex<Option<TxRunning>>,
    /// Serializes device switches against `stop`: a switch installs a new
    /// capture worker, so teardown must not interleave with one. Never taken
    /// while holding `inner` (same order everywhere: switch → inner).
    #[cfg_attr(any(target_os = "android", target_env = "ohos"), allow(dead_code))]
    switch_lock: Mutex<()>,
    /// Capture endpoint currently in use (`None` = default device), kept for
    /// rollback when a switch fails. The producer parking slot lives in
    /// [`TxRunning`] (`None` there = device-less session, not switchable).
    /// Unread on platforms whose capture is supplied by the platform host.
    #[cfg_attr(any(target_os = "android", target_env = "ohos"), allow(dead_code))]
    capture_device: Mutex<Option<String>>,
    /// Wi-Fi bgscan 抑制（会话期缓解链路停顿，见 docs/latency-budget.md）：
    /// 有 WLAN 时会话期关后台扫描，stop/drop 恢复原值；非 Windows 或无线网卡
    /// 机器 engage 返回 NoWifi，此字段保持 None。
    wifi_guard: Mutex<Option<hb_audio_win::wifi_tuning::WifiScanGuard>>,
}

impl SenderCore {
    pub(crate) fn start(opts: SenderOptions) -> anyhow::Result<Self> {
        let client = Arc::new(ControlClient::start(
            opts.peer_ctrl,
            ClientConfig {
                name: opts.name.clone(),
                group: (!opts.group.is_empty()).then(|| opts.group.clone()),
                password: (!opts.password.is_empty()).then(|| opts.password.clone()),
                ..ClientConfig::default()
            },
        ));
        let stop = Arc::new(AtomicBool::new(false));
        let shared = Arc::new(TxShared::default());
        let session_cur = Arc::new(AtomicU32::new(0));
        let port_cur = Arc::new(AtomicU16::new(0));
        let peer_ip = Arc::new(Mutex::new(opts.peer_ctrl.ip()));
        let send_paused = Arc::new(AtomicBool::new(false));

        // Binds and spawns in dependency order; every fallible step here has
        // only the already-spawned client to clean up on failure.
        let built = Self::spawn_workers(
            &opts,
            &stop,
            &shared,
            &client,
            &session_cur,
            &port_cur,
            &peer_ip,
            &send_paused,
        );
        let (feed, running) = match built {
            Ok(v) => v,
            Err(e) => {
                stop.store(true, Ordering::SeqCst);
                client.disconnect("startup failed");
                return Err(e);
            }
        };

        shared.running.store(true, Ordering::SeqCst);
        Ok(Self {
            stop,
            shared,
            client,
            peer: Mutex::new(opts.peer_ctrl),
            peer_ip,
            feed: Arc::new(Mutex::new(feed)),
            inner: Mutex::new(Some(running)),
            switch_lock: Mutex::new(()),
            capture_device: Mutex::new(match &opts.capture {
                #[cfg(not(any(target_os = "android", target_env = "ohos")))]
                CaptureMode::Device { device } => device.clone(),
                _ => None,
            }),
            wifi_guard: Mutex::new(engage_wifi_guard()),
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn spawn_workers(
        opts: &SenderOptions,
        stop: &Arc<AtomicBool>,
        shared: &Arc<TxShared>,
        client: &Arc<ControlClient>,
        session_cur: &Arc<AtomicU32>,
        port_cur: &Arc<AtomicU16>,
        peer_ip: &Arc<Mutex<IpAddr>>,
        send_paused: &Arc<AtomicBool>,
    ) -> anyhow::Result<(Option<PcmRingTx>, TxRunning)> {
        let audio =
            Arc::new(AudioSocket::bind_addr("0.0.0.0:0").context("bind sender audio socket")?);
        let (ring_tx, mut ring_rx) = pcm_ring(RING_FRAMES);
        // One match consumes the ring producer exactly once: Device mode
        // hands it to the capture callback (RT-safe path, no locks), None
        // mode parks it behind the feed mutex for non-RT injection.
        let (feed, capture, capture_park) = match &opts.capture {
            CaptureMode::None => (Some(ring_tx), None, None),
            #[cfg(not(any(target_os = "android", target_env = "ohos")))]
            CaptureMode::Device { device } => {
                let park: CapturePark = Arc::new(Mutex::new(Some(ring_tx)));
                let capture = open_capture(device, Some(Arc::clone(&park)))
                    .map_err(anyhow::Error::from)
                    .context("start loopback capture")?;
                (None, Some(capture), Some(park))
            }
        };

        // Sender thread: ring → push_pcm → UDP (host wiring; session/port
        // only change on `Connected`, so the engine and its seq space
        // survive a grace-window resume).
        // 停顿看门狗只在 Windows loopback 采集（CaptureMode::Device）下启用：
        // 那条路径的采集层保证静音期也合成 PCM（hb_audio_win emit_silence），
        // "没有 PCM"才等价于管线断裂。移动端平台采集在系统静音期合法地不产帧
        // （Kotlin 侧自认 "silence is a legal state"），误报交给各平台自己的
        // 提示，Rust 侧不判 stalled。
        #[cfg(not(any(target_os = "android", target_env = "ohos")))]
        let stall_watchdog = matches!(opts.capture, CaptureMode::Device { .. });
        #[cfg(any(target_os = "android", target_env = "ohos"))]
        let stall_watchdog = false;
        let sender_thread = {
            let stop = Arc::clone(stop);
            let shared = Arc::clone(shared);
            let session_cur = Arc::clone(session_cur);
            let port_cur = Arc::clone(port_cur);
            let audio = Arc::clone(&audio);
            let client = Arc::clone(client);
            let name = opts.name.clone();
            let peer_ip = Arc::clone(peer_ip);
            let send_paused = Arc::clone(send_paused);
            std::thread::Builder::new()
                .name("hb-bridge-tx-send".into())
                .spawn(move || {
                    // Video decoding (Douyin etc.) can starve a normal-priority
                    // thread for seconds; audio packetization must not be the
                    // one that yields. Same priority Android's audio threads use.
                    #[cfg(any(target_os = "android", target_env = "ohos"))]
                    raise_sender_thread_priority();
                    let cfg = EngineConfig {
                        device_name: name,
                        jitter_target_ms: WIFI_TARGET_MS,
                        auto_target: false,
                        max_sources: 1,
                    };
                    let mut engine: Option<SenderEngine> = None;
                    let mut cur_session = 0u32;
                    let mut scratch: Vec<f32> = Vec::with_capacity(SCRATCH_SAMPLES);
                    let mut last_stats = Instant::now();
                    // 上一块 PCM 的时刻：停顿判定用（见 STALL_SECS）。
                    let mut last_pcm = Instant::now();
                    loop {
                        if stop.load(Ordering::SeqCst) {
                            break;
                        }
                        let s = session_cur.load(Ordering::SeqCst);
                        if s != cur_session {
                            cur_session = s;
                            engine = if s == 0 {
                                shared
                                    .level_dbfs_bits
                                    .store(SILENCE_DBFS.to_bits(), Ordering::Relaxed);
                                None
                            } else {
                                Some(SenderEngine::new(cfg.clone(), s))
                            };
                        }
                        // Live audio: after a scheduling stall (video decode
                        // can starve this thread for seconds), discard the
                        // stale backlog instead of dumping it at the receiver
                        // in one burst — the FIFO would overflow (field:
                        // 272k overruns / ~2s of audio dropped) and latency
                        // would spike. Keep at most ~60ms queued.
                        const MAX_BACKLOG_FRAMES: usize = 2_880;
                        if ring_rx.pending_frames() > MAX_BACKLOG_FRAMES {
                            let mut stale = 0u64;
                            while ring_rx.pending_frames() > MAX_BACKLOG_FRAMES {
                                match ring_rx.pop(&mut scratch) {
                                    Some((_, frames)) => stale += frames as u64,
                                    None => break,
                                }
                            }
                            shared.stale_drops.fetch_add(stale, Ordering::Relaxed);
                        }
                        if let Some((ts, _frames)) = ring_rx.pop(&mut scratch) {
                            last_pcm = Instant::now();
                            if !send_paused.load(Ordering::Relaxed)
                                && let Some(e) = &mut engine
                            {
                                let cur_ip = *peer_ip.lock().unwrap();
                                let target =
                                    SocketAddr::new(cur_ip, port_cur.load(Ordering::SeqCst));
                                let pkts = e.push_pcm(&scratch, ts);
                                send_packets_paced(
                                    &pkts,
                                    |pkt| {
                                        let _ = audio.send_to(target, pkt);
                                    },
                                    || stop.load(Ordering::SeqCst) || ring_rx.pending_frames() > 0,
                                    std::thread::sleep,
                                );
                            }
                        } else {
                            std::thread::sleep(Duration::from_millis(1));
                        }
                        if last_stats.elapsed() >= Duration::from_secs(1) {
                            last_stats += Duration::from_secs(1);
                            shared.pcm_drops.store(ring_rx.dropped(), Ordering::Relaxed);
                            // 停顿看门狗：把"静默死亡"变成可见的错误。
                            let idle = last_pcm.elapsed();
                            shared.pcm_idle_ms.store(
                                u32::try_from(idle.as_millis()).unwrap_or(u32::MAX),
                                Ordering::Relaxed,
                            );
                            shared.capture_stalled.store(
                                stall_watchdog && idle >= Duration::from_secs(STALL_SECS),
                                Ordering::Relaxed,
                            );
                            if let Some(e) = &engine {
                                let st = e.stats();
                                shared
                                    .sent_packets
                                    .store(st.sent_packets, Ordering::Relaxed);
                                if send_paused.load(Ordering::Relaxed) {
                                    shared
                                        .level_dbfs_bits
                                        .store(SILENCE_DBFS.to_bits(), Ordering::Relaxed);
                                    shared.dtx_silent.store(false, Ordering::Relaxed);
                                } else {
                                    shared
                                        .level_dbfs_bits
                                        .store(st.level_dbfs.to_bits(), Ordering::Relaxed);
                                    shared
                                        .dtx_silent
                                        .store(e.is_dtx_silent(), Ordering::Relaxed);
                                    // 第 2 期裁定: sender-side jitter/loss/buffered
                                    // are unobservable without ACKs — reported as 0;
                                    // RTT is our own pong measurement.
                                    let rtt =
                                        f32::from_bits(shared.rtt_bits.load(Ordering::Relaxed));
                                    let _ = client.send_stats(rtt, 0.0, 0.0, 0.0);
                                }
                            }
                        }
                    }
                })
                .context("spawn sender thread")?
        };

        // Monitor thread: control events → connection view + sender-thread
        // session/port atoms.
        let monitor_thread = {
            let stop = Arc::clone(stop);
            let shared = Arc::clone(shared);
            let client = Arc::clone(client);
            let session_cur = Arc::clone(session_cur);
            let port_cur = Arc::clone(port_cur);
            let send_paused = Arc::clone(send_paused);
            std::thread::Builder::new()
                .name("hb-bridge-tx-monitor".into())
                .spawn(move || {
                    let mut disconnected_since: Option<Instant> = None;
                    loop {
                        if stop.load(Ordering::SeqCst) {
                            break;
                        }
                        for ev in client.poll_events() {
                            match ev {
                                ClientEvent::Connected {
                                    session_id,
                                    udp_port,
                                } => {
                                    disconnected_since = None;
                                    send_paused.store(false, Ordering::SeqCst);
                                    session_cur.store(session_id, Ordering::SeqCst);
                                    port_cur.store(udp_port, Ordering::SeqCst);
                                    shared.session_id.store(session_id, Ordering::SeqCst);
                                    shared.connected.store(true, Ordering::SeqCst);
                                    *shared.last_error.lock().unwrap() = None;
                                }
                                // Deliberately keep session_id/udp_port: the
                                // engine (and seq space) survive into the
                                // grace window (protocol §1).
                                ClientEvent::Disconnected { reason } => {
                                    if disconnected_since.is_none() {
                                        disconnected_since = Some(Instant::now());
                                    }
                                    shared.connected.store(false, Ordering::SeqCst);
                                    shared
                                        .rtt_bits
                                        .store(0.0f32.to_bits(), Ordering::Relaxed);
                                    shared
                                        .level_dbfs_bits
                                        .store(SILENCE_DBFS.to_bits(), Ordering::Relaxed);
                                    *shared.last_error.lock().unwrap() =
                                        Some(format!("连接断开：{reason:?}"));
                                }
                                ClientEvent::RttSample { rtt_ms } => {
                                    shared.rtt_bits.store(rtt_ms.to_bits(), Ordering::Relaxed);
                                }
                                ClientEvent::ConnectFailed {
                                    reason: ConnectFailReason::Refused,
                                } => {
                                    *shared.last_error.lock().unwrap() = Some(
                                        "连接被拒绝：目标设备在线，但接收端未启动或端口未监听"
                                            .to_owned(),
                                    );
                                }
                                ClientEvent::ConnectFailed {
                                    reason: ConnectFailReason::Unreachable,
                                } => {
                                    *shared.last_error.lock().unwrap() = Some(
                                        "连接失败：目标未响应或超时（检查 IP、防火墙、是否同一网段）"
                                            .to_owned(),
                                    );
                                }
                                ClientEvent::Rejected { reason } => {
                                    *shared.last_error.lock().unwrap() =
                                        Some(format!("接收端拒绝：{reason}"));
                                }
                                ClientEvent::MetaUpd { .. } | ClientEvent::Stats { .. } => {}
                            }
                        }
                        if should_pause_send(
                            disconnected_since,
                            Instant::now(),
                            DISCONNECT_SEND_GRACE,
                        ) && !send_paused.swap(true, Ordering::SeqCst)
                        {
                            shared
                                .level_dbfs_bits
                                .store(SILENCE_DBFS.to_bits(), Ordering::Relaxed);
                            shared.dtx_silent.store(false, Ordering::Relaxed);
                        }
                        std::thread::sleep(MONITOR_TICK);
                    }
                    shared.running.store(false, Ordering::SeqCst);
                })
                .context("spawn sender monitor thread")?
        };

        Ok((
            feed,
            TxRunning {
                capture,
                monitor_thread,
                sender_thread,
                capture_park,
            },
        ))
    }

    /// Switch the loopback capture endpoint **while streaming continues**
    /// (2026-10-29). Only the platform capture worker is replaced: the sender
    /// thread, the SPSC ring consumer, the engine (sequence space),
    /// keepalive and reconnect keep running.
    ///
    /// `None`/blank selects the default render device. A device that cannot
    /// be opened returns an error **and restores the previous endpoint**, so a
    /// bad pick never leaves the session silent.
    ///
    /// Android/HarmonyOS and device-less sessions have no switchable capture
    /// device (the platform/JNI host supplies PCM) and return an error.
    pub(crate) fn switch_capture_device(&self, device: Option<String>) -> anyhow::Result<()> {
        let device = device.filter(|d| !d.trim().is_empty());
        // Serialized against `stop` (both install/dismantle the capture
        // worker). Held across the slow part on purpose: the teardown then
        // waits for a switch instead of racing it, and the switch itself is
        // bounded by the platform's setup timeout.
        let _switch = self.switch_lock.lock().unwrap();
        let mut running = {
            let mut guard = self.inner.lock().unwrap();
            match guard.take() {
                Some(r) => r,
                None => return Err(anyhow::anyhow!("sender is not running")),
            }
        };
        #[cfg(any(target_os = "android", target_env = "ohos"))]
        {
            let _ = (&device, &mut running);
            *self.inner.lock().unwrap() = Some(running);
            Err(anyhow::anyhow!(
                "capture device is supplied by the platform and cannot be switched"
            ))
        }
        #[cfg(not(any(target_os = "android", target_env = "ohos")))]
        {
            let Some(park) = running.capture_park.clone() else {
                *self.inner.lock().unwrap() = Some(running);
                return Err(anyhow::anyhow!(
                    "capture device is supplied by the platform and cannot be switched"
                ));
            };
            // Stop the old worker outside `inner`: its callback drop parks the
            // ring producer again, and the join is bounded but can still take
            // a few hundred ms.
            drop(running.capture.take());

            // `open_capture` takes the producer out of the parking slot itself
            // (and the new callback parks it back on drop). Never pre-take it
            // here: that both empties the slot and — because `open_capture`
            // locks the same mutex — used to self-deadlock while `inner` was
            // held, which made the UI's stop button spin forever.
            let opened = open_capture(&device, Some(Arc::clone(&park)));
            match opened {
                Ok(handle) => {
                    running.capture = Some(handle);
                    *self.capture_device.lock().unwrap() = device;
                    *self.inner.lock().unwrap() = Some(running);
                    Ok(())
                }
                Err(e) => {
                    let previous = self.capture_device.lock().unwrap().clone();
                    let restore = open_capture(&previous, Some(Arc::clone(&park))).ok();
                    let restore_failed = restore.is_none();
                    let context = anyhow::Error::from(e);
                    running.capture = restore;
                    *self.inner.lock().unwrap() = Some(running);
                    Err(if restore_failed {
                        context.context("switching capture device failed and restore also failed")
                    } else {
                        context.context("switching capture device failed; previous restored")
                    })
                }
            }
        }
    }
    /// Update the target receiver address for reconnects and subsequent UDP
    /// audio packets. Returns `true` if the target changed.
    #[allow(dead_code)]
    pub(crate) fn update_peer(&self, new_peer: SocketAddr) -> bool {
        let mut peer = self.peer.lock().unwrap();
        if *peer == new_peer {
            return false;
        }
        *peer = new_peer;
        drop(peer);
        *self.peer_ip.lock().unwrap() = new_peer.ip();
        self.client.update_peer(new_peer);
        true
    }

    /// Snapshot state handle for FRB stream pushers.
    pub(crate) fn shared(&self) -> Arc<TxShared> {
        Arc::clone(&self.shared)
    }

    /// Feed-side ring producer handle (test/JNI injectors). Non-RT callers
    /// only: pushing here never happens on an audio RT thread. Chunks are
    /// dropped (and counted) when the ring is full; no-op after stop.
    /// Production user is the Android JNI seam; dead on other non-test
    /// targets.
    #[cfg_attr(not(any(target_os = "android", target_env = "ohos")), allow(dead_code))]
    pub(crate) fn feed_handle(&self) -> Arc<Mutex<Option<PcmRingTx>>> {
        Arc::clone(&self.feed)
    }

    /// Idempotent teardown (host order): bye (flushed) if in a session, then
    /// stop the workers and join them.
    ///
    /// Waits for an in-flight `switch_capture_device` first: that call owns
    /// the capture worker while it swaps it, and letting teardown interleave
    /// would leave an orphan. The wait is bounded because device setup has
    /// its own timeout (see `hb_audio_win`), so the UI's stop button always
    /// settles.
    pub(crate) fn stop(&self) {
        // Android seam: drop the JNI registry entry if it points at this
        // core (no-op elsewhere; Drop implies stop, so both teardown paths
        // land here and the seam never outlives the session).
        #[cfg(target_os = "android")]
        super::android_feed::unregister_if(self);
        #[cfg(target_env = "ohos")]
        super::ohos_feed::unregister_if(self);
        let _switch = self.switch_lock.lock().unwrap();
        unregister_current_if(self);
        self.client.disconnect("user exit");
        self.stop.store(true, Ordering::SeqCst);
        let running = self.inner.lock().unwrap().take();
        if let Some(r) = running {
            drop(r.capture); // stops + joins the capture worker
            // 后台线程 panic 不得静默：monitor 是 running=false 的唯一正常写入
            // 点，panic 会把 UI 冻在"运行中"假活态——记进 last_error 并复位。
            if let Err(e) = r.monitor_thread.join() {
                let msg = format!("sender monitor thread panicked: {e:?}");
                eprintln!("hb_bridge tx: {msg}");
                *self.shared.last_error.lock().unwrap() = Some(msg);
                self.shared.running.store(false, Ordering::SeqCst);
            }
            if let Err(e) = r.sender_thread.join() {
                eprintln!("hb_bridge tx: sender thread panicked: {e:?}");
            }
        }
        // 恢复 Wi-Fi 后台扫描（guard 才有副作用；None 是 no-op）。
        self.wifi_guard.lock().unwrap().take();
        self.shared.running.store(false, Ordering::SeqCst);
    }
}

impl Drop for SenderCore {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Process-wide current sender, for the diagnostics panel (Dart owns the
/// real lifetime; the registry holds a Weak).
static CURRENT: OnceLock<Mutex<Option<Weak<SenderCore>>>> = OnceLock::new();

fn registry() -> &'static Mutex<Option<Weak<SenderCore>>> {
    CURRENT.get_or_init(|| Mutex::new(None))
}

pub(crate) fn register_current(core: &Arc<SenderCore>) {
    *registry().lock().unwrap() = Some(Arc::downgrade(core));
}

fn unregister_current_if(core: &SenderCore) {
    let mut slot = registry().lock().unwrap();
    let same = slot
        .as_ref()
        .and_then(Weak::upgrade)
        .is_some_and(|c| Arc::as_ptr(&c) == ptr::from_ref(core));
    if same {
        *slot = None;
    }
}

/// One-line sender diagnostics: target, connection view and the last
/// connection error (what the sender page hint shows).
pub(crate) fn diagnostics_line() -> String {
    let Some(core) = registry().lock().unwrap().as_ref().and_then(Weak::upgrade) else {
        return "sender: idle".to_owned();
    };
    let s = core.shared();
    let err = s
        .last_error
        .lock()
        .unwrap()
        .clone()
        .unwrap_or_else(|| "none".to_owned());
    format!(
        "sender: target={} running={} connected={} session={} sent={} dtx_silent={} rtt={:.1}ms pcm_drops={} stale_drops={} last_error={}",
        *core.peer.lock().unwrap(),
        s.running.load(Ordering::SeqCst),
        s.connected.load(Ordering::SeqCst),
        s.session_id.load(Ordering::SeqCst),
        s.sent_packets.load(Ordering::Relaxed),
        s.dtx_silent.load(Ordering::Relaxed),
        f32::from_bits(s.rtt_bits.load(Ordering::Relaxed)),
        s.pcm_drops.load(Ordering::Relaxed),
        s.stale_drops.load(Ordering::Relaxed),
        err
    )
}

/// Whether UDP audio sends should pause after a disconnect exceeds `grace`.
fn should_pause_send(disconnected_since: Option<Instant>, now: Instant, grace: Duration) -> bool {
    disconnected_since.is_some_and(|since| now.saturating_duration_since(since) >= grace)
}

/// Send a `push_pcm` packet batch, splitting oversized chunks (`> 4` packets,
/// e.g. OHOS 20 ms = 8 packets) into two halves spaced by 10 ms to match the
/// 10 ms Windows WASAPI cadence without 2.5 ms high-frequency wakeups.
///
/// Immediately skips/aborts the wait if `should_flush_now()` returns `true`
/// (stop requested or newer PCM chunks are already queued in the ring).
fn send_packets_paced<P, F, C, S>(pkts: &[P], mut send: F, mut should_flush_now: C, mut sleep_fn: S)
where
    P: AsRef<[u8]>,
    F: FnMut(&[u8]),
    C: FnMut() -> bool,
    S: FnMut(Duration),
{
    if pkts.len() <= PACING_BURST_THRESHOLD {
        for pkt in pkts {
            send(pkt.as_ref());
        }
        return;
    }
    let split = pkts.len() / 2;
    for pkt in &pkts[..split] {
        send(pkt.as_ref());
    }
    let mut remaining = PACING_DELAY;
    while !remaining.is_zero() && !should_flush_now() {
        let step = remaining.min(PACING_SLICE);
        sleep_fn(step);
        remaining = remaining.saturating_sub(step);
    }
    for pkt in &pkts[split..] {
        send(pkt.as_ref());
    }
}

/// Android: raise the calling thread to `THREAD_PRIORITY_AUDIO` (-16), the
/// same value `android.os.Process.setThreadPriority` uses. `setpriority` on
/// the thread id is allowed for an app's own threads and needs no permission.
#[cfg(target_os = "android")]
fn raise_sender_thread_priority() {
    unsafe {
        let tid = libc::gettid();
        let _ = libc::setpriority(libc::PRIO_PROCESS, tid as libc::id_t, -16);
    }
}

/// HarmonyOS: raise the sender thread via native `OH_QoS_SetThreadQoS`
/// (`QOS_USER_INTERACTIVE`), with `setpriority(-16)` as best-effort fallback.
#[cfg(target_env = "ohos")]
fn raise_sender_thread_priority() {
    const QOS_USER_INTERACTIVE: i32 = 5;
    #[link(name = "qos")]
    unsafe extern "C" {
        fn OH_QoS_SetThreadQoS(level: i32) -> i32;
    }
    #[link(name = "hilog_ndk.z")]
    unsafe extern "C" {
        fn OH_LOG_Print(
            log_type: i32,
            level: i32,
            domain: u32,
            tag: *const core::ffi::c_char,
            fmt: *const core::ffi::c_char,
            ...
        ) -> i32;
    }
    let qos_rc = unsafe { OH_QoS_SetThreadQoS(QOS_USER_INTERACTIVE) };
    let nice_rc = unsafe {
        let tid = libc::syscall(libc::SYS_gettid) as libc::id_t;
        libc::setpriority(libc::PRIO_PROCESS, tid, -16)
    };
    let msg = format!("hb_bridge tx: ohos sender qos={qos_rc} nice={nice_rc}");
    eprintln!("{msg}");
    if let Ok(c_msg) = std::ffi::CString::new(msg) {
        const LOG_APP: i32 = 0;
        const LOG_INFO: i32 = 4;
        unsafe {
            let _ = OH_LOG_Print(
                LOG_APP,
                LOG_INFO,
                0x0201,
                c"HarmonicBus".as_ptr(),
                c"%{public}s".as_ptr(),
                c_msg.as_ptr(),
            );
        }
    }
}

/// Start a loopback capture worker feeding `park`'s ring producer.
///
/// The callback owns a [`ParkedCaptureTx`], so dropping the worker (device
/// switch or teardown) returns the producer to the slot instead of losing it.
#[cfg(not(any(target_os = "android", target_env = "ohos")))]
fn open_capture(
    device: &Option<String>,
    park: Option<CapturePark>,
) -> Result<CaptureHandle, hb_audio_win::AudioError> {
    let tx = {
        let mut slot = park
            .as_ref()
            .expect("device capture always has a parking slot")
            .lock()
            .expect("capture park mutex");
        slot.take()
    };
    let Some(tx) = tx else {
        return Err(hb_audio_win::AudioError::Backend(
            "capture producer missing".to_owned(),
        ));
    };
    let mut holder = ParkedCaptureTx { tx: Some(tx), park };
    hb_audio_win::start_loopback_capture(device.as_deref(), move |pcm, ts| holder.push(pcm, ts))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dummy_packets(n: usize) -> Vec<Vec<u8>> {
        (0..n).map(|i| vec![i as u8]).collect()
    }

    #[test]
    fn pacing_does_not_split_small_chunks() {
        let pkts = dummy_packets(4);
        let mut sent = Vec::new();
        let mut slept = Duration::ZERO;
        send_packets_paced(&pkts, |p| sent.push(p[0]), || false, |d| slept += d);
        assert_eq!(sent, vec![0, 1, 2, 3]);
        assert_eq!(slept, Duration::ZERO);
    }

    #[test]
    fn pacing_splits_eight_packets_into_two_batches_spaced_by_10ms() {
        let pkts = dummy_packets(8);
        let trace = std::cell::RefCell::new(Vec::<&'static str>::new());
        let mut sent = Vec::new();
        let mut slept = Duration::ZERO;
        send_packets_paced(
            &pkts,
            |p| {
                sent.push(p[0]);
                trace.borrow_mut().push("send");
            },
            || false,
            |d| {
                slept += d;
                trace.borrow_mut().push("sleep");
            },
        );
        let trace = trace.into_inner();
        assert_eq!(sent, vec![0, 1, 2, 3, 4, 5, 6, 7]);
        assert_eq!(slept, PACING_DELAY);
        // First 4 sends happen before any sleep; remaining 4 after all sleeps.
        assert_eq!(&trace[..4], &["send", "send", "send", "send"]);
        assert_eq!(&trace[trace.len() - 4..], &["send", "send", "send", "send"]);
        assert!(trace[4..trace.len() - 4].iter().all(|&t| t == "sleep"));
    }

    #[test]
    fn pacing_skips_sleep_when_backlog_or_stop_is_set() {
        let pkts = dummy_packets(8);
        let mut sent = Vec::new();
        let mut slept = Duration::ZERO;
        send_packets_paced(&pkts, |p| sent.push(p[0]), || true, |d| slept += d);
        assert_eq!(sent, vec![0, 1, 2, 3, 4, 5, 6, 7]);
        assert_eq!(slept, Duration::ZERO);
    }

    #[test]
    fn pacing_aborts_wait_early_when_flush_triggers_mid_delay() {
        let pkts = dummy_packets(8);
        let mut sent = Vec::new();
        let sleeps = std::cell::Cell::new(0usize);
        send_packets_paced(
            &pkts,
            |p| sent.push(p[0]),
            || sleeps.get() >= 1,
            |_| sleeps.set(sleeps.get() + 1),
        );
        assert_eq!(sent, vec![0, 1, 2, 3, 4, 5, 6, 7]);
        assert_eq!(sleeps.get(), 1);
    }

    #[test]
    fn should_pause_send_respects_grace_window() {
        let now = Instant::now();
        let grace = Duration::from_secs(30);
        assert!(!should_pause_send(None, now, grace));
        assert!(!should_pause_send(
            Some(now - Duration::from_secs(29)),
            now,
            grace
        ));
        assert!(should_pause_send(
            Some(now - Duration::from_secs(30)),
            now,
            grace
        ));
        assert!(should_pause_send(
            Some(now - Duration::from_secs(120)),
            now,
            grace
        ));
    }
}
