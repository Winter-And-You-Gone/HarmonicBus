//! Receiver-side session for the Flutter app: assembles `ControlServer` +
//! `AudioSocket` + UDP discovery + `ReceiverEngine` into one start/stop object.
//! Wiring mirrors `crates/hb_host/src/receiver.rs` (第 2 期接线裁定): a UDP
//! thread forwards datagrams to an engine-owner thread that polls
//! `events()`/`stats()` at 1 Hz and re-applies source names idempotently;
//! `drop_session` is followed by a ~50 ms flush margin before shutdown.
//!
//! Audio never crosses the FFI: `ReceiverRt::mix_into` runs either on the
//! platform playback worker ([`PlaybackMode::Device`]: WASAPI on Windows,
//! Oboe on Android) or on a paced synthetic pull thread
//! ([`PlaybackMode::Synthetic`]; tests / device-less hosts).

use std::collections::HashMap;
use std::net::SocketAddr;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use anyhow::Context;

// Platform playback backend (cfg-gated; the Windows path is unchanged).
#[cfg(target_os = "android")]
use hb_audio_android::OutputHandle as PlatformOutputHandle;
#[cfg(target_env = "ohos")]
use hb_audio_ohos::OutputHandle as PlatformOutputHandle;
#[cfg(not(any(target_os = "android", target_env = "ohos")))]
use hb_audio_win::OutputHandle as PlatformOutputHandle;
use hb_core::engine::ReceiverEngine;
use hb_core::types::{EngineConfig, MAX_SOURCES, SourceId};

/// 自适应模式的起始目标（ms）。由 `hb_core` 定义，这里转导出供 API 层用。
pub(crate) const AUTO_START_MS_HINT: f32 = hb_core::engine::AUTO_START_MS;

/// 解析宿主传来的 `jitter_ms`：FRB 与 C ABI 共用同一套语义。
///
/// - `< 0`：连续自适应；`-1` 为默认冷启动 20ms，`<= -20`（如 `-125`）表示携带
///   持久化的自动档记忆起步水位（取绝对值并夹紧在 `20..=150ms`）；
/// - `0`：Wi-Fi 40ms 固定档（历史哨兵，见 `NativeCore.ets` 与 `ohos_api` 的契约）；
/// - `> 0`：该固定水位。
///
/// 返回 `(是否自适应, 目标 ms)`，目标已 clamp 到 2..=250。
///
/// 两个入口曾经各写一套：C ABI 把 0 当 40ms，FRB 把 0 clamp 成 2ms —— 同一个 0
/// 在 Flutter 与 HarmonyOS 上差了 20 倍水位。抽成一个函数，避免以后再分叉。
pub(crate) fn resolve_jitter_request(jitter_ms: f32) -> (bool, f32) {
    let auto = jitter_ms < 0.0;
    let requested = if auto {
        let mag = -jitter_ms;
        if mag >= AUTO_START_MS_HINT {
            mag.clamp(AUTO_START_MS_HINT, hb_core::engine::AUTO_ELASTIC_MAX_MS)
        } else {
            AUTO_START_MS_HINT
        }
    } else if jitter_ms == 0.0 {
        hb_core::types::WIFI_TARGET_MS
    } else {
        jitter_ms
    };
    (auto, requested.clamp(2.0, 250.0))
}
use hb_net::{
    AUDIO_PORT, AudioSocket, BroadcastResponder, CTRL_PORT, ControlServer, ReceiverInviter,
    ServerConfig, ServerEvent, StreamFilter,
};

/// Session-scoped Wi-Fi bgscan suppression (best-effort, same contract as the
/// sender side): only `Engaged` yields a guard; NoWifi/Failed stay silent —
/// the mitigation is an optimization, never a session-setup gate.
fn engage_wifi_guard() -> Option<hb_audio_win::wifi_tuning::WifiScanGuard> {
    match hb_audio_win::wifi_tuning::engage_wifi_scan_guard() {
        hb_audio_win::wifi_tuning::WifiScanGuardOutcome::Engaged(g) => Some(g),
        _ => None,
    }
}

use super::playback_watchdog::{
    PlaybackHandle, PlaybackSlot, REBUILD_BACKOFF_STEPS, StopSignal, WATCHDOG_POLL,
    run_playback_watchdog,
};
#[cfg(target_os = "android")]
use super::receiver_android;
use super::snapshot::RxShared;

impl PlaybackHandle for PlatformOutputHandle {
    fn is_finished(&self) -> bool {
        self.is_finished()
    }

    fn restarts(&self) -> u32 {
        self.restarts()
    }

    fn last_error(&self) -> Option<String> {
        self.last_error()
    }
}

/// Max UDP audio datagram: 24 B header + 120 frames × 2ch × 4 B.
const PKT_BUF: usize = 984;
/// Engine-owner loop poll tick.
const TICK: Duration = Duration::from_millis(25);
/// docs/protocol.md §1 第 2 期裁定: after `drop_session`, leave the
/// per-connection writers a flush margin before shutting down, else the bye
/// frames may be truncated.
const BYE_FLUSH: Duration = Duration::from_millis(50);

/// How `ReceiverRt::mix_into` is driven.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum PlaybackMode {
    /// Open the default output device; the platform worker pulls (production:
    /// WASAPI on Windows, Oboe on Android).
    Device,
    /// A paced synthetic pull thread (tests / device-less hosts). Test-only
    /// today: production always pulls from the platform worker.
    #[cfg_attr(not(test), allow(dead_code))]
    Synthetic {
        /// Wall-clock period of one pull (production callbacks are 10 ms).
        period: Duration,
        /// Frames per pull (slice length = frames × 2 samples).
        frames: usize,
    },
}

/// Everything `ReceiverCore::start` needs. Production callers use
/// [`ReceiverOptions::production`]; tests bind ephemeral loopback ports and
/// switch discovery off.
pub(crate) struct ReceiverOptions {
    pub name: String,
    /// Jitter buffer target watermark in ms (engine clamps to 2..=250).
    /// When `auto_target` is set this is only the starting point.
    pub jitter_target_ms: f32,
    /// Continuously adapt the target watermark from measured network jitter.
    pub auto_target: bool,
    /// Group this receiver serves (docs/protocol.md §1「群组」).
    pub group: String,
    /// Group password; empty = open group.
    pub password: String,
    /// TCP control bind address (production: `0.0.0.0:46000`).
    pub ctrl_bind: SocketAddr,
    /// UDP audio bind address (production: `0.0.0.0:46001`).
    pub audio_bind: SocketAddr,
    /// Answer UDP discovery probes (best effort; failure is a warning).
    pub advertise: bool,
    /// Render endpoint friendly name for playback; `None` = default device.
    /// Windows-only (Android/HarmonyOS pick the system output themselves).
    pub output_device: Option<String>,
    pub playback: PlaybackMode,
}

