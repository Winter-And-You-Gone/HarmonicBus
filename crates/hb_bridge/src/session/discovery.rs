//! Sender-side mDNS browsing core (docs/protocol.md §0 + §0.1): owns one
//! `MdnsDiscovery` and the last-seen receiver map, and merges the
//! UDP-broadcast discovery fallback so a filtered/snooped multicast path can
//! never leave the UI blind. The FRB facade (`api::discovery`) polls it from
//! a pusher thread; this module stays free of FFI types so it is
//! unit-testable without a Dart isolate.
//!
//! Lifecycle: `start` opens the daemon and starts browsing; `stop` withdraws
//! the browse and is idempotent; `Drop` is the backstop. A stopped core
//! keeps its last snapshot — the UI clears the list when it stops the
//! session, not by watching a partial teardown.
//!
//! Merge rule: broadcast entries (keyed by IP, replaced wholesale on every
//! probe, so a receiver that stops answering disappears on the next probe)
//! are overlaid by mDNS entries keyed by control address — mDNS carries the
//! canonical display name; broadcast fills the gaps. Endpoints hosted on this
//! machine are filtered out: a sender must not offer the local receiver to
//! itself (visible as "HarmonicBus <own ip>" while the same PC receives).
//!
//! Diagnostics: a process-wide [`status_text`] snapshot (mDNS/broadcast
//! health, last errors, counts) backs the app's settings-page panel — a field
//! report of "discovery is empty" then says *which* channel is down.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use hb_net::{
    BROADCAST_PORT, BroadcastEndpoint, Discovery, DiscoveryEvent, MdnsDiscovery, ReceiverEndpoint,
    local_ipv4_interfaces, probe_sweep, probe_with_unicast,
};

/// How often the sender re-probes via broadcast while browsing.
const BCAST_PROBE_INTERVAL: Duration = Duration::from_secs(1);
/// Reply-collection window of one probe.
const BCAST_PROBE_WINDOW: Duration = Duration::from_millis(300);
/// How long a broadcast-found receiver stays listed without a fresh answer.
/// Must exceed a few probe intervals: a single lost reply must not blank the
/// list (that caused a 1 Hz "found ↔ searching" flicker in group mode).
const BCAST_TTL: Duration = Duration::from_secs(12);

/// How long a receiver stays listed after mDNS reports it gone.
///
/// `mdns-sd` emits `ServiceRemoved` when a cached record's TTL lapses, which
/// also happens for a receiver that is perfectly alive but whose announcements
/// were lost (AP multicast filtering, phone doze, Wi-Fi power save). Removing
/// the entry on the first `Down` therefore blanked the list for a poll or two
/// and made devices "disappear and come back" every few seconds — the same
/// failure the broadcast path already guards with [`BCAST_TTL`].
///
/// A `Down` is treated as *pending*: the entry keeps rendering for this long
/// and is dropped only if no fresh `Up` arrives meanwhile. A receiver that
/// really went away still disappears, just [`SEEN_GRACE`] later.
const SEEN_GRACE: Duration = Duration::from_secs(8);

/// An mDNS-discovered receiver plus its pending-removal marker.
#[derive(Clone, Debug)]
struct SeenEntry {
    ep: ReceiverEndpoint,
    /// Set when mDNS reported the service gone; cleared by a fresh `Up`.
    down_at: Option<Instant>,
}

/// Process-wide discovery health for the diagnostics panel (one browsing
/// session at a time — the UI owns it).
#[derive(Default, Clone)]
pub(crate) struct DiscoveryStatus {
    /// A browsing session exists (sender side). A receiver-only process has
    /// none — the diagnostics panel then says "not browsing" instead of the
    /// misleading "unavailable".
    pub active: bool,
    /// Group being browsed ("" = 默认群组); shown so a field report of
    /// "discovery is empty" can be attributed to the wrong group.
    pub group: String,
    pub mdns_ok: bool,
    pub mdns_error: Option<String>,
    pub bcast_ok: bool,
    pub bcast_error: Option<String>,
    pub mdns_count: usize,
    pub bcast_count: usize,
    pub last_probe_ms: Option<u128>,
}

