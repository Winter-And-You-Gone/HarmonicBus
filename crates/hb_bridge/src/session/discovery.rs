//! Sender-side discovery core (docs/protocol.md §0.1).
//!
//! # One channel only
//!
//! Discovery is **UDP broadcast + directed unicast** to receivers that are
//! already known ([`probe_with_unicast`]), plus a full unicast sweep when
//! nothing is known ([`probe_sweep`]). mDNS was removed on 2026-11-01: on the
//! target networks the multicast path never resolved a single receiver (APs
//! filter 224.0.0.251), so it only cost a daemon thread and port 5353 while
//! contributing zero devices. Broadcast is what actually works there — it is
//! flooded like ARP instead of snooped like multicast.
//!
//! # Why entries linger after a receiver goes quiet
//!
//! Broadcast replies are lossy: a phone in doze, or an AP dropping inbound
//! frames, misses rounds. Removing an entry on the first unanswered probe made
//! the list vanish and come back every few seconds (field reports in group
//! mode, where broadcast is the only channel). Two windows fix that:
//!
//! * [`STALE_AFTER`] — an entry that has not answered for this long is still
//!   listed but reported as `stale`, so the UI can grey it out instead of
//!   dropping it. Honest state, stable layout.
//! * [`BCAST_TTL`] — an entry is only forgotten after this much silence, so a
//!   device that really left still disappears, just not instantly.
//!
//! The UI drops a stale entry the moment the user tries to connect to it and
//! the control channel fails (`SenderSession`), so a stale row cannot trap the
//! user in a dead selection.
//!
//! # Diagnostics
//!
//! A process-wide [`status_text`] snapshot backs the settings-page panel, so a
//! field report of "discovery is empty" says whether the probe runs, how many
//! receivers answered, and when the last probe happened.

use std::collections::{BTreeMap, HashSet};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use hb_net::{
    BROADCAST_PORT, BroadcastEndpoint, ReceiverEndpoint, local_ipv4_interfaces, probe_sweep,
    probe_with_unicast,
};

/// Poller round period while browsing. With probing confined to the
/// background poller (v1.22.0) this *is* the probe cadence: a receiver that
/// answers broadcast shows up within one round, so the period is the
/// lower bound on "new device appears".
const BCAST_PROBE_INTERVAL: Duration = Duration::from_millis(500);
/// Minimum gap between full sweeps (254 unicast datagrams per /24, plus the
/// broadcast). The sweep is the empty-list fallback; pacing it slower than the
/// normal round keeps an idle sender from blasting half a subnet twice a second.
const SWEEP_MIN_INTERVAL: Duration = Duration::from_secs(1);
/// Reply-collection window of one probe.
const BCAST_PROBE_WINDOW: Duration = Duration::from_millis(300);

/// 后台轮询线程的睡眠粒度（总间隔 = 10 × 本值 = 500 ms）。
const POLL_TICK: Duration = Duration::from_millis(50);

/// Silence after which a listed receiver is reported as `stale`.
///
/// Four probe rounds: long enough that one or two lost replies do not grey a
/// healthy device, short enough that a user notices "this one is probably
/// gone" before trying to connect to it.
const STALE_AFTER: Duration = Duration::from_secs(4);

/// Silence after which a receiver is dropped from the list entirely.
///
/// Deliberately long (AudioRelay's proven behaviour is to never expire at all;
/// we trade a little staleness for a list that does not jump). A device that
/// really left still goes away within a minute, and a stale row is visually
/// distinct and self-healing on the next successful reply.
const BCAST_TTL: Duration = Duration::from_secs(45);

