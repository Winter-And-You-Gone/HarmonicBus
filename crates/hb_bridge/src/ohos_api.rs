//! C ABI for the HarmonyOS (ArkTS) app (`cfg(target_env = "ohos")` only).
//!
//! The Flutter build talks to `hb_bridge` through flutter_rust_bridge; the
//! HarmonyOS build has no Dart runtime, so it uses this flat C surface
//! instead. It is deliberately **json-in / json-out** for anything structured
//! (snapshots, discovery lists, diagnostics): the ArkTS side already has a
//! JSON parser, and a flat ABI keeps the NAPI shim tiny and stable.
//!
//! Iron rule (docs/architecture.md) still holds: **audio never crosses this
//! boundary.** PCM enters through [`crate::session::ohos_feed`]'s ring and
//! leaves through the OHAudio renderer inside this library; the C functions
//! here are control/statistics only (1 Hz snapshots, UI actions).
//!
//! Ownership: every `*mut c_char` returned here is owned by the caller and
//! must be released with [`hb_free_string`]. Session handles are opaque
//! pointers from `hb_receiver_start` / `hb_sender_start`; the matching
//! `*_stop` releases them (idempotent on null).

use std::ffi::{CStr, CString, c_char};
use std::net::{SocketAddr, ToSocketAddrs};
use std::sync::Arc;

use crate::session;

fn into_c_string(s: String) -> *mut c_char {
    // Interior NULs cannot appear in our JSON (serde escapes them) or in the
    // diagnostics text; a CString failure would only come from a bug here.
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => CString::new("{\"error\":\"interior nul\"}")
            .expect("literal has no nul")
            .into_raw(),
    }
}

unsafe fn str_arg<'a>(p: *const c_char) -> &'a str {
    if p.is_null() {
        return "";
    }
    // SAFETY: callers pass NUL-terminated UTF-8 (ArkTS strings via NAPI).
    unsafe { CStr::from_ptr(p) }.to_str().unwrap_or("")
}

/// Release a string returned by any `hb_*` function in this module.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_free_string(s: *mut c_char) {
    if s.is_null() {
        return;
    }
    // SAFETY: produced by `CString::into_raw` in this module, freed once.
    drop(unsafe { CString::from_raw(s) });
}

// ---------------------------------------------------------------------------
// Freed-handle guard (stop 后的 UAF 防护)
// ---------------------------------------------------------------------------

/// Addresses of session handles already released by `*_stop`.
///
/// ArkTS keeps the handle in a JS bigint until its wrapper resets it; a poll
/// racing the stop would dereference freed memory. `core_ref`/`sender_ref`
/// reject anything recorded here by returning None (callers fall back to the
/// empty-JSON stub). Addresses can be recycled by the allocator for a *new*
/// handle (ABA): every `*_start` therefore re-arms its address via
/// [`mark_handle_live`], so a live handle is never rejected.
static FREED_HANDLES: std::sync::LazyLock<std::sync::Mutex<std::collections::HashSet<usize>>> =
    std::sync::LazyLock::new(|| std::sync::Mutex::new(std::collections::HashSet::new()));

fn mark_handle_freed(addr: usize) {
    if let Ok(mut set) = FREED_HANDLES.lock() {
        set.insert(addr);
    }
}

fn mark_handle_live(addr: usize) {
    if let Ok(mut set) = FREED_HANDLES.lock() {
        set.remove(&addr);
    }
}

fn handle_is_freed(addr: usize) -> bool {
    FREED_HANDLES
        .lock()
        .map(|set| set.contains(&addr))
        .unwrap_or(false)
}

// ---------------------------------------------------------------------------
// Receiver
// ---------------------------------------------------------------------------