impl ReceiverOptions {
    /// Enable continuous adaptive target watermark (builder style so existing
    /// call sites keep compiling unchanged).
    pub(crate) fn with_auto_target(mut self, auto: bool) -> Self {
        self.auto_target = auto;
        self
    }

    pub(crate) fn production(
        name: String,
        jitter_target_ms: f32,
        group: String,
        password: String,
        output_device: Option<String>,
    ) -> Self {
        // 统一绑定通配地址 0.0.0.0：接收端只被动接受 TCP 连接与 UDP 音频包。
        // 绑死启动时的具体 IP 在 DHCP 换租约或 Wi-Fi 漫游/重连后会彻底失效
        // （Android netd 会销毁绑在旧 IP 上的 TCP 监听，UDP 也会死绑旧 IP 收不到
        // 新地址的包，导致发现信标已切到新 IP 而控制面/音频面全部失联）。
        Self {
            name,
            jitter_target_ms,
            auto_target: false,
            group,
            password,
            ctrl_bind: SocketAddr::from((std::net::Ipv4Addr::UNSPECIFIED, CTRL_PORT)),
            audio_bind: SocketAddr::from((std::net::Ipv4Addr::UNSPECIFIED, AUDIO_PORT)),
            advertise: true,
            output_device,
            playback: PlaybackMode::Device,
        }
    }
}

/// 引擎配置：`auto_target` 必须来自调用方。
///
/// `api/receiver.rs` 用 `jitter_ms < 0` 表达「自适应」，非负表达固定档
/// （15/40/85 三档），解析后经 `with_auto_target` 传到这里。
/// 这里曾经硬编码 `true`：用户选固定档实际全走自适应，且控制器起点固定
/// 20ms，选了 85ms 也会被第一次 tick 拉下来——三档等于形同虚设。
fn engine_config(opts: &ReceiverOptions) -> EngineConfig {
    EngineConfig {
        device_name: opts.name.clone(),
        jitter_target_ms: opts.jitter_target_ms,
        auto_target: opts.auto_target,
        max_sources: MAX_SOURCES,
    }
}

/// Control command forwarded from the FRB facade to the engine-owner thread
/// (the engine is `Send` non-`Sync` and owned there).
enum CtrlCmd {
    Gain { id: SourceId, db: f32 },
    Mute { id: SourceId, muted: bool },
}

/// Running resources, taken out of [`ReceiverCore::inner`] by `stop`.
struct Running {
    audio: Arc<AudioSocket>,
    server: Arc<ControlServer>,
    udp_thread: JoinHandle<()>,
    owner_thread: JoinHandle<()>,
    /// Caller-level playback watchdog (`PlaybackMode::Device` only): detects
    /// Oboe/WASAPI/OHAudio stream death and rebuilds from `rt_slot` with
    /// bounded backoff.
    watchdog_thread: Option<JoinHandle<()>>,
    pull_thread: Option<JoinHandle<()>>,
    /// Dropping stops the UDP-broadcast discovery responder (§0.1) and the
    /// inviter that asks the selected senders to connect.
    bcast: Option<BroadcastResponder>,
    _inviter: Option<ReceiverInviter>,
}

/// Receiver session (non-RT side). All methods are `&self` and thread-safe:
/// control goes through a channel to the engine-owner thread, teardown
/// through the `inner` mutex. `Drop` runs the full stop path.
pub(crate) struct ReceiverCore {
    /// Resolved TCP control address (test binding uses an ephemeral port).
    ctrl_addr: SocketAddr,
    /// Session jitter target, for the diagnostics panel.
    jitter_target_ms: f32,
    stop_signal: Arc<StopSignal>,
    shared: Arc<RxShared>,
    cmd_tx: mpsc::Sender<CtrlCmd>,
    inner: Mutex<Option<Running>>,
    /// Device-mode playback handle + selected device, shared between
    /// `switch_output_device`, `stop`, and `watchdog_thread` (serialized by
    /// `switch_lock`).
    playback: Arc<Mutex<PlaybackSlot<PlatformOutputHandle>>>,
    /// Parking slot for `ReceiverRt` while no playback worker holds it.
    /// A device switch or watchdog rebuild drops the old worker (its callback
    /// hands the rt back here on drop) and opens the new one from the same
    /// slot — the engine, its jitter buffers and the network session are never
    /// rebuilt.
    rt_slot: Arc<Mutex<Option<hb_core::engine::ReceiverRt>>>,
    /// Sender beacon source addresses the inviter keeps pulling. Written by
    /// [`ReceiverCore::set_invite_targets`] whenever the selection changes.
    invite_targets: Arc<Mutex<Vec<SocketAddr>>>,
    /// Serializes output-device switches and watchdog rebuilds against `stop`
    /// (all own the playback worker). Never taken while holding `inner`
    /// (order: switch_lock → inner / playback).
    switch_lock: Arc<Mutex<()>>,
    /// Wi-Fi bgscan 抑制（会话期缓解链路停顿，见 docs/latency-budget.md）：
    /// 有 WLAN 时会话期关后台扫描，stop/drop 恢复原值；非 Windows 或无线网卡
    /// 机器 engage 返回 NoWifi，此字段保持 None。
    wifi_guard: Mutex<Option<hb_audio_win::wifi_tuning::WifiScanGuard>>,
}