/// One entry as the UI sees it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct SnapshotEntry {
    /// The receiver itself (address, display name, group).
    pub ep: ReceiverEndpoint,
    /// No reply for [`STALE_AFTER`]: probably gone, still shown greyed out.
    pub stale: bool,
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
    /// Last probe succeeded (socket setup ok).
    pub bcast_ok: bool,
    /// Socket-level error of the last probe, if it failed.
    pub bcast_error: Option<String>,
    /// Receivers that answered the last probe.
    pub bcast_count: usize,
    /// Receivers currently listed.
    pub listed: usize,
    /// Receivers currently listed as stale.
    pub stale: usize,
    /// Milliseconds since the last probe attempt.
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
    out.push_str("channel: udp broadcast (mDNS removed)\n");
    out.push_str(&format!(
        "broadcast: {} (answered={}, listed={}, stale={}){}\n",
        if s.bcast_ok { "ok" } else { "unavailable" },
        s.bcast_count,
        s.listed,
        s.stale,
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
    stop: AtomicBool,
    /// Group fingerprint being browsed (`None` = 默认群组); endpoints of
    /// other groups are never shown (docs/protocol.md §0「群组」).
    gid: Option<[u8; hb_net::GID_LEN]>,
    /// Discovery results keyed by source IP. Each entry carries the last time
    /// it answered; see the module docs for the stale/expiry windows.
    bcast: Mutex<BTreeMap<IpAddr, (BroadcastEndpoint, Instant)>>,
    /// Last probe wall-clock (feeds the diagnostics panel only; pacing lives
    /// in the poller loop).
    last_probe: Mutex<Option<Instant>>,
    /// Last full sweep wall-clock (pacing gate for the 254-packet scan).
    last_sweep: Mutex<Option<Instant>>,
}

impl DiscoveryCore {
    /// Begin browsing for `group`'s receivers (`""` = 默认群组).
    ///
    /// Infallible: the probe socket is opened per poll, and a failure there is
    /// reported through [`status_text`] instead of failing the session — a
    /// sender that cannot probe can still be pointed at a typed address.
    pub(crate) fn start(group: String) -> anyhow::Result<Arc<Self>> {
        *status().lock().unwrap() = DiscoveryStatus {
            active: true,
            group: group.clone(),
            ..DiscoveryStatus::default()
        };
        let gid = hb_net::optional_gid(&group);
        let core = Arc::new(Self {
            stop: AtomicBool::new(false),
            gid,
            bcast: Mutex::new(BTreeMap::new()),
            last_probe: Mutex::new(None),
            last_sweep: Mutex::new(None),
        });
        Self::spawn_poller(&core);
        Ok(core)
    }

    /// 启动后台轮询线程：每 [`BCAST_PROBE_INTERVAL`] 一轮 `poll()`。
    ///
    /// 探测一轮要等满 [`BCAST_PROBE_WINDOW`]（300 ms）——`probe_with_unicast`
    /// 收到应答后仍会继续等到截止时间。这个等待曾在 **UI 线程**上发生
    /// （v1.22.0 之前每次 `hb_discovery_snapshot` 都调 `poll()`），界面每秒
    /// 卡 300 ms，切页更是直接卡上几秒。
    ///
    /// 现在探测在后台跑，`snapshot()` 只读缓存，一直是 O(n)。探测节奏只由
    /// 本循环控制，`poll()` 内部不再限速：旧实现里 1 s 限速器与循环睡眠
    /// 叠加，把实际探测周期拉长到 ~1.3 s（300 ms 窗 + 500 ms 睡 + 限速罚等）。
    fn spawn_poller(core: &Arc<Self>) {
        let weak = Arc::downgrade(core);
        std::thread::Builder::new()
            .name("hb-discovery".to_owned())
            .spawn(move || {
                let ticks = (BCAST_PROBE_INTERVAL.as_millis() / POLL_TICK.as_millis()) as u32;
                while let Some(core) = weak.upgrade() {
                    if core.is_stopped() {
                        break;
                    }
                    core.poll();
                    // 分段睡：停止时能尽快退出，不用等整个间隔。
                    for _ in 0..ticks {
                        if core.is_stopped() {
                            return;
                        }
                        std::thread::sleep(POLL_TICK);
                    }
                }
            })
            .ok();
    }

    /// Run one (rate-limited) probe and refresh staleness. Returns whether the
    /// visible set changed.
    pub(crate) fn poll(&self) -> bool {
        let changed = self.poll_broadcast();
        self.refresh_status();
        changed
    }

    /// One probe round. Pacing lives in the poller loop (one round per
    /// [`BCAST_PROBE_INTERVAL`]); the only internal gate is the full-sweep one.
    ///
    /// Known receivers get a directed unicast in addition to the broadcast:
    /// that path is unaffected by the filtering that drops inbound broadcast
    /// frames, so an already-discovered device keeps refreshing even when
    /// every broadcast round is lost. A socket failure keeps the previous
    /// results (transient network hiccups must not blank the list).
    fn poll_broadcast(&self) -> bool {
        let have_any = !self.bcast.lock().unwrap().is_empty();
        // 空列表才全扫（docs/protocol.md §0.1），且限速到 [`SWEEP_MIN_INTERVAL`]：
        // 254 包/轮，不跟随 500 ms 的常规节奏。
        if !have_any && !self.sweep_gate_open() {
            return false;
        }
        *self.last_probe.lock().unwrap() = Some(Instant::now());
        let target = SocketAddr::from(([255, 255, 255, 255], BROADCAST_PORT));
        let known: Vec<SocketAddr> = self
            .bcast
            .lock()
            .unwrap()
            .keys()
            .map(|ip| SocketAddr::new(*ip, BROADCAST_PORT))
            .collect();
        let probed = if have_any {
            probe_with_unicast(target, BCAST_PROBE_WINDOW, self.gid, &known)
        } else {
            // 一台都没有时才做 254 包全量扫描：部分手机过滤入站广播，
            // 只应答指向自己的单播。
            probe_sweep(target, BCAST_PROBE_WINDOW, self.gid)
        };
        match probed {
            Ok(endpoints) => {
                let answered = endpoints.len();
                let now = Instant::now();
                let mut bcast = self.bcast.lock().unwrap();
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
                {
                    let mut st = status().lock().unwrap();
                    st.bcast_ok = true;
                    st.bcast_error = None;
                    st.bcast_count = answered;
                    st.last_probe_ms = Some(0);
                }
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

    /// Sweep pacing gate: at most one full sweep per [`SWEEP_MIN_INTERVAL`].
    /// Returns whether the caller may sweep now (recording the timestamp).
    fn sweep_gate_open(&self) -> bool {
        let mut last = self.last_sweep.lock().unwrap();
        if !sweep_due(*last, Instant::now()) {
            return false;
        }
        *last = Some(Instant::now());
        true
    }

    /// Publish listed/stale counts for the diagnostics panel.
    fn refresh_status(&self) {
        let now = Instant::now();
        let bcast = self.bcast.lock().unwrap();
        let listed = bcast
            .values()
            .filter(|(_, seen)| now.duration_since(*seen) < BCAST_TTL)
            .count();
        let stale = bcast
            .values()
            .filter(|(_, seen)| now.duration_since(*seen) >= STALE_AFTER)
            .count();
        let mut st = status().lock().unwrap();
        st.listed = listed;
        st.stale = stale;
    }

    /// Current receivers: group-filtered, local-machine filtered, sorted by
    /// display name then address for a stable UI order.
    ///
    /// 本机 IP 每次 snapshot 现取（与 ReceiverCore::senders 同口径）：只在
    /// start 时快照的话，浏览页长开期间换 Wi-Fi/连 VPN 后，新地址不在过滤集
    /// 里，本机会出现在自己的可连接列表里。
    pub(crate) fn snapshot(&self) -> Vec<SnapshotEntry> {
        let local_ips: HashSet<IpAddr> = local_ipv4_interfaces()
            .into_iter()
            .map(|(ip, _)| ip)
            .collect();
        merge_snapshot(&self.bcast.lock().unwrap(), &local_ips, self.gid, |ip| {
            format!("bcast-{ip}")
        })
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
        status().lock().unwrap().active = false;
    }
}

impl Drop for DiscoveryCore {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Pure decision behind [`DiscoveryCore::sweep_gate_open`] (no clock reads, so
/// the pacing rule is unit-testable): a sweep is due on the first round and
/// then at most once per [`SWEEP_MIN_INTERVAL`].
fn sweep_due(last_sweep: Option<Instant>, now: Instant) -> bool {
    last_sweep.is_none_or(|t| now.duration_since(t) >= SWEEP_MIN_INTERVAL)
}

/// Pure merge (unit tested): one entry per control address, still-expired
/// entries dropped, receivers hosted on a local interface dropped, other
/// groups dropped (`want` = the browsed group, `None` = 默认群组), staleness
/// computed from the last answer, sorted for a stable UI.
fn merge_snapshot<F>(
    bcast: &BTreeMap<IpAddr, (BroadcastEndpoint, Instant)>,
    local_ips: &HashSet<IpAddr>,
    want: Option<[u8; hb_net::GID_LEN]>,
    instance_for: F,
) -> Vec<SnapshotEntry>
where
    F: Fn(IpAddr) -> String,
{
    let now = Instant::now();
    let mut out: Vec<SnapshotEntry> = bcast
        .iter()
        .filter(|(ip, (_, seen))| {
            // Replies are already group-filtered by `probe`; the local filter
            // keeps the local receiver out of the local sender's list, and the
            // TTL keeps a departed device from lingering forever.
            !local_ips.contains(*ip) && now.duration_since(*seen) < BCAST_TTL
        })
        .map(|(ip, (e, seen))| SnapshotEntry {
            ep: ReceiverEndpoint {
                instance: instance_for(*ip),
                name: e.name.clone(),
                addr: e.ctrl_addr,
                gid: want,
            },
            stale: now.duration_since(*seen) >= STALE_AFTER,
        })
        .collect();
    out.sort_by(|a, b| a.ep.name.cmp(&b.ep.name).then(a.ep.addr.cmp(&b.ep.addr)));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ep(name: &str, ip: [u8; 4]) -> BroadcastEndpoint {
        BroadcastEndpoint {
            name: name.into(),
            ctrl_addr: SocketAddr::from((ip, 46000)),
        }
    }

    fn map(
        entries: &[([u8; 4], &str, Duration)],
    ) -> BTreeMap<IpAddr, (BroadcastEndpoint, Instant)> {
        let now = Instant::now();
        entries
            .iter()
            .map(|(ip, name, age)| (IpAddr::from(*ip), (ep(name, *ip), now - *age)))
            .collect()
    }

    fn snap(
        m: &BTreeMap<IpAddr, (BroadcastEndpoint, Instant)>,
        local: &HashSet<IpAddr>,
        want: Option<[u8; hb_net::GID_LEN]>,
    ) -> Vec<SnapshotEntry> {
        merge_snapshot(m, local, want, |ip| format!("bcast-{ip}"))
    }

    #[test]
    fn lists_receivers_sorted_by_name() {
        let m = map(&[
            ([192, 168, 5, 21], "客厅接收端", Duration::ZERO),
            ([192, 168, 5, 20], "书房接收端", Duration::ZERO),
        ]);
        let out = snap(&m, &HashSet::new(), None);
        // 按 Unicode 码点排序：书(U+4E66) < 客(U+5BA2)。
        assert_eq!(
            out.iter().map(|e| e.ep.name.as_str()).collect::<Vec<_>>(),
            ["书房接收端", "客厅接收端"]
        );
        assert!(out.iter().all(|e| !e.stale));
        assert_eq!(out[0].ep.instance, "bcast-192.168.5.20");
    }

    #[test]
    fn local_receiver_is_filtered_out() {
        let m = map(&[
            ([192, 168, 5, 14], "本机", Duration::ZERO),
            ([192, 168, 5, 30], "另一台", Duration::ZERO),
        ]);
        let local: HashSet<IpAddr> = [IpAddr::from([192, 168, 5, 14])].into_iter().collect();
        let out = snap(&m, &local, None);
        assert_eq!(
            out.iter().map(|e| e.ep.name.as_str()).collect::<Vec<_>>(),
            ["另一台"]
        );
    }

    /// 方案 C 的核心（现场：设备一直在，列表每隔几秒消失又出现）。
    ///
    /// 一次或几次丢应答不得让设备从列表消失——它只是变成 stale（界面灰显），
    /// 持续到 BCAST_TTL 才真正移除。这样布局不跳、状态诚实。
    #[test]
    fn lost_replies_grey_the_entry_instead_of_removing_it() {
        let fresh = map(&[([192, 168, 5, 16], "X200Pro", Duration::ZERO)]);
        let out = snap(&fresh, &HashSet::new(), None);
        assert_eq!(out.len(), 1);
        assert!(!out[0].stale, "刚应答过的不该是 stale");

        // 丢了几轮：仍在列表里，但标记为 stale。
        let missing = map(&[(
            [192, 168, 5, 16],
            "X200Pro",
            STALE_AFTER + Duration::from_millis(1),
        )]);
        let out = snap(&missing, &HashSet::new(), None);
        assert_eq!(out.len(), 1, "丢应答不得让设备从列表消失（正是闪烁的成因）");
        assert!(out[0].stale, "超过 STALE_AFTER 应标记为可能已离线");

        // 真的走了：超过 TTL 才移除。
        let gone = map(&[(
            [192, 168, 5, 16],
            "X200Pro",
            BCAST_TTL + Duration::from_millis(1),
        )]);
        assert!(
            snap(&gone, &HashSet::new(), None).is_empty(),
            "超过 TTL 必须移除，不能永久占位"
        );
    }

    #[test]
    fn stale_threshold_is_shorter_than_expiry() {
        // 这两个窗口的关系是设计约束：先灰显、后移除。
        assert!(STALE_AFTER < BCAST_TTL);
        // 灰显窗口至少要覆盖几轮探测（按最慢的轮次——全扫——计算），避免
        // 健康设备被误判。
        assert!(STALE_AFTER >= BCAST_PROBE_INTERVAL * 3);
        assert!(STALE_AFTER >= SWEEP_MIN_INTERVAL * 3);
        // 应答窗必须装进一轮周期，否则轮次被拉长、节奏失去意义。
        assert!(BCAST_PROBE_INTERVAL >= BCAST_PROBE_WINDOW);
    }

    /// 全扫限速（无时钟读数的纯逻辑）：第一轮立即扫，之后每个
    /// [`SWEEP_MIN_INTERVAL`] 至多一轮。
    #[test]
    fn sweep_is_paced_but_immediate_on_the_first_round() {
        let t0 = Instant::now();
        assert!(sweep_due(None, t0), "空列表的第一轮必须立即全扫");
        assert!(
            !sweep_due(Some(t0), t0 + SWEEP_MIN_INTERVAL - Duration::from_millis(1)),
            "间隔内的第二轮必须被限速挡住"
        );
        assert!(sweep_due(Some(t0), t0 + SWEEP_MIN_INTERVAL), "到期后放行");
    }

    /// 群组隔离（docs/protocol.md §0「群组」）：探测本身就按 gid 过滤，快照再
    /// 打上同一个指纹，界面上只可能出现被浏览群组的设备。
    #[test]
    fn snapshot_carries_the_browsed_group_only() {
        let m = map(&[([10, 0, 0, 2], "客厅接收端", Duration::ZERO)]);
        let living = hb_net::optional_gid("客厅");
        let out = snap(&m, &HashSet::new(), living);
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].ep.gid, living);
    }

    #[test]
    fn core_gid_follows_the_group_name() {
        let core = DiscoveryCore::start(String::new()).unwrap();
        assert_eq!(core.gid(), None);
        core.stop();
        drop(core);

        let core = DiscoveryCore::start("客厅".to_owned()).unwrap();
        assert_eq!(core.gid(), hb_net::optional_gid("客厅"));
        core.stop();
    }

    #[test]
    fn stopping_is_idempotent_and_publishes_inactive() {
        let core = DiscoveryCore::start(String::new()).unwrap();
        core.stop();
        core.stop();
        assert!(core.is_stopped());
        assert!(!status().lock().unwrap().active);
        assert!(status_text().contains("not browsing"));
    }
}