static STATUS: OnceLock<Mutex<DiscoveryStatus>> = OnceLock::new();

fn status() -> &'static Mutex<DiscoveryStatus> {
    STATUS.get_or_init(|| Mutex::new(DiscoveryStatus::default()))
}

/// One-line-per-fact diagnostics text for the settings panel.
pub(crate) fn status_text() -> String {
    let s = status().lock().unwrap().clone();
    if !s.active {
        return "not browsing (sender-side only)\n".to_owned();
    }
    let mut out = String::new();
    out.push_str(&format!(
        "group: {}\n",
        if s.group.is_empty() {
            "(default)"
        } else {
            s.group.as_str()
        }
    ));
    out.push_str(&format!(
        "mdns: {} (count={}){}\n",
        if s.mdns_ok { "ok" } else { "unavailable" },
        s.mdns_count,
        s.mdns_error
            .as_deref()
            .map(|e| format!(" error={e}"))
            .unwrap_or_default()
    ));
    out.push_str(&format!(
        "broadcast: {} (count={}){}\n",
        if s.bcast_ok { "ok" } else { "unavailable" },
        s.bcast_count,
        s.bcast_error
            .as_deref()
            .map(|e| format!(" error={e}"))
            .unwrap_or_default()
    ));
    if let Some(ms) = s.last_probe_ms {
        out.push_str(&format!("last broadcast probe: {} ms ago\n", ms));
    }
    out
}

pub(crate) struct DiscoveryCore {
    mdns: MdnsDiscovery,
    stop: AtomicBool,
    /// Group fingerprint being browsed (`None` = 默认群组); endpoints of
    /// other groups are never shown (docs/protocol.md §0「群组」).
    gid: Option<[u8; hb_net::GID_LEN]>,
    /// Last announced endpoints keyed by mDNS instance (BTreeMap keeps the
    /// UI order stable across polls). A `Down` only marks the entry pending —
    /// see [`SEEN_GRACE`] for why it is not removed immediately.
    seen: Mutex<BTreeMap<String, SeenEntry>>,
    /// Broadcast-discovery results keyed by source IP. Entries carry a
    /// last-seen time and expire only after [BCAST_TTL] of silence — a probe's
    /// reply window is lossy (300 ms), so replacing the table wholesale made
    /// the list flap between "found" and "searching" every second (field
    /// report: group mode, list flickered and the send button was unclickable).
    bcast: Mutex<BTreeMap<IpAddr, (BroadcastEndpoint, Instant)>>,
    /// Last probe wall-clock (poll runs on a single pusher thread).
    last_probe: Mutex<Option<Instant>>,
    /// This machine's IPv4 addresses: endpoints on them are the local
    /// receiver and must not be offered to the local sender.
    local_ips: HashSet<IpAddr>,
}

impl DiscoveryCore {
    /// Open the mDNS daemon and start browsing. Fails only on daemon/browse
    /// setup errors; "no receiver found" is an empty snapshot, not an error.
    pub(crate) fn start(group: String) -> anyhow::Result<Arc<Self>> {
        let mdns = match MdnsDiscovery::new() {
            Ok(m) => m,
            Err(e) => {
                let e = anyhow::Error::new(e).context("start mDNS daemon");
                status().lock().unwrap().mdns_error = Some(e.to_string());
                return Err(e);
            }
        };
        Self::with_mdns(mdns, group)
    }