/// Start a receiver.  `jitter_ms` < 0 selects the **adaptive** target (starts
/// at 20 ms, then follows measured network jitter); 0 selects the Wi-Fi 40 ms
/// fixed target; positive picks that fixed watermark.
/// `group` / `password` may be empty (default group / no password).
/// Returns a session handle, or null on failure (see [`hb_last_error`]).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_receiver_start(
    name: *const c_char,
    jitter_ms: f32,
    group: *const c_char,
    password: *const c_char,
) -> *mut c_char {
    clear_last_error();
    let name = unsafe { str_arg(name) }.to_owned();
    let group = unsafe { str_arg(group) }.to_owned();
    let password = unsafe { str_arg(password) }.to_owned();
    let (auto, jitter) = session::resolve_jitter_request(jitter_ms);
    match session::ReceiverCore::start(
        session::ReceiverOptions::production(
            // HarmonyOS 的 OHAudio 后端不接受设备选择（系统输出即唯一目标）。
            name, jitter, group, password, None,
        )
        .with_auto_target(auto),
    ) {
        Ok(core) => {
            let core = Arc::new(core);
            session::receiver::register_current(&core);
            let raw = Arc::into_raw(core) as *mut c_char;
            // The allocator may have recycled a freed handle's address (ABA).
            mark_handle_live(raw as usize);
            raw
        }
        Err(e) => {
            set_last_error(format!("{e:#}"));
            std::ptr::null_mut()
        }
    }
}

/// Stop and release a receiver handle. Null and repeated calls are no-ops.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_receiver_stop(handle: *mut c_char) {
    if handle.is_null() {
        return;
    }
    // SAFETY: the handle came from `Arc::into_raw` in `hb_receiver_start`;
    // stop is called exactly once per handle by the ArkTS owner.
    let core = unsafe { Arc::from_raw(handle as *const session::ReceiverCore) };
    core.stop();
    drop(core);
    mark_handle_freed(handle as usize);
}

/// One JSON snapshot (same fields as the Dart `ReceiverSnapshot`):
/// `{"running":bool,"sources":[…],"maxArrivalGapMs":f32,"avgArrivalGapMs":f32}`.
/// Owner must call [`hb_free_string`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_receiver_snapshot(handle: *mut c_char) -> *mut c_char {
    let Some(core) = (unsafe { core_ref(handle) }) else {
        return into_c_string(
            "{\"running\":false,\"listenerReady\":false,\"listenerError\":null,\"sources\":[]}"
                .to_owned(),
        );
    };
    let shared = core.shared();
    let running = shared.running.load(std::sync::atomic::Ordering::SeqCst);
    let listener_ready = shared
        .listener_ready
        .load(std::sync::atomic::Ordering::SeqCst);
    let listener_error = shared.listener_error.lock().unwrap().clone();
    let sources = shared.sources.lock().unwrap();
    let items: Vec<String> = sources.iter().map(source_json).collect();
    drop(sources);
    let json = format!(
        "{{\"running\":{},\"listenerReady\":{},\"listenerError\":{},\"sources\":[{}],\"maxArrivalGapMs\":{:.3},\"avgArrivalGapMs\":{:.3},\"maxIngressMs\":{:.3}}}",
        running,
        listener_ready,
        serde_json::to_string(&listener_error).unwrap_or_else(|_| "null".to_owned()),
        items.join(","),
        shared
            .max_arrival_gap_us
            .load(std::sync::atomic::Ordering::Relaxed) as f32
            / 1000.0,
        shared
            .avg_arrival_gap_us
            .load(std::sync::atomic::Ordering::Relaxed) as f32
            / 1000.0,
        shared
            .ingress_max_us
            .load(std::sync::atomic::Ordering::Relaxed) as f32
            / 1000.0,
    );
    into_c_string(json)
}