impl ReceiverCore {
    pub(crate) fn start(opts: ReceiverOptions) -> anyhow::Result<Self> {
        let shared = Arc::new(RxShared::default());
        let stop = Arc::new(AtomicBool::new(false));
        let stop_signal = Arc::new(StopSignal::new(Arc::clone(&stop)));
        let switch_lock = Arc::new(Mutex::new(()));
        let (cmd_tx, cmd_rx) = mpsc::channel::<CtrlCmd>();

        // Binds first: failures here need no thread cleanup.
        //
        // 主链路地址可能刚好消失（换网/拔线）：退回通配地址，宁可回到旧的
        // 「由内核选路」，也不要因为一个地址失效就让整个接收端起不来。
        let audio = Arc::new(match AudioSocket::bind_addr(opts.audio_bind) {
            Ok(s) => s,
            Err(e) if !opts.audio_bind.ip().is_unspecified() => {
                let fallback = SocketAddr::from(([0, 0, 0, 0], opts.audio_bind.port()));
                AudioSocket::bind_addr(fallback).with_context(|| {
                    format!(
                        "bind audio UDP {fallback} (after {e} on {})",
                        opts.audio_bind
                    )
                })?
            }
            Err(e) => return Err(e).with_context(|| format!("bind audio UDP {}", opts.audio_bind)),
        });
        let audio_addr = audio.local_addr().context("resolve audio UDP port")?;
        let audio_port = audio_addr.port();
        // 群组策略：空群组名 = 默认群组；空密码 = 不设口令（docs/protocol.md §1）。
        let group_cfg = hb_net::GroupConfig {
            name: (!opts.group.is_empty()).then(|| opts.group.clone()),
            password: (!opts.password.is_empty()).then(|| opts.password.clone()),
        };
        // 控制端口用同一个策略：指定地址绑不上就用通配地址。探测也走
        // bind_tcp_listener，TIME_WAIT 残留不该把绑定踢回通配地址。
        let ctrl_bind = if opts.ctrl_bind.ip().is_unspecified() {
            opts.ctrl_bind
        } else {
            match hb_net::bind_tcp_listener(opts.ctrl_bind) {
                Ok(probe) => {
                    drop(probe);
                    opts.ctrl_bind
                }
                Err(_) => SocketAddr::from(([0, 0, 0, 0], opts.ctrl_bind.port())),
            }
        };
        let server = Arc::new(
            ControlServer::bind(
                ctrl_bind,
                audio_port,
                ServerConfig {
                    group: group_cfg,
                    ..ServerConfig::default()
                },
            )
            .with_context(|| format!("bind control TCP {}", opts.ctrl_bind))?,
        );
        let ctrl_addr = server.local_addr();
        *shared.ctrl_addr.lock().unwrap() = ctrl_addr.to_string();
        *shared.audio_addr.lock().unwrap() = audio_addr.to_string();
        shared
            .listener_ready
            .store(server.is_listener_healthy(), Ordering::SeqCst);
        eprintln!("hb_bridge rx: listening tcp={ctrl_addr} udp={audio_addr}");

        let group = (!opts.group.is_empty()).then_some(opts.group.as_str());

        // UDP-broadcast discovery responder (protocol.md §0.1): the only
        // discovery channel since mDNS was removed (2026-11-01 — the multicast
        // path never resolved a receiver on the target networks). A bind
        // failure only degrades to "type the address by hand".
        let bcast = if opts.advertise {
            let responder = BroadcastResponder::bind(opts.name.clone(), ctrl_addr.port(), group);
            // ANNOUNCE 应答源钉到 ctrl 绑定 IP：应答从 0.0.0.0 socket 出去时
            // 源 IP 由内核按去程路由选，多网卡/VPN 下发送端会学到"没绑 46000"
            // 的那个地址，永远连不上（提交 2031902 的失效模式）。绑定失败回退
            // 内核路由选择（with_reply_source 的 per-send fallback）。
            match (responder, opts.ctrl_bind.ip()) {
                (Ok(r), std::net::IpAddr::V4(ip)) if ip != std::net::Ipv4Addr::UNSPECIFIED => {
                    Some(r.with_reply_source(std::net::IpAddr::V4(ip)))
                }
                (Ok(r), _) => Some(r),
                (Err(e), _) => {
                    eprintln!("hb_bridge rx: broadcast discovery unavailable ({e})");
                    None
                }
            }
        } else {
            None
        };

        // 邀请发射器（2026-11-01，接收端设备列表）：把「被勾选的设备」从
        // 名单变成"请你连我"。目标地址由 `set_invite_targets` 在每次勾选变化
        // 时写入——邀请必须发到发送端播报的源端口，不是 46002。
        let invite_targets: Arc<Mutex<Vec<SocketAddr>>> = Arc::new(Mutex::new(Vec::new()));
        let core_targets = Arc::clone(&invite_targets);
        let inviter = if opts.advertise {
            match ReceiverInviter::start(ctrl_addr.port(), group, Arc::clone(&invite_targets)) {
                Ok(i) => Some(i),
                Err(e) => {
                    eprintln!("hb_bridge rx: invite broadcaster unavailable ({e})");
                    None
                }
            }
        } else {
            None
        };

        let (mut engine, rt) = ReceiverEngine::new(engine_config(&opts));
        if opts.auto_target && opts.jitter_target_ms > AUTO_START_MS_HINT {
            eprintln!(
                "hb_bridge rx: auto jitter cold-start seeded at {:.1}ms",
                opts.jitter_target_ms
            );
        }
        let filter = Arc::new(StreamFilter::new());

        // Playback driver. On failure: nothing has been spawned yet except
        // the server/discovery, so a mini-cleanup suffices. The rt handle goes
        // through a parking slot so a later device switch can reuse it.
        let rt_slot = Arc::new(Mutex::new(Some(rt)));
        let playback = start_playback(&opts, &stop, &rt_slot);
        let (output, pull_thread) = match playback {
            Ok(v) => v,
            Err(e) => {
                server.shutdown();
                drop(bcast);
                return Err(e);
            }
        };

        // UDP thread: forward raw datagrams to the engine owner (host wiring),
        // 连同 socket 侧的到达时间戳一起——引擎侧自己取时间会把线程排空延迟
        // 算进网络抖动。
        let (pkt_tx, pkt_rx) = mpsc::channel::<(Vec<u8>, u64)>();
        let udp_thread = {
            let audio = Arc::clone(&audio);
            let filter = Arc::clone(&filter);
            let shared = Arc::clone(&shared);
            std::thread::Builder::new()
                .name("hb-bridge-rx-udp".into())
                .spawn(move || {
                    let mut buf = [0u8; PKT_BUF];
                    // 逐包到达间隔统计（AudioRelay 式“延迟”指标）：max/avg 是
                    // 最近 1 秒窗口值（停顿过去会回落，图/CSV 才能看出变化），
                    // worst 是会话累计最大值（诊断用，不回落）。
                    let mut last_arrival: Option<Instant> = None;
                    let mut window_start = Instant::now();
                    let mut gap_sum_us: u64 = 0;
                    let mut gap_count: u64 = 0;
                    let mut window_max_us: u64 = 0;
                    let mut worst_us: u64 = 0;
                    loop {
                        match audio.recv_filtered(&mut buf, &filter) {
                            Ok(Some(p)) => {
                                let now = Instant::now();
                                // 到达时间戳必须在这里取（socket 刚返回），不能留给
                                // 引擎侧：中间隔着 mpsc 与线程唤醒，那段延迟会被算成
                                // 网络到达间隔，污染抖动估计。见 hb_core 的同名注释。
                                let arrival_ns = hb_core::engine::now_ns();
                                let is_dtx = p.packet_bytes >= hb_core::packet::HEADER_LEN
                                    && (buf[3] & hb_core::packet::FLAG_DTX_SILENCE) != 0;
                                if is_dtx {
                                    // DTX 静音保活包（1Hz）不计入到达间隔与突发统计，
                                    // 并清除 last_arrival 避免恢复首包把整段静音间隔
                                    // 误算成 gapMax/worst。
                                    last_arrival = None;
                                    if now.duration_since(window_start).as_millis() >= 1000 {
                                        shared.max_arrival_gap_us.store(0, Ordering::Relaxed);
                                        shared.avg_arrival_gap_us.store(0, Ordering::Relaxed);
                                        window_start = now;
                                        gap_sum_us = 0;
                                        gap_count = 0;
                                        window_max_us = 0;
                                    }
                                } else {
                                    shared.audio_packets.fetch_add(1, Ordering::Relaxed);
                                    if let Some(l) = last_arrival {
                                        let gap_us = now.duration_since(l).as_micros() as u64;
                                        // 正常节拍 2.5ms/包；<1ms 只可能是攒包后突发投递。
                                        if gap_us < 1_000 {
                                            shared.burst_pkts.fetch_add(1, Ordering::Relaxed);
                                        }
                                        gap_sum_us += gap_us;
                                        gap_count += 1;
                                        window_max_us = window_max_us.max(gap_us);
                                        if gap_us > worst_us {
                                            worst_us = gap_us;
                                            shared.worst_arrival_gap_us.store(
                                                worst_us.min(u32::MAX as u64) as u32,
                                                Ordering::Relaxed,
                                            );
                                        }
                                        // 每秒滚动一次窗口。
                                        if now.duration_since(window_start).as_millis() >= 1000 {
                                            shared.max_arrival_gap_us.store(
                                                window_max_us.min(u32::MAX as u64) as u32,
                                                Ordering::Relaxed,
                                            );
                                            shared.avg_arrival_gap_us.store(
                                                (gap_sum_us / gap_count.max(1)).min(u32::MAX as u64)
                                                    as u32,
                                                Ordering::Relaxed,
                                            );
                                            window_start = now;
                                            gap_sum_us = 0;
                                            gap_count = 0;
                                            window_max_us = 0;
                                        }
                                    }
                                    last_arrival = Some(now);
                                }
                                if pkt_tx
                                    .send((buf[..p.packet_bytes].to_vec(), arrival_ns))
                                    .is_err()
                                {
                                    break; // owner gone
                                }
                            }
                            Ok(None) => break, // stop()
                            Err(e) => {
                                eprintln!("hb_bridge rx: udp recv error: {e}");
                                shared.udp_dead.store(true, Ordering::SeqCst);
                                break;
                            }
                        }
                    }
                })
                .context("spawn receiver UDP thread")?
        };

        // Engine owner: feeds the engine, mirrors control events, polls
        // events()/stats() at 1 Hz (docs/ffi.md host contract).
        let owner_thread = {
            let stop = Arc::clone(&stop);
            let shared = Arc::clone(&shared);
            let filter = Arc::clone(&filter);
            let server = Arc::clone(&server);
            std::thread::Builder::new()
                .name("hb-bridge-rx-engine".into())
                .spawn(move || {
                    let mut live: HashMap<SourceId, String> = HashMap::new();
                    let mut last_report = Instant::now();
                    loop {
                        if stop.load(Ordering::SeqCst) {
                            break;
                        }
                        match pkt_rx.recv_timeout(TICK) {
                            Ok(first) => {
                                // 出队延迟 = 排空节拍 + 线程调度，纯宿主开销；记最大值
                                // 供诊断（若它接近毫秒级，抖动估计就被宿主污染了）。
                                let mut ingress_us =
                                    hb_core::engine::now_ns().saturating_sub(first.1) / 1_000;
                                engine.on_udp_packet_stamped(&first.0, first.1);
                                while let Ok(p) = pkt_rx.try_recv() {
                                    ingress_us = ingress_us
                                        .max(hb_core::engine::now_ns().saturating_sub(p.1) / 1_000);
                                    engine.on_udp_packet_stamped(&p.0, p.1);
                                }
                                shared.ingress_max_us.fetch_max(
                                    ingress_us.min(u32::MAX as u64) as u32,
                                    Ordering::Relaxed,
                                );
                            }
                            Err(mpsc::RecvTimeoutError::Timeout) => {}
                            Err(mpsc::RecvTimeoutError::Disconnected) => break,
                        }

                        // 同步控制面监听健康度：若底层监听线程因网络切换/socket 失效
                        // 进入重建或失败态，快照立即可见，UI 不再假装绿色「运行中」。
                        let healthy = server.is_listener_healthy();
                        let prev_healthy = shared.listener_ready.swap(healthy, Ordering::SeqCst);
                        let rebinds = server.listener_rebinds();
                        shared.listener_rebinds.store(rebinds, Ordering::Relaxed);
                        let cur_err = server.listener_error();
                        {
                            let mut slot = shared.listener_error.lock().unwrap();
                            if *slot != cur_err {
                                *slot = cur_err.clone();
                            }
                        }
                        if prev_healthy != healthy {
                            eprintln!(
                                "hb_bridge rx: ctrl listener healthy={healthy} rebinds={rebinds} err={}",
                                cur_err.as_deref().unwrap_or("none")
                            );
                        }

                        for ev in server.poll_events() {
                            match ev {
                                ServerEvent::SourceJoined {
                                    session_id,
                                    name,
                                    resumed,
                                    peer,
                                } => {
                                    // 记下对端 IP：回环判定要用（A↔B 互推会啸叫）。
                                    shared
                                        .source_peers
                                        .lock()
                                        .unwrap()
                                        .insert(session_id, peer.ip());
                                    live.insert(session_id, name.clone());
                                    // 音频面同流异源的廉价加固：钉住 TCP 对端 IP，
                                    // 白名单内 id 从别的 IP 发来的 UDP 包按伪造丢弃。
                                    // 只按 IP 不按端口（TCP/UDP 临时端口本来就不同）。
                                    filter.note_peer(session_id, peer.ip());
                                    filter.insert(session_id);
                                    engine.set_source_name(session_id, &name);
                                    // 重新加入即解除挂起。**任何**加入都解除，不只在
                                    // resumed 时：resume 需要「宽限期内 + 设备名完全相同」，
                                    // 名字变了就是新槽位，旧槽位会一直挂着静音。
                                    // 挂起与用户的 muted 是两个独立状态，这里不碰 muted。
                                    engine.set_source_suspended(session_id, false);
                                    eprintln!(
                                        "hb_bridge rx: source joined {session_id} \"{name}\" (resumed={resumed})"
                                    );
                                }
                                ServerEvent::SourceLeft { session_id, .. } => {
                                    // 宽限期保留 TCP 槽位：挂起输出。
                                    // 只动 suspended，不动用户的 muted——否则卡片上的静音按钮会自己变红。
                                    engine.set_source_suspended(session_id, true);
                                }
                                ServerEvent::SourceExpired { session_id, .. } => {
                                    filter.remove(session_id);
                                    live.remove(&session_id);
                                    // 回环守卫的 IP 记账一并清掉：不清的话，A 曾收过 B
                                    // 的流、源过期后，B 换当接收端时 A 向 B 推流会被
                                    // 旧记录误拦一个会话期。
                                    shared
                                        .source_peers
                                        .lock()
                                        .unwrap()
                                        .remove(&session_id);
                                    // 真正释放槽位：只清自己的 map 不够，槽位要等“5 秒没有
                                    // 可播数据”才被 dormancy 回收——只要有 UDP 包就永不回收。
                                    engine.release_source(session_id);
                                }
                                ServerEvent::StatsReported {
                                    session_id, rtt_ms, ..
                                } => {
                                    engine.note_peer_rtt(session_id, rtt_ms);
                                }
                                ServerEvent::Rejected { name, reason } => {
                                    eprintln!("hb_bridge rx: rejected \"{name}\": {reason}");
                                }
                            }
                        }

                        while let Ok(cmd) = cmd_rx.try_recv() {
                            match cmd {
                                CtrlCmd::Gain { id, db } => engine.set_source_gain(id, db),
                                CtrlCmd::Mute { id, muted } => engine.set_source_mute(id, muted),
                            }
                        }

                        // Contract (docs/ffi.md): events() must be polled at
                        // 1 Hz or the engine never releases dormant slots.
                        // Bridge v1 surfaces underruns/joins via stats only.
                        if last_report.elapsed() >= Duration::from_secs(1) {
                            if last_report.elapsed() > Duration::from_secs(3) {
                                last_report = Instant::now(); // resync after a stall
                            } else {
                                last_report += Duration::from_secs(1);
                            }
                            let _ = engine.events();
                            // 第 2 期裁定: set_source_name on a slot whose first
                            // UDP packet has not arrived yet is a silent no-op —
                            // re-apply every tick while the source is live.
                            for (id, name) in &live {
                                engine.set_source_name(*id, name);
                            }
                            *shared.sources.lock().unwrap() = engine.stats();
                        }
                    }
                    // Exit path (stop flag or UDP death): kick every live
                    // source, then leave the writer threads the flush margin
                    // before the facade shuts the server down.
                    for id in live.keys() {
                        let _ = server.drop_session(*id, "receiver shutting down");
                    }
                    std::thread::sleep(BYE_FLUSH);
                    // UDP 死亡（非 stop()）触发的退场：自己 shutdown，别让
                    // server 继续 accept 新 hello、发指向死端口的 welcome。
                    // stop() 路径里 facade 会再调一次（幂等）。
                    if shared.udp_dead.load(Ordering::SeqCst) {
                        shared.listener_ready.store(false, Ordering::SeqCst);
                        *shared.listener_error.lock().unwrap() =
                            Some("音频收包端口异常退出，接收会话已停止".to_owned());
                        server.shutdown();
                    }
                    shared.listener_ready.store(false, Ordering::SeqCst);
                    shared.running.store(false, Ordering::SeqCst);
                })
                .context("spawn receiver engine-owner thread")?
        };

        shared.running.store(true, Ordering::SeqCst);

        let device_mode = matches!(opts.playback, PlaybackMode::Device);
        let playback = Arc::new(Mutex::new(PlaybackSlot {
            handle: output,
            device: opts.output_device.clone(),
            device_mode,
        }));
        let watchdog_thread = if device_mode {
            let playback_w = Arc::clone(&playback);
            let rt_slot_w = Arc::clone(&rt_slot);
            let switch_lock_w = Arc::clone(&switch_lock);
            let stop_signal_w = Arc::clone(&stop_signal);
            let shared_w = Arc::clone(&shared);
            Some(
                std::thread::Builder::new()
                    .name("hb-bridge-rx-watchdog".into())
                    .spawn(move || {
                        run_playback_watchdog(
                            playback_w,
                            rt_slot_w,
                            switch_lock_w,
                            stop_signal_w,
                            shared_w,
                            WATCHDOG_POLL,
                            REBUILD_BACKOFF_STEPS,
                            |dev, rt, park| open_playback(dev, rt, Some(park)),
                        );
                    })
                    .context("spawn receiver playback watchdog thread")?,
            )
        } else {
            None
        };

        Ok(Self {
            ctrl_addr,
            jitter_target_ms: opts.jitter_target_ms,
            stop_signal,
            shared,
            cmd_tx,
            inner: Mutex::new(Some(Running {
                audio,
                server,
                udp_thread,
                owner_thread,
                watchdog_thread,
                pull_thread,
                bcast,
                _inviter: inviter,
            })),
            playback,
            rt_slot,
            invite_targets: core_targets,
            switch_lock,
            wifi_guard: Mutex::new(engage_wifi_guard()),
        })
    }