    /// Wrap an existing daemon and start browsing. `start` is the production
    /// entry point; this helper keeps the daemon construction separate.
    pub(crate) fn with_mdns(mdns: MdnsDiscovery, group: String) -> anyhow::Result<Arc<Self>> {
        if let Err(e) = mdns.browse() {
            let e = anyhow::Error::new(e).context("browse _harmonicbus._tcp");
            status().lock().unwrap().mdns_error = Some(e.to_string());
            return Err(e);
        }
        *status().lock().unwrap() = DiscoveryStatus {
            active: true,
            group: group.clone(),
            mdns_ok: true,
            ..DiscoveryStatus::default()
        };
        let local_ips: HashSet<IpAddr> = local_ipv4_interfaces()
            .into_iter()
            .map(|(ip, _)| ip)
            .collect();
        let gid = hb_net::optional_gid(&group);
        Ok(Arc::new(Self {
            mdns,
            stop: AtomicBool::new(false),
            gid,
            seen: Mutex::new(BTreeMap::new()),
            bcast: Mutex::new(BTreeMap::new()),
            last_probe: Mutex::new(None),
            local_ips,
        }))
    }

    /// Drain pending mDNS events and (rate-limited) run one broadcast probe.
    /// Returns whether the visible set changed (the pusher may use it to
    /// avoid redundant sends).
    pub(crate) fn poll(&self) -> bool {
        let mut changed = false;
        for ev in self.mdns.poll() {
            match ev {
                DiscoveryEvent::Up(ep) => {
                    let mut seen = self.seen.lock().unwrap();
                    match seen.get_mut(&ep.instance) {
                        // 已有条目：刷新端点并撤销挂起的下线（出现了就说明还活着）。
                        Some(entry) => {
                            let was_pending = entry.down_at.take().is_some();
                            if entry.ep != ep {
                                entry.ep = ep;
                                changed = true;
                            }
                            changed |= was_pending;
                        }
                        None => {
                            seen.insert(ep.instance.clone(), SeenEntry { ep, down_at: None });
                            changed = true;
                        }
                    }
                }
                DiscoveryEvent::Down { instance } => {
                    // 不立即删除：mdns-sd 在缓存 TTL 到期时也会发 Down，
                    // 而设备可能只是这一轮通告丢了。标记挂起，宽限期内没
                    // 再 Up 才真正移除（见 SEEN_GRACE）。
                    if let Some(entry) = self.seen.lock().unwrap().get_mut(&instance)
                        && entry.down_at.is_none()
                    {
                        entry.down_at = Some(Instant::now());
                        changed = true;
                    }
                }
            }
        }
        changed |= self.reap_expired_seen();
        changed |= self.poll_broadcast();
        changed
    }

    /// 丢弃挂起超过 [`SEEN_GRACE`] 的 mDNS 条目（真正下线的设备）。
    fn reap_expired_seen(&self) -> bool {
        let mut seen = self.seen.lock().unwrap();
        let before = seen.len();
        seen.retain(|_, entry| entry.down_at.is_none_or(|at| at.elapsed() < SEEN_GRACE));
        seen.len() != before
    }