/// 设备列表（接收端可发送的设备）。
///
/// JSON：`[{"name":"Phone-A","host":"192.168.1.16","stale":false}, ...]`
/// 已排除本机自己的播报（多网卡也不会重复出现）。
/// 与 Dart 侧 `ReceiverSession::senders` 同一实现，归属 TTL 也一致。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_receiver_senders(handle: *mut c_char) -> *mut c_char {
    const TTL: std::time::Duration = std::time::Duration::from_secs(10);
    let Some(core) = (unsafe { core_ref(handle) }) else {
        return into_c_string("[]".to_owned());
    };
    let items: Vec<String> = core
        .senders(TTL)
        .into_iter()
        .map(|b| {
            format!(
                "{{\"name\":{},\"host\":\"{}\",\"stale\":{}}}",
                serde_json::to_string(&b.name).unwrap_or_else(|_| "\"\"".to_owned()),
                b.ip,
                b.stale
            )
        })
        .collect();
    into_c_string(format!("[{}]", items.join(",")))
}

/// 设置设备准入（全部接收 / 仅勾选），并向勾选设备发邀请。
///
/// `names_json`：允许名单的 JSON 数组（`accept_all != 0` 时忽略）。
/// `invite_json`：需要主动邀请的设备名 JSON 数组。
/// 与 Dart 侧 `set_selection` 同一实现。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_receiver_set_admission(
    handle: *mut c_char,
    accept_all: i32,
    names_json: *const c_char,
    invite_json: *const c_char,
) {
    let Some(core) = (unsafe { core_ref(handle) }) else {
        return;
    };
    let names: Vec<String> = parse_string_array(unsafe { str_arg(names_json) });
    let invite: Vec<String> = parse_string_array(unsafe { str_arg(invite_json) });

    let policy = if accept_all != 0 {
        hb_net::AdmissionPolicy::All
    } else {
        hb_net::AdmissionPolicy::Selected(names.into_iter().collect())
    };
    core.set_admission(policy);

    // 邀请目标 = 被勾选设备的播报源地址（不是 46002，而是它自己的临时端口）。
    const TTL: std::time::Duration = std::time::Duration::from_secs(10);
    let wanted: std::collections::HashSet<String> = invite.into_iter().collect();
    let targets: Vec<SocketAddr> = core
        .senders(TTL)
        .into_iter()
        .filter(|s| wanted.contains(&s.name))
        .map(|s| s.from)
        .collect();
    core.set_invite_targets(targets);
}

/// 当前正在向本机推流的源 IP（去重），JSON 数组。
///
/// 回环守卫用：本机正在收某 IP 的音频时，向该 IP 推流会形成正反馈哮叫，
/// ArkTS 侧必须拦截（手动也不放行）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_receiver_source_hosts(handle: *mut c_char) -> *mut c_char {
    let Some(core) = (unsafe { core_ref(handle) }) else {
        return into_c_string("[]".to_owned());
    };
    let items: Vec<String> = core
        .source_hosts()
        .iter()
        .map(|h| serde_json::to_string(h).unwrap_or_else(|_| "\"\"".to_owned()))
        .collect();
    into_c_string(format!("[{}]", items.join(",")))
}

/// 解析 ArkTS 传来的 JSON 字符串数组；非法输入当空处理（不 panic）。
fn parse_string_array(json: &str) -> Vec<String> {
    serde_json::from_str::<Vec<String>>(json).unwrap_or_default()
}

/// Set one source's gain in dB (unknown ids are ignored).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_receiver_set_gain(handle: *mut c_char, stream_id: u32, gain_db: f32) {
    if let Some(core) = unsafe { core_ref(handle) } {
        core.set_source_gain(stream_id, gain_db);
    }
}

/// Mute/unmute one source (unknown ids are ignored).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_receiver_set_mute(handle: *mut c_char, stream_id: u32, muted: i32) {
    if let Some(core) = unsafe { core_ref(handle) } {
        core.set_source_mute(stream_id, muted != 0);
    }
}