    /// Switch the playback endpoint **while the session keeps running**
    /// (2026-10-29). The engine, its jitter buffers, the TCP/UDP session and
    /// the discovery responder are untouched: only the platform playback
    /// worker is replaced. Dropping the old worker stops it and its callback
    /// hands `ReceiverRt` back through the parking slot, so the new worker
    /// picks up the very same mixer state (no reset, no re-buffer).
    ///
    /// `None`/blank selects the system default device. A device that cannot
    /// be opened returns an error **and keeps the previous endpoint playing**
    /// — a bad pick must not silence a running session.
    pub(crate) fn switch_output_device(&self, device: Option<String>) -> anyhow::Result<()> {
        let device = device.filter(|d| !d.trim().is_empty());
        // Serialized against `stop` and watchdog rebuilds; the slow part
        // (worker join + device open, both bounded) runs outside `inner` and
        // `playback` mutexes so concurrent readers never block on a device call.
        let _switch = self.switch_lock.lock().unwrap();
        if self.inner.lock().unwrap().is_none() {
            return Err(anyhow::anyhow!("receiver is not running"));
        }
        let (old, previous) = {
            let mut slot = self.playback.lock().unwrap();
            if !slot.device_mode {
                return Err(anyhow::anyhow!("playback device is not selectable here"));
            }
            (slot.handle.take(), slot.device.clone())
        };
        // Stop the current worker first; its drop returns rt to the slot.
        drop(old);
        let opened = match self.take_rt_bounded() {
            Some(rt) => open_playback(&device, rt, Some(Arc::clone(&self.rt_slot))),
            None => Err(anyhow::anyhow!(
                "旧播放 worker 未归还混音句柄（设备可能卡死），稍后可重试切换"
            )),
        };
        match opened {
            Ok(handle) => {
                let mut slot = self.playback.lock().unwrap();
                slot.handle = Some(handle);
                slot.device = device;
                Ok(())
            }
            Err(e) => {
                // Roll back to the endpoint that was working before.
                let restored = {
                    self.take_rt_bounded()
                        .map(|rt| open_playback(&previous, rt, Some(Arc::clone(&self.rt_slot))))
                };
                match restored {
                    Some(Ok(handle)) => {
                        self.playback.lock().unwrap().handle = Some(handle);
                        Err(e.context("switching output device failed; previous device restored"))
                    }
                    _ => Err(e.context("switching output device failed and restore also failed")),
                }
            }
        }
    }