    /// One broadcast probe, rate-limited to [`BCAST_PROBE_INTERVAL`]. The
    /// reply map is replaced wholesale; a probe socket failure keeps the
    /// previous results (transient network hiccups must not blank the list).
    /// The probe carries our group gid, so only same-group receivers answer.
    fn poll_broadcast(&self) -> bool {
        {
            let mut last = self.last_probe.lock().unwrap();
            if last.is_some_and(|t| t.elapsed() < BCAST_PROBE_INTERVAL) {
                return false;
            }
            *last = Some(Instant::now());
        }
        let target = SocketAddr::from(([255, 255, 255, 255], BROADCAST_PORT));
        // 在册设备的 IP：本轮除了广播，还会对它们逐一单播续命。
        // 手机/AP 会丢入站广播帧（单播扫描就是因为这个才存在），只靠广播时
        // 连续丢几轮就会超过 BCAST_TTL 被淘汰，列表于是"消失几秒又出现"。
        let known: Vec<SocketAddr> = self
            .bcast
            .lock()
            .unwrap()
            .keys()
            .map(|ip| SocketAddr::new(*ip, BROADCAST_PORT))
            .collect();
        // 一个接收端都没发现时改用全量单播扫描；一旦有在册设备，就用
        // "广播 + 定向单播"维持，避免持续 254 包/秒。
        let have_any =
            !self.bcast.lock().unwrap().is_empty() || !self.seen.lock().unwrap().is_empty();
        let probed = if have_any {
            probe_with_unicast(target, BCAST_PROBE_WINDOW, self.gid, &known)
        } else {
            probe_sweep(target, BCAST_PROBE_WINDOW, self.gid)
        };
        match probed {
            Ok(endpoints) => {
                let count = endpoints.len();
                let now = Instant::now();
                let mut bcast = self.bcast.lock().unwrap();
                {
                    let mut st = status().lock().unwrap();
                    st.bcast_ok = true;
                    st.bcast_error = None;
                    st.bcast_count = count;
                    st.last_probe_ms = Some(0);
                }
                // 合并而非替换：本轮应答的刷新时间戳，未应答的在 TTL 内保留。
                // 这样单次丢应答不会让列表闪空（群组模式下广播是唯一通道，
                // 每轮都可能漏掉一个应答）。
                let mut changed = false;
                for ep in endpoints {
                    let ip = ep.ctrl_addr.ip();
                    match bcast.get(&ip) {
                        Some((old, _)) if *old == ep => {}
                        _ => changed = true,
                    }
                    bcast.insert(ip, (ep, now));
                }
                let before = bcast.len();
                bcast.retain(|_, (_, seen)| now.duration_since(*seen) < BCAST_TTL);
                changed |= bcast.len() != before;
                changed
            }
            Err(e) => {
                let mut st = status().lock().unwrap();
                st.bcast_ok = false;
                st.bcast_error = Some(e.to_string());
                st.bcast_count = 0;
                false
            }
        }
    }

    /// Current receivers: broadcast entries overlaid by mDNS (mDNS wins per
    /// control address), other groups filtered out, local-machine endpoints
    /// filtered out, sorted by display name then address for a stable UI.
    pub(crate) fn snapshot(&self) -> Vec<ReceiverEndpoint> {
        let bcast = self.bcast.lock().unwrap();
        let seen = self.seen.lock().unwrap();
        {
            let mut st = status().lock().unwrap();
            st.mdns_count = seen.len();
        }
        merge_snapshots(&bcast, &seen, &self.local_ips, self.gid)
    }

    /// The group this browse session is filtered to, as a gid (`None` =
    /// 默认群组). Exposed for tests asserting the filter the pusher uses.
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn gid(&self) -> Option<[u8; hb_net::GID_LEN]> {
        self.gid
    }

    pub(crate) fn is_stopped(&self) -> bool {
        self.stop.load(Ordering::SeqCst)
    }

    /// Idempotent: stop browsing and wake any pusher on its next tick.
    pub(crate) fn stop(&self) {
        if self.stop.swap(true, Ordering::SeqCst) {
            return;
        }
        let _ = self.mdns.stop_browse();
        status().lock().unwrap().active = false;
    }
}