unsafe fn core_ref<'a>(handle: *mut c_char) -> Option<&'a session::ReceiverCore> {
    if handle.is_null() || handle_is_freed(handle as usize) {
        return None;
    }
    // SAFETY: valid while the caller holds the handle (owner: ArkTS page).
    // Handles recorded in FREED_HANDLES are rejected above: dereferencing one
    // after `hb_receiver_stop` would be use-after-free.
    Some(unsafe { &*(handle as *const session::ReceiverCore) })
}

fn source_json(s: &hb_core::types::SourceStats) -> String {
    format!(
        "{{\"streamId\":{},\"name\":{},\"gainDb\":{:.3},\"muted\":{},\"levelDbfs\":{:.3},\"bufferedMs\":{:.3},\"jitterMs\":{:.3},\"targetMs\":{:.3},\"rttMs\":{:.3},\"lossPct\":{:.4},\"underruns\":{},\"overruns\":{},\"driftPpm\":{:.2}}}",
        s.stream_id,
        serde_json::to_string(&s.name).unwrap_or_else(|_| "\"\"".to_owned()),
        s.gain_db,
        s.muted,
        s.level_dbfs,
        s.buffered_ms,
        s.jitter_ms,
        s.target_ms,
        s.rtt_ms,
        s.loss_pct,
        s.underruns,
        s.overruns,
        s.drift_ppm
    )
}

// ---------------------------------------------------------------------------
// Sender
// ---------------------------------------------------------------------------

/// Start a sender toward `peer` ("ip" or "ip:port"). PCM comes from the ArkTS
/// capture host through [`crate::session::ohos_feed`]; this returns a handle
/// or null (see [`hb_last_error`]).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_sender_start(
    peer: *const c_char,
    name: *const c_char,
    group: *const c_char,
    password: *const c_char,
) -> *mut c_char {
    clear_last_error();
    let peer_text = unsafe { str_arg(peer) };
    let addr = match resolve_peer(peer_text) {
        Ok(a) => a,
        Err(e) => {
            set_last_error(e);
            return std::ptr::null_mut();
        }
    };
    let name = unsafe { str_arg(name) }.to_owned();
    let group = unsafe { str_arg(group) }.to_owned();
    let password = unsafe { str_arg(password) }.to_owned();
    match session::SenderCore::start(session::SenderOptions {
        peer_ctrl: addr,
        name,
        group,
        password,
        capture: session::CaptureMode::None,
    }) {
        Ok(core) => {
            let core = Arc::new(core);
            session::sender::register_current(&core);
            session::ohos_feed::register(&core);
            let raw = Arc::into_raw(core) as *mut c_char;
            // The allocator may have recycled a freed handle's address (ABA).
            mark_handle_live(raw as usize);
            raw
        }
        Err(e) => {
            set_last_error(format!("{e:#}"));
            std::ptr::null_mut()
        }
    }
}

/// Stop and release a sender handle (idempotent on null).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_sender_stop(handle: *mut c_char) {
    if handle.is_null() {
        return;
    }
    // SAFETY: from `Arc::into_raw` in `hb_sender_start`, stopped once.
    let core = unsafe { Arc::from_raw(handle as *const session::SenderCore) };
    core.stop();
    drop(core);
    mark_handle_freed(handle as usize);
}