    /// TCP control address (resolved port for ephemeral binds).
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn ctrl_addr(&self) -> SocketAddr {
        self.ctrl_addr
    }

    /// 有界等待并取走 park 槽里的混音句柄。
    ///
    /// 旧播放 worker 的 join 是 500ms 有界的：超时只表示"不再等待"，worker
    /// 可能还卡在 WASAPI 调用里、稍后才把 rt 放回槽位。这里再给它最多 2s，
    /// 否则一次切换失败（新设备打不开 + 槽位暂空）会把会话卡成"运行中但
    /// 无声"且不可重试。
    fn take_rt_bounded(&self) -> Option<hb_core::engine::ReceiverRt> {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        loop {
            if let Some(rt) = self.rt_slot.lock().unwrap().take() {
                return Some(rt);
            }
            if std::time::Instant::now() >= deadline {
                return None;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
    }

    /// Devices that are currently beaconing on this segment (接收端设备列表).
    ///
    /// Empty when the responder failed to bind — the UI then simply shows no
    /// candidates, and the user can still rely on senders dialling in.
    /// 当前正在向本机推流的源 IP（去重、排序）。回环守卫用。
    pub(crate) fn source_hosts(&self) -> Vec<String> {
        let peers = self.shared.source_peers.lock().unwrap();
        let mut out: Vec<String> = peers.values().map(|ip| ip.to_string()).collect();
        out.sort_unstable();
        out.dedup();
        out
    }

    pub(crate) fn senders(&self, ttl: std::time::Duration) -> Vec<hb_net::SenderBeacon> {
        let inner = self.inner.lock().unwrap();
        // 排除本机自己的播报（2026-11-01 现场）：采集端页与接收端页在
        // IndexedStack 里同时存活，本进程也在播报；不过滤就会出现「自己」，
        // 多网卡（VirtualBox host-only 等）时还会重复出现两次。
        let local = local_ip_set();
        inner
            .as_ref()
            .and_then(|r| r.bcast.as_ref())
            .map(|b| drop_local_senders(b.senders(ttl), &local))
            .unwrap_or_default()
    }

    /// Replace the per-device admission policy (全部接收 / 仅勾选).
    pub(crate) fn set_admission(&self, policy: hb_net::AdmissionPolicy) {
        if let Some(r) = self.inner.lock().unwrap().as_ref() {
            r.server.set_admission(policy);
        }
    }

    /// Addresses the inviter should keep asking to connect.
    ///
    /// The caller derives them from the current selection (name → beacon source
    /// address). Passing an empty list stops inviting, which is what
    /// 全部接收 relies on: senders dial in on their own, nobody is pulled.
    pub(crate) fn set_invite_targets(&self, addrs: Vec<SocketAddr>) {
        *self.invite_targets.lock().unwrap() = addrs;
    }

    /// Snapshot state handle for FRB stream pushers.
    pub(crate) fn shared(&self) -> Arc<RxShared> {
        Arc::clone(&self.shared)
    }

    pub(crate) fn set_source_gain(&self, id: SourceId, db: f32) {
        let _ = self.cmd_tx.send(CtrlCmd::Gain { id, db });
    }

    pub(crate) fn set_source_mute(&self, id: SourceId, muted: bool) {
        let _ = self.cmd_tx.send(CtrlCmd::Mute { id, muted });
    }

    /// Idempotent full teardown. The owner thread performs the bye round +
    /// 50 ms flush first; then the playback watchdog exits, playback stops,
    /// the UDP thread is unblocked, and the server shuts down (host order).
    pub(crate) fn stop(&self) {
        // Signal stop + wake the playback watchdog immediately BEFORE taking
        // `switch_lock`, so any backoff sleep terminates at once and the
        // watchdog exits cleanly (it only uses `switch_lock.try_lock()`, so
        // joining it under `_switch` cannot deadlock).
        self.stop_signal.notify();
        let _switch = self.switch_lock.lock().unwrap();
        let running = self.inner.lock().unwrap().take();
        if let Some(r) = running {
            // 后台线程 panic 不得静默：running=false 的唯一正常写入点在 owner
            // 线程末尾，panic 会把 UI 冻在"运行中"假活态。这里兜底上报。
            if let Err(e) = r.owner_thread.join() {
                // includes bye round + BYE_FLUSH
                eprintln!("hb_bridge rx: receiver owner thread panicked: {e:?}");
                // running=false 的正常写入点在 owner 线程末尾：panic 会把 UI 冻
                // 在"运行中"假活态，这里兜底复位（RxShared 无 last_error 通道，
                // 接收端错误可见性走 running 状态本身）。
                self.shared.running.store(false, Ordering::SeqCst);
            }
            if let Some(h) = r.watchdog_thread
                && let Err(e) = h.join()
            {
                eprintln!("hb_bridge rx: playback watchdog thread panicked: {e:?}");
            }
            // Stop the playback worker first: no more mixing (watchdog has
            // already exited so it cannot re-open after this drop).
            drop(self.playback.lock().unwrap().handle.take());
            if let Some(h) = r.pull_thread
                && let Err(e) = h.join()
            {
                eprintln!("hb_bridge rx: playback pull thread panicked: {e:?}");
            }
            r.audio.stop(); // unblocks recv_filtered; the UDP thread exits
            if let Err(e) = r.udp_thread.join() {
                eprintln!("hb_bridge rx: udp thread panicked: {e:?}");
            }
            r.server.shutdown();
        }
        self.shared.running.store(false, Ordering::SeqCst);

        // 恢复 Wi-Fi 后台扫描（guard 才有副作用；None 是 no-op）。
        self.wifi_guard.lock().unwrap().take();
        unregister_current_if(self);
        #[cfg(target_os = "android")]
        receiver_android::unregister_if(self);
    }

    /// Diagnostics block for the settings panel: session view plus per-source
    /// counters (underruns/overruns/drift) that the mixer card does not show —
    /// the data needed to explain "欠载持续增长" field reports.
    pub(crate) fn diagnostics_line(&self) -> String {
        let max_gap = self.shared.max_arrival_gap_us.load(Ordering::Relaxed);
        let avg_gap = self.shared.avg_arrival_gap_us.load(Ordering::Relaxed);
        let worst_gap = self.shared.worst_arrival_gap_us.load(Ordering::Relaxed);
        let burst = self.shared.burst_pkts.load(Ordering::Relaxed);
        let ingress_us = self.shared.ingress_max_us.load(Ordering::Relaxed);
        let cb_over = hb_core::engine::diag_callbacks_over_target();
        let (cb_n, cb_last, cb_max, res_err, fill_iters) = hb_core::engine::diag_counters();
        let pb_restarts = self.shared.playback_restarts.load(Ordering::Relaxed);
        let pb_rebuilding = self.shared.playback_rebuilding.load(Ordering::Relaxed);
        let pb_err = self
            .shared
            .playback_last_error
            .lock()
            .ok()
            .and_then(|g| g.clone())
            .unwrap_or_else(|| "none".to_owned());
        let audio_addr = self
            .shared
            .audio_addr
            .lock()
            .ok()
            .map(|g| g.clone())
            .unwrap_or_else(|| "unknown".to_owned());
        let listener_ready = self.shared.listener_ready.load(Ordering::SeqCst);
        let listener_rebinds = self.shared.listener_rebinds.load(Ordering::Relaxed);
        let listener_err = self
            .shared
            .listener_error
            .lock()
            .ok()
            .and_then(|g| g.clone())
            .unwrap_or_else(|| "none".to_owned());
        let mut out = format!(
            "receiver: running={} ctrl={} audio={} listener_ready={} listener_rebinds={} listener_error={} jitter_target={}ms gap_last1s={:.1}ms avg={:.1}ms worst={:.1}ms burst_pkts={} ingress_max={:.2}ms cb_over_target={}\n  cb n={} last={}f max={}f res_err={} fill_iters={}\n  playback: restarts={} rebuilding={} last_error={}\n",
            self.shared.running.load(Ordering::SeqCst),
            self.ctrl_addr,
            audio_addr,
            listener_ready,
            listener_rebinds,
            listener_err,
            self.jitter_target_ms,
            max_gap as f32 / 1000.0,
            avg_gap as f32 / 1000.0,
            worst_gap as f32 / 1000.0,
            burst,
            ingress_us as f32 / 1000.0,
            cb_over,
            cb_n,
            cb_last,
            cb_max,
            res_err,
            fill_iters,
            pb_restarts,
            pb_rebuilding,
            pb_err,
        );
        if cb_over > 0 {
            out.push_str(
                "  ⚠ 播放回调粒度 > 抖动缓冲目标：每次回调必然欠载，调目标水位无效——\
                 检查平台回调帧数（见上面的 cb max）。\n",
            );
        }
        let sources = self.shared.sources.lock().unwrap();
        if sources.is_empty() {
            out.push_str("  sources: none\n");
        } else {
            for s in sources.iter() {
                out.push_str(&format!(
                    "  src {} \"{}\": buf={:.1}ms jitter={:.1}ms rtt={:.1}ms loss={:.2}% underruns={} overruns={} drift={:+.0}ppm level={:.1}dBFS\n",
                    s.stream_id,
                    s.name,
                    s.buffered_ms,
                    s.jitter_ms,
                    s.rtt_ms,
                    s.loss_pct,
                    s.underruns,
                    s.overruns,
                    s.drift_ppm,
                    s.level_dbfs
                ));
            }
        }
        out
    }
}

impl Drop for ReceiverCore {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Process-wide current receiver, for the diagnostics panel (Dart owns the
/// real lifetime; the registry holds a Weak).
static CURRENT: OnceLock<Mutex<Option<Weak<ReceiverCore>>>> = OnceLock::new();

fn registry() -> &'static Mutex<Option<Weak<ReceiverCore>>> {
    CURRENT.get_or_init(|| Mutex::new(None))
}

pub(crate) fn register_current(core: &Arc<ReceiverCore>) {
    *registry().lock().unwrap() = Some(Arc::downgrade(core));
}

fn unregister_current_if(core: &ReceiverCore) {
    let mut slot = registry().lock().unwrap();
    let same = slot
        .as_ref()
        .and_then(Weak::upgrade)
        .is_some_and(|c| Arc::as_ptr(&c) == ptr::from_ref(core));
    if same {
        *slot = None;
    }
}

/// One-line receiver diagnostics (idle when no session is live).
pub(crate) fn diagnostics_line() -> String {
    match registry().lock().unwrap().as_ref().and_then(Weak::upgrade) {
        Some(core) => core.diagnostics_line(),
        None => "receiver: idle".to_owned(),
    }
}

/// Build the `mix_into` driver. `rt` is taken from the parking slot and moved
/// into the playback closure (Send per docs/ffi.md split-engine contract); the
/// closure hands it back to the slot when the worker stops, so a later device
/// switch can re-open with the same mixer state.
fn start_playback(
    opts: &ReceiverOptions,
    stop: &Arc<AtomicBool>,
    rt_slot: &Arc<Mutex<Option<hb_core::engine::ReceiverRt>>>,
) -> anyhow::Result<(Option<PlatformOutputHandle>, Option<JoinHandle<()>>)> {
    match opts.playback {
        PlaybackMode::Device => {
            let rt = rt_slot
                .lock()
                .unwrap()
                .take()
                .ok_or_else(|| anyhow::anyhow!("mixer handle missing"))?;
            let output = open_playback(&opts.output_device, rt, Some(Arc::clone(rt_slot)))
                .context("open output device")?;
            Ok((Some(output), None))
        }
        PlaybackMode::Synthetic { period, frames } => {
            let stop = Arc::clone(stop);
            let rt = rt_slot
                .lock()
                .unwrap()
                .take()
                .ok_or_else(|| anyhow::anyhow!("mixer handle missing"))?;
            let pull = std::thread::Builder::new()
                .name("hb-bridge-rx-pull".into())
                .spawn(move || {
                    let mut rt = rt;
                    let mut out = vec![0.0f32; frames * 2];
                    loop {
                        if stop.load(Ordering::SeqCst) {
                            break;
                        }
                        out.fill(0.0); // contract: caller pre-zeroes (docs/ffi.md)
                        rt.mix_into(&mut out);
                        std::thread::sleep(period);
                    }
                })
                .context("spawn synthetic pull thread")?;
            Ok((None, Some(pull)))
        }
    }
}

/// Owns `ReceiverRt` inside the playback closure and hands it back to the
/// parking slot when the closure is dropped (i.e. when the worker stops).
///
/// This is what makes a live device switch possible: dropping the old output
/// handle joins its thread, the closure drops, and `Drop` returns the mixer
/// handle — with all its jitter-buffer state — to the slot the new worker
/// then takes it from. The RT path itself only does an `Option::as_mut`, so
/// no lock is introduced on the audio callback (docs/ffi.md RT rules).
struct ParkedRt {
    rt: Option<hb_core::engine::ReceiverRt>,
    park: Option<Arc<Mutex<Option<hb_core::engine::ReceiverRt>>>>,
}

impl ParkedRt {
    fn new(
        rt: hb_core::engine::ReceiverRt,
        park: Option<Arc<Mutex<Option<hb_core::engine::ReceiverRt>>>>,
    ) -> Self {
        Self { rt: Some(rt), park }
    }

    fn mix(&mut self, out: &mut [f32]) {
        if let Some(rt) = self.rt.as_mut() {
            rt.mix_into(out);
        } else {
            out.fill(0.0);
        }
    }
}

impl Drop for ParkedRt {
    fn drop(&mut self) {
        if let (Some(rt), Some(park)) = (self.rt.take(), self.park.take())
            && let Ok(mut slot) = park.lock()
        {
            *slot = Some(rt);
        }
    }
}

/// Open the platform playback worker for `device` and hand it `rt`.
///
/// On platforms without device selection the argument is ignored (the system
/// output is the only target there).
fn open_playback(
    device: &Option<String>,
    rt: hb_core::engine::ReceiverRt,
    park: Option<Arc<Mutex<Option<hb_core::engine::ReceiverRt>>>>,
) -> anyhow::Result<PlatformOutputHandle> {
    let mut holder = ParkedRt::new(rt, park);
    #[cfg(target_os = "android")]
    let opened = {
        let _ = device;
        hb_audio_android::open_default_output(move |out| holder.mix(out))
    };
    #[cfg(target_env = "ohos")]
    let opened = {
        let _ = device;
        hb_audio_ohos::open_default_output(move |out| holder.mix(out))
    };
    #[cfg(not(any(target_os = "android", target_env = "ohos")))]
    let opened = match device.as_deref() {
        // Named endpoint: unknown/unplugged is a hard error, never a silent
        // fallback (the user picked that device).
        Some(name) => hb_audio_win::open_named_output(name, move |out| holder.mix(out)),
        None => hb_audio_win::open_default_output(move |out| holder.mix(out)),
    };
    opened.map_err(anyhow::Error::from)
}

/// 本机所有 IPv4 地址的集合：用于把「自己」从设备列表里剔除。
///
/// 采集端页与接收端页在 IndexedStack 里同时存活，本进程也在播报；多网卡
/// （VirtualBox host-only、Hyper-V 之类）时同一个自己还会出现两次。
fn local_ip_set() -> std::collections::HashSet<std::net::IpAddr> {
    hb_net::local_ipv4_interfaces()
        .into_iter()
        .map(|(ip, _)| ip)
        .collect()
}

/// 过滤本机播报的纯逻辑（单测用；生产路径见 [`ReceiverCore::senders`]）。
fn drop_local_senders(
    senders: Vec<hb_net::SenderBeacon>,
    local: &std::collections::HashSet<std::net::IpAddr>,
) -> Vec<hb_net::SenderBeacon> {
    senders
        .into_iter()
        .filter(|s| !local.contains(&s.ip))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 手动固定档（jitter_ms ≥ 0）必须真的关掉自适应。
    ///
    /// 现场语义：`api/receiver.rs` 用 `jitter_ms < 0` 表达自适应，非负是固定档
    /// （15/40/85）。这一层曾经硬编码 `auto_target: true`，于是三档全部走自适应，
    /// 且控制器起点固定 20ms —— 用户选 85ms 实际得到 ~20ms，三档形同虚设。
    #[test]
    fn production_options_bind_wildcard_for_ip_roam_resilience() {
        let opts =
            ReceiverOptions::production("rx".into(), 40.0, String::new(), String::new(), None);
        assert!(
            opts.ctrl_bind.ip().is_unspecified(),
            "ctrl_bind must be 0.0.0.0 so IP changes never orphan TCP 46000, got {}",
            opts.ctrl_bind
        );
        assert_eq!(opts.ctrl_bind.port(), CTRL_PORT);
        assert!(
            opts.audio_bind.ip().is_unspecified(),
            "audio_bind must be 0.0.0.0 so IP changes never orphan UDP 46001, got {}",
            opts.audio_bind
        );
        assert_eq!(opts.audio_bind.port(), AUDIO_PORT);
    }

    #[test]
    fn engine_config_follows_the_requested_jitter_mode() {
        let fixed =
            ReceiverOptions::production("t".into(), 85.0, String::new(), String::new(), None)
                .with_auto_target(false);
        let cfg = engine_config(&fixed);
        assert!(!cfg.auto_target, "固定档不得启用自适应");
        assert_eq!(cfg.jitter_target_ms, 85.0, "固定档必须保留用户选的目标");

        let auto = ReceiverOptions::production(
            "t".into(),
            hb_core::engine::AUTO_START_MS,
            String::new(),
            String::new(),
            None,
        )
        .with_auto_target(true);
        assert!(engine_config(&auto).auto_target, "自适应档必须启用自适应");
    }

    /// 同一个 `jitter_ms` 在 Flutter（FRB）与 HarmonyOS（C ABI）上必须得到同样的结果。
    ///
    /// 曾经：C ABI 把 0 当 Wi-Fi 40ms，FRB 把 0 clamp 成 2ms —— 同一个 0 差 20 倍水位。
    #[test]
    fn jitter_request_semantics_are_shared() {
        assert_eq!(resolve_jitter_request(-1.0), (true, AUTO_START_MS_HINT));
        // 携带持久化的自动档记忆水位（<= -20ms）按绝对值夹紧在 20..=150ms。
        assert_eq!(resolve_jitter_request(-125.0), (true, 125.0));
        assert_eq!(resolve_jitter_request(-300.0), (true, 150.0));
        assert_eq!(resolve_jitter_request(-10.0), (true, AUTO_START_MS_HINT));
        assert_eq!(
            resolve_jitter_request(0.0),
            (false, hb_core::types::WIFI_TARGET_MS)
        );
        assert_eq!(resolve_jitter_request(15.0), (false, 15.0));
        assert_eq!(resolve_jitter_request(40.0), (false, 40.0));
        assert_eq!(resolve_jitter_request(85.0), (false, 85.0));
        // 越界 clamp 到 2..=250，与 set_jitter_target_now 同口径。
        assert_eq!(resolve_jitter_request(1_000.0), (false, 250.0));
    }

    fn beacon(name: &str, ip: [u8; 4]) -> hb_net::SenderBeacon {
        hb_net::SenderBeacon {
            name: name.into(),
            ip: std::net::IpAddr::from(ip),
            from: std::net::SocketAddr::from((ip, 40000)),
            stale: false,
        }
    }

    /// 现场（2026-11-01）：设备列表里出现了本机自己，多网卡时还出现两次。
    /// 本机播报必须被剔除，别的机器照常保留。
    #[test]
    fn local_beacons_are_dropped_from_the_sender_list() {
        let local: std::collections::HashSet<_> = [
            std::net::IpAddr::from([192, 168, 5, 14]),
            std::net::IpAddr::from([192, 168, 56, 1]),
        ]
        .into_iter()
        .collect();

        let out = drop_local_senders(
            vec![
                beacon("Winter Desktop", [192, 168, 5, 14]), // 自己（真实网卡）
                beacon("Winter Desktop", [192, 168, 56, 1]), // 自己（VirtualBox）
                beacon("X200Pro", [192, 168, 5, 16]),        // 手机
            ],
            &local,
        );

        assert_eq!(out.len(), 1, "只应留下别的设备，实际 {out:?}");
        assert_eq!(out[0].name, "X200Pro");
    }

    #[test]
    fn no_local_address_means_nothing_is_dropped() {
        let out = drop_local_senders(
            vec![beacon("A", [10, 0, 0, 2]), beacon("B", [10, 0, 0, 3])],
            &std::collections::HashSet::new(),
        );
        assert_eq!(out.len(), 2);
    }
}