impl Drop for DiscoveryCore {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Pure merge (unit tested): broadcast endpoints become `bcast-<ip>` pseudo
/// instances; an mDNS endpoint with the same control address replaces them;
/// endpoints hosted on a local interface are dropped; endpoints of another
/// group are dropped (`want` = the browsed group, `None` = 默认群组).
fn merge_snapshots(
    bcast: &BTreeMap<IpAddr, (BroadcastEndpoint, Instant)>,
    seen: &BTreeMap<String, SeenEntry>,
    local_ips: &HashSet<IpAddr>,
    want: Option<[u8; hb_net::GID_LEN]>,
) -> Vec<ReceiverEndpoint> {
    let mut by_addr: HashMap<SocketAddr, ReceiverEndpoint> = HashMap::new();
    // Broadcast replies are already group-filtered by `probe`, but the same
    // filter is applied here so a stale map cannot leak another group while
    // the UI is switching groups.
    for (ip, (e, _)) in bcast {
        if local_ips.contains(ip) {
            continue;
        }
        by_addr.insert(
            e.ctrl_addr,
            ReceiverEndpoint {
                instance: format!("bcast-{ip}"),
                name: e.name.clone(),
                addr: e.ctrl_addr,
                gid: want,
            },
        );
    }
    for entry in seen.values() {
        let ep = &entry.ep;
        if local_ips.contains(&ep.addr.ip()) || ep.gid != want {
            continue;
        }
        by_addr.insert(ep.addr, ep.clone());
    }
    let mut out: Vec<ReceiverEndpoint> = by_addr.into_values().collect();
    out.sort_by(|a, b| a.name.cmp(&b.name).then(a.addr.cmp(&b.addr)));
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::IpAddr;

    /// 把一个端点包成「在册且未挂起下线」的 [`SeenEntry`]。
    fn seened(ep: ReceiverEndpoint) -> SeenEntry {
        SeenEntry { ep, down_at: None }
    }

    fn mdns(instance: &str, name: &str, ip: [u8; 4]) -> ReceiverEndpoint {
        mdns_in_group(instance, name, ip, None)
    }

    fn mdns_in_group(
        instance: &str,
        name: &str,
        ip: [u8; 4],
        group: Option<&str>,
    ) -> ReceiverEndpoint {
        ReceiverEndpoint {
            instance: instance.to_owned(),
            addr: SocketAddr::from((ip, 46000)),
            name: name.to_owned(),
            gid: group.and_then(hb_net::optional_gid),
        }
    }

    #[test]
    fn merge_prefers_mdns_names_for_the_same_address() {
        let ip: IpAddr = IpAddr::from([192, 168, 5, 14]);
        let mut bcast = BTreeMap::new();
        bcast.insert(
            ip,
            (
                BroadcastEndpoint {
                    name: "broadcast 名".into(),
                    ctrl_addr: SocketAddr::from(([192, 168, 5, 14], 46000)),
                },
                Instant::now(),
            ),
        );
        let mut seen = BTreeMap::new();
        seen.insert(
            "desk".to_owned(),
            seened(mdns("desk", "mDNS 名", [192, 168, 5, 14])),
        );

        let out = merge_snapshots(&bcast, &seen, &HashSet::new(), None);
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].name, "mDNS 名");
        assert_eq!(out[0].instance, "desk");
    }

    #[test]
    fn merge_keeps_broadcast_only_receivers_and_sorts_by_name() {
        let mut bcast = BTreeMap::new();
        bcast.insert(
            IpAddr::from([192, 168, 5, 20]),
            (
                BroadcastEndpoint {
                    name: "书房接收端".into(),
                    ctrl_addr: SocketAddr::from(([192, 168, 5, 20], 46000)),
                },
                Instant::now(),
            ),
        );
        bcast.insert(
            IpAddr::from([192, 168, 5, 21]),
            (
                BroadcastEndpoint {
                    name: "客厅接收端".into(),
                    ctrl_addr: SocketAddr::from(([192, 168, 5, 21], 46000)),
                },
                Instant::now(),
            ),
        );
        let mut seen = BTreeMap::new();
        seen.insert(
            "phone".to_owned(),
            seened(mdns("phone", "安卓接收端", [192, 168, 5, 30])),
        );

        let out = merge_snapshots(&bcast, &seen, &HashSet::new(), None);
        // Sort is by Unicode code point: 书(U+4E66) < 安(U+5B89) < 客(U+5BA2).
        let names: Vec<&str> = out.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, ["书房接收端", "安卓接收端", "客厅接收端"]);
        // Broadcast-only receivers carry a stable pseudo instance for selection.
        assert!(out.iter().any(|e| e.instance == "bcast-192.168.5.20"));
    }

    #[test]
    fn merge_filters_the_local_receiver() {
        let mut bcast = BTreeMap::new();
        bcast.insert(
            IpAddr::from([192, 168, 5, 14]),
            (
                BroadcastEndpoint {
                    name: "本机".into(),
                    ctrl_addr: SocketAddr::from(([192, 168, 5, 14], 46000)),
                },
                Instant::now(),
            ),
        );
        let mut seen = BTreeMap::new();
        seen.insert(
            "self".to_owned(),
            seened(mdns("self", "本机", [192, 168, 5, 14])),
        );
        seen.insert(
            "peer".to_owned(),
            seened(mdns("peer", "另一台", [192, 168, 5, 30])),
        );

        let local: HashSet<IpAddr> = [IpAddr::from([192, 168, 5, 14])].into_iter().collect();
        let out = merge_snapshots(&bcast, &seen, &local, None);
        let names: Vec<&str> = out.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, ["另一台"]);
    }

    /// 列表抖动回归（2026-10-28 现场）：群组模式下 mDNS 常被 AP 过滤，只剩
    /// 广播通道；单次探测窗口（300ms）漏掉应答时，旧实现整表替换会让列表
    /// 每秒在"有一台"与"搜索中"之间闪烁，发送按钮永远点不了。加入 TTL 后，
    /// 单轮漏答必须不影响可见列表，连续 TTL 内不应答才移除。
    #[test]
    fn lost_probe_round_does_not_blank_the_list() {
        let ip: IpAddr = IpAddr::from([192, 168, 5, 14]);
        let ep = BroadcastEndpoint {
            name: "接收端".into(),
            ctrl_addr: SocketAddr::from(([192, 168, 5, 14], 46000)),
        };
        let seen = BTreeMap::new();
        let local = HashSet::new();
        let now = Instant::now();

        let mut bcast: BTreeMap<IpAddr, (BroadcastEndpoint, Instant)> = BTreeMap::new();
        bcast.insert(ip, (ep.clone(), now));
        assert_eq!(
            merge_snapshots(&bcast, &seen, &local, None).len(),
            1,
            "有应答时应可见"
        );

        // 模拟"本轮没有任何应答"：poll 只做 retain，不做替换。
        let mut after_miss = bcast.clone();
        after_miss.retain(|_, (_, seen_at)| now.duration_since(*seen_at) < BCAST_TTL);
        assert_eq!(
            merge_snapshots(&after_miss, &seen, &local, None).len(),
            1,
            "漏答一轮不得让列表变空（正是现场闪烁的成因）"
        );

        // 超过 TTL 才淘汰。
        let mut after_ttl: BTreeMap<IpAddr, (BroadcastEndpoint, Instant)> = BTreeMap::new();
        after_ttl.insert(ip, (ep, now - BCAST_TTL - Duration::from_millis(1)));
        let later = Instant::now();
        after_ttl.retain(|_, (_, seen_at)| later.duration_since(*seen_at) < BCAST_TTL);
        assert!(after_ttl.is_empty(), "超过 TTL 的接收端应被淘汰");
    }

    /// 群组隔离（docs/protocol.md §0「群组」）：浏览某群组时，其他群组的
    /// mDNS 实例一律不出现；默认群组浏览看不到命名群组接收端，反之亦然。
    #[test]
    fn merge_shows_only_the_browsed_group() {
        let mut seen = BTreeMap::new();
        seen.insert(
            "default".to_owned(),
            seened(mdns("default", "默认接收端", [10, 0, 0, 1])),
        );
        seen.insert(
            "living".to_owned(),
            seened(mdns_in_group(
                "living",
                "客厅接收端",
                [10, 0, 0, 2],
                Some("客厅"),
            )),
        );
        seen.insert(
            "study".to_owned(),
            seened(mdns_in_group(
                "study",
                "书房接收端",
                [10, 0, 0, 3],
                Some("书房"),
            )),
        );

        // 浏览客厅组：只看到客厅接收端。
        let living_gid = hb_net::optional_gid("客厅");
        let out = merge_snapshots(&BTreeMap::new(), &seen, &HashSet::new(), living_gid);
        assert_eq!(
            out.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
            ["客厅接收端"]
        );

        // 浏览默认群组：只看到默认接收端。
        let out = merge_snapshots(&BTreeMap::new(), &seen, &HashSet::new(), None);
        assert_eq!(
            out.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
            ["默认接收端"]
        );
    }

    /// 浏览会话的群组指纹：空群组名 → None（默认群组），命名群组 → 指纹。
    /// 这个指纹同时用于 mDNS 过滤与 UDP 广播探测，两者必须一致。
    #[test]
    fn core_gid_follows_the_group_name() {
        let mdns = MdnsDiscovery::new().unwrap();
        let core = DiscoveryCore::with_mdns(mdns, String::new()).unwrap();
        assert_eq!(core.gid(), None);
        core.stop();
        drop(core);

        let mdns = MdnsDiscovery::new().unwrap();
        let core = DiscoveryCore::with_mdns(mdns, "客厅".to_owned()).unwrap();
        assert_eq!(core.gid(), hb_net::optional_gid("客厅"));
        core.stop();
    }

    /// 列表抖动回归（现场：设备每几秒消失又出现）。
    ///
    /// `mdns-sd` 在缓存 TTL 到期时会为**仍然在线**的设备发 `ServiceRemoved`
    /// （通告被 AP 过滤、手机休眠丢包都会触发）。旧实现收到 Down 立刻删除，
    /// 快照随即变空 → 界面闪成「正在搜索接收端…」，下一轮查询解析回来又出现。
    ///
    /// 现在 Down 只挂起：宽限期内照常显示，收到新的 Up 就撤销；只有超时才真正
    /// 移除。这里直接验证「挂起 → 仍可见 → 撤销」与「挂起 → 超时 → 移除」。
    #[test]
    fn mdns_down_is_pending_and_does_not_blank_the_list() {
        let ep = mdns("phone", "X200Pro", [192, 168, 5, 16]);
        let mut seen: BTreeMap<String, SeenEntry> = BTreeMap::new();
        seen.insert(ep.instance.clone(), seened(ep.clone()));
        let empty_bcast = BTreeMap::new();
        let local = HashSet::new();

        // 在线：可见。
        assert_eq!(
            merge_snapshots(&empty_bcast, &seen, &local, None).len(),
            1,
            "在线设备必须可见"
        );

        // 收到一次 Down：只标记挂起，宽限期内仍然可见（关键回归点）。
        seen.get_mut("phone").unwrap().down_at = Some(Instant::now());
        assert_eq!(
            merge_snapshots(&empty_bcast, &seen, &local, None).len(),
            1,
            "单次 Down 不得让设备从列表消失（正是现场闪烁的成因）"
        );

        // 宽限期内又收到 Up：撤销挂起。
        seen.get_mut("phone").unwrap().down_at = None;
        assert_eq!(
            merge_snapshots(&empty_bcast, &seen, &local, None).len(),
            1,
            "重新宣告后应继续可见"
        );

        // 挂起超过 SEEN_GRACE：真正移除（设备确实下线时仍会消失）。
        seen.get_mut("phone").unwrap().down_at =
            Some(Instant::now() - SEEN_GRACE - Duration::from_millis(1));
        seen.retain(|_, e| e.down_at.is_none_or(|at| at.elapsed() < SEEN_GRACE));
        assert_eq!(
            merge_snapshots(&empty_bcast, &seen, &local, None).len(),
            0,
            "超过宽限期必须移除，不能永久占位"
        );
    }
}