/// One JSON snapshot: `{"running","sessionId","connected","rttMs",
/// "sentPackets","levelDbfs","lastError"}`. Owner frees the string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_sender_snapshot(handle: *mut c_char) -> *mut c_char {
    let Some(core) = (unsafe { sender_ref(handle) }) else {
        return into_c_string(
            "{\"running\":false,\"sessionId\":0,\"connected\":false,\"rttMs\":0,\"sentPackets\":0,\"levelDbfs\":-60,\"lastError\":null}"
                .to_owned(),
        );
    };
    let s = core.shared();
    // effective_error：采集中断优先于连接类错误（与 Flutter/Dart 侧同一口径，
    // 见 snapshot.rs 的 2026-11-08 修复）。裸读 last_error 会漏报
    // “已连接但没声音”。
    let err = s.effective_error();
    let json = format!(
        "{{\"running\":{},\"sessionId\":{},\"connected\":{},\"rttMs\":{:.3},\"sentPackets\":{},\"levelDbfs\":{:.3},\"lastError\":{},\"ohosActive\":{}}}",
        s.running.load(std::sync::atomic::Ordering::SeqCst),
        s.session_id.load(std::sync::atomic::Ordering::SeqCst),
        s.connected.load(std::sync::atomic::Ordering::SeqCst),
        f32::from_bits(s.rtt_bits.load(std::sync::atomic::Ordering::Relaxed)),
        s.sent_packets.load(std::sync::atomic::Ordering::Relaxed),
        f32::from_bits(s.level_dbfs_bits.load(std::sync::atomic::Ordering::Relaxed)),
        serde_json::to_string(&err).unwrap_or_else(|_| "null".to_owned()),
        session::ohos_feed::hb_ohos_sender_active(),
    );
    into_c_string(json)
}

unsafe fn sender_ref<'a>(handle: *mut c_char) -> Option<&'a session::SenderCore> {
    if handle.is_null() || handle_is_freed(handle as usize) {
        return None;
    }
    // SAFETY: valid while the caller holds the handle (owner: ArkTS page).
    // Handles recorded in FREED_HANDLES are rejected above: dereferencing one
    // after `hb_sender_stop` would be use-after-free.
    Some(unsafe { &*(handle as *const session::SenderCore) })
}

fn resolve_peer(text: &str) -> Result<SocketAddr, String> {
    let text = text.trim();
    if text.is_empty() {
        return Err("peer address is empty".to_owned());
    }
    if let Ok(ip) = text.parse::<std::net::IpAddr>() {
        return Ok(SocketAddr::new(ip, hb_net::CTRL_PORT));
    }
    text.to_socket_addrs()
        .map_err(|e| format!("resolve {text}: {e}"))?
        .next()
        .ok_or_else(|| format!("peer {text} did not resolve"))
}

// ---------------------------------------------------------------------------
// Discovery
// ---------------------------------------------------------------------------

/// 发送端信标会话（接收端的「设备列表」靠它填）。
///
/// Flutter 那边这件事由 `api::presence::PresenceSession` 做，而 `api/` 整个目录
/// 是 `#[cfg(not(target_env = "ohos"))]`——结果就是**鸿蒙采集端从来没广播过
/// 自己**：音频流能推过去（接收端开着全部接收），但接收端的设备列表
/// 里看不到它。用户 2026-11-04 现场：混音台有两路源，设备列表只有一个。
static PRESENCE: std::sync::Mutex<Option<hb_net::SenderPresence>> = std::sync::Mutex::new(None);

/// 开始广播「我可以发送」。重复调用会先停掉旧会话。
///
/// 失败不报错：发不出信标也能手填地址推流，不该因此阻断主流程。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_presence_start(name: *const c_char, group: *const c_char) {
    let name = unsafe { str_arg(name) };
    let group = unsafe { str_arg(group) };
    let mut slot = match PRESENCE.lock() {
        Ok(g) => g,
        Err(_) => return,
    };
    if let Some(mut old) = slot.take() {
        old.stop();
    }
    let gid = (!group.is_empty()).then_some(group);
    if let Ok(presence) = hb_net::SenderPresence::start(name, gid) {
        *slot = Some(presence);
    }
}

/// 停止广播（幂等）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_presence_stop() {
    let mut slot = match PRESENCE.lock() {
        Ok(g) => g,
        Err(_) => return,
    };
    if let Some(mut old) = slot.take() {
        old.stop();
    }
}

/// 邀请 TTL：与 Flutter 侧 `api::presence::INVITE_TTL` 同口径 ——
/// 接收端每 2 s 重发一次邀请，两个周期加余量，丢一包不掉邀请。
const INVITE_TTL: std::time::Duration = std::time::Duration::from_secs(6);

/// Receivers that invited this device recently (newest last), as a JSON array
/// `[{"ip":"x.x.x.x","port":46000}]`. Empty array when nobody is asking; the
/// port is the receiver's control TCP port, so `ip:port` feeds
/// `hb_sender_start` directly. Owner must call [`hb_free_string`].
///
/// 断裂修复（2026-11-08）：PRESENCE 之前只有 start/stop，鸿蒙采集端收不到
/// 「接收端点了本机」的 kind=5 邀请，自动开始发送整条链路缺了入口。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_presence_wanted() -> *mut c_char {
    // 与 Dart 侧 PresenceInner::wanted 同一加锁形状：持有外层会话锁读邀请表。
    let items: Vec<String> = match PRESENCE.lock() {
        Ok(slot) => match slot.as_ref() {
            Some(presence) => presence
                .wanted(INVITE_TTL)
                .iter()
                .map(|w| {
                    let host = w.ctrl_addr.ip().to_string();
                    format!(
                        "{{\"ip\":{},\"port\":{}}}",
                        serde_json::to_string(&host).unwrap_or_else(|_| "\"\"".to_owned()),
                        w.ctrl_addr.port()
                    )
                })
                .collect(),
            None => Vec::new(),
        },
        Err(_) => Vec::new(),
    };
    into_c_string(format!("[{}]", items.join(",")))
}

/// A discovery browse session (opaque). Created by `hb_discovery_start`.
pub struct OhosDiscovery {
    core: Arc<session::DiscoveryCore>,
}

/// Start browsing `group`'s receivers (empty = default group). Null on error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_discovery_start(group: *const c_char) -> *mut OhosDiscovery {
    clear_last_error();
    let group = unsafe { str_arg(group) }.to_owned();
    match session::DiscoveryCore::start(group) {
        Ok(core) => Box::into_raw(Box::new(OhosDiscovery { core })),
        Err(e) => {
            set_last_error(format!("{e:#}"));
            std::ptr::null_mut()
        }
    }
}

/// Stop browsing and release the session (idempotent on null).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_discovery_stop(session: *mut OhosDiscovery) {
    if session.is_null() {
        return;
    }
    // SAFETY: from `Box::into_raw` in `hb_discovery_start`, stopped once.
    let s = unsafe { Box::from_raw(session) };
    s.core.stop();
    drop(s);
}

/// Current receiver list as JSON:
/// `[{"instance","name","host","port","address"}, …]`. Poll at ~500 ms.
/// Owner frees the string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_discovery_snapshot(session: *mut OhosDiscovery) -> *mut c_char {
    let Some(s) = (unsafe { discovery_ref(session) }) else {
        return into_c_string("[]".to_owned());
    };
    // 探测已在 DiscoveryCore 的后台线程里跑；这里只读缓存。
    // 之前在这里直接 poll()，而每轮要等满 300 ms 应答窗口，
    // 相当于把网络等待压在 UI 线程上（每秒卡 300 ms）。
    let list: Vec<String> = s
        .core
        .snapshot()
        .into_iter()
        .map(|entry| {
            // 2026-11-01: `SnapshotEntry` 改为 { ep, stale }（广播发现重写后）。
            // 这里之前还在读旧字段，导致 OHOS 目标一直编译不过。
            let ep = &entry.ep;
            let host = ep.addr.ip().to_string();
            format!(
                "{{\"instance\":{},\"name\":{},\"host\":{},\"port\":{},\"address\":{},\"stale\":{}}}",
                serde_json::to_string(&ep.instance).unwrap_or_else(|_| "\"\"".into()),
                serde_json::to_string(&ep.name).unwrap_or_else(|_| "\"\"".into()),
                serde_json::to_string(&host).unwrap_or_else(|_| "\"\"".into()),
                ep.addr.port(),
                serde_json::to_string(&ep.addr.to_string()).unwrap_or_else(|_| "\"\"".into()),
                entry.stale
            )
        })
        .collect();
    into_c_string(format!("[{}]", list.join(",")))
}

unsafe fn discovery_ref<'a>(session: *mut OhosDiscovery) -> Option<&'a OhosDiscovery> {
    if session.is_null() {
        return None;
    }
    // SAFETY: valid while the caller holds the handle.
    Some(unsafe { &*session })
}

// ---------------------------------------------------------------------------
// Diagnostics
// ---------------------------------------------------------------------------

/// Multi-line diagnostics text (local IPs, sessions, discovery health).
/// Owner frees the string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_diagnostics() -> *mut c_char {
    let mut out = String::new();
    out.push_str(&format!(
        "HarmonicBus {} (harmonyos)\n",
        env!("CARGO_PKG_VERSION")
    ));
    out.push_str("local ipv4:\n");
    for (ip, iface) in hb_net::local_ipv4_interfaces() {
        out.push_str(&format!("  {ip} ({iface})\n"));
    }
    out.push_str(&session::receiver::diagnostics_line());
    out.push('\n');
    out.push_str(&session::sender::diagnostics_line());
    out.push('\n');
    out.push_str(&session::discovery::status_text());
    into_c_string(out)
}

// ---------------------------------------------------------------------------
// Last error (thread-local, for the failed start call that just returned null)
// ---------------------------------------------------------------------------

thread_local! {
    static LAST_ERROR: std::cell::RefCell<Option<String>> = const { std::cell::RefCell::new(None) };
}

fn set_last_error(e: String) {
    LAST_ERROR.with(|slot| *slot.borrow_mut() = Some(e));
}

fn clear_last_error() {
    LAST_ERROR.with(|slot| *slot.borrow_mut() = None);
}

/// Last start failure text, or an empty string. Owner frees the string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_last_error() -> *mut c_char {
    let text = LAST_ERROR
        .with(|slot| slot.borrow().clone())
        .unwrap_or_default();
    into_c_string(text)
}

/// Link-quality score (0–100, higher is better) for the receiver status
/// badge. Pure function shared with the Flutter FFI side — the formula must
/// not be duplicated into ArkTS.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hb_link_score(rtt_ms: f32, jitter_ms: f32, loss_pct: f32) -> i32 {
    crate::quality::link_score(rtt_ms, jitter_ms, loss_pct) as i32
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_peer_accepts_bare_ip_and_host_port() {
        let a = resolve_peer("192.168.1.5").unwrap();
        assert_eq!(a.port(), hb_net::CTRL_PORT);
        let a = resolve_peer("127.0.0.1:47000").unwrap();
        assert_eq!(a.port(), 47000);
        assert!(resolve_peer("").is_err());
        assert!(resolve_peer("   ").is_err());
    }

    #[test]
    fn last_error_roundtrip() {
        clear_last_error();
        assert_eq!(LAST_ERROR.with(|s| s.borrow().clone()), None);
        set_last_error("boom".to_owned());
        assert_eq!(
            LAST_ERROR.with(|s| s.borrow().clone()).as_deref(),
            Some("boom")
        );
        clear_last_error();
    }

    /// Snapshot JSON must stay parseable for the ArkTS side (no trailing
    /// commas, escaped quotes in names).
    #[test]
    fn source_json_escapes_names() {
        let stats = hb_core::types::SourceStats {
            stream_id: 3,
            name: "a\"b\\c".into(),
            gain_db: 0.0,
            muted: false,
            level_dbfs: -60.0,
            buffered_ms: 0.0,
            jitter_ms: 0.0,
            rtt_ms: 0.0,
            loss_pct: 0.0,
            underruns: 0,
            overruns: 0,
            drift_ppm: 0.0,
        };
        let json = source_json(&stats);
        let parsed: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed["streamId"], 3);
        assert_eq!(parsed["name"], "a\"b\\c");
    }
}
