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
    local_ipv4_interfaces, probe,
};

/// How often the sender re-probes via broadcast while browsing.
const BCAST_PROBE_INTERVAL: Duration = Duration::from_secs(1);
/// Reply-collection window of one probe.
const BCAST_PROBE_WINDOW: Duration = Duration::from_millis(300);

/// Process-wide discovery health for the diagnostics panel (one browsing
/// session at a time — the UI owns it).
#[derive(Default, Clone)]
pub(crate) struct DiscoveryStatus {
    /// A browsing session exists (sender side). A receiver-only process has
    /// none — the diagnostics panel then says "not browsing" instead of the
    /// misleading "unavailable".
    pub active: bool,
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
    /// Last announced endpoints keyed by mDNS instance (BTreeMap keeps the
    /// UI order stable across polls).
    seen: Mutex<BTreeMap<String, ReceiverEndpoint>>,
    /// Broadcast-discovery results keyed by source IP; replaced on every
    /// probe so stale receivers expire naturally.
    bcast: Mutex<BTreeMap<IpAddr, BroadcastEndpoint>>,
    /// Last probe wall-clock (poll runs on a single pusher thread).
    last_probe: Mutex<Option<Instant>>,
    /// This machine's IPv4 addresses: endpoints on them are the local
    /// receiver and must not be offered to the local sender.
    local_ips: HashSet<IpAddr>,
}

impl DiscoveryCore {
    /// Open the mDNS daemon and start browsing. Fails only on daemon/browse
    /// setup errors; "no receiver found" is an empty snapshot, not an error.
    pub(crate) fn start() -> anyhow::Result<Arc<Self>> {
        let mdns = match MdnsDiscovery::new() {
            Ok(m) => m,
            Err(e) => {
                let e = anyhow::Error::new(e).context("start mDNS daemon");
                status().lock().unwrap().mdns_error = Some(e.to_string());
                return Err(e);
            }
        };
        Self::with_mdns(mdns)
    }

    /// Wrap an existing daemon and start browsing. `start` is the production
    /// entry point; this helper keeps the daemon construction separate.
    pub(crate) fn with_mdns(mdns: MdnsDiscovery) -> anyhow::Result<Arc<Self>> {
        if let Err(e) = mdns.browse() {
            let e = anyhow::Error::new(e).context("browse _harmonicbus._tcp");
            status().lock().unwrap().mdns_error = Some(e.to_string());
            return Err(e);
        }
        *status().lock().unwrap() = DiscoveryStatus {
            active: true,
            mdns_ok: true,
            ..DiscoveryStatus::default()
        };
        let local_ips: HashSet<IpAddr> = local_ipv4_interfaces()
            .into_iter()
            .map(|(ip, _)| ip)
            .collect();
        Ok(Arc::new(Self {
            mdns,
            stop: AtomicBool::new(false),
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
                    changed |= self
                        .seen
                        .lock()
                        .unwrap()
                        .insert(ep.instance.clone(), ep)
                        .is_none();
                }
                DiscoveryEvent::Down { instance } => {
                    changed |= self.seen.lock().unwrap().remove(&instance).is_some();
                }
            }
        }
        changed |= self.poll_broadcast();
        changed
    }

    /// One broadcast probe, rate-limited to [`BCAST_PROBE_INTERVAL`]. The
    /// reply map is replaced wholesale; a probe socket failure keeps the
    /// previous results (transient network hiccups must not blank the list).
    fn poll_broadcast(&self) -> bool {
        {
            let mut last = self.last_probe.lock().unwrap();
            if last.is_some_and(|t| t.elapsed() < BCAST_PROBE_INTERVAL) {
                return false;
            }
            *last = Some(Instant::now());
        }
        let target = SocketAddr::from(([255, 255, 255, 255], BROADCAST_PORT));
        match probe(target, BCAST_PROBE_WINDOW) {
            Ok(endpoints) => {
                let count = endpoints.len();
                let mut bcast = self.bcast.lock().unwrap();
                {
                    let mut st = status().lock().unwrap();
                    st.bcast_ok = true;
                    st.bcast_error = None;
                    st.bcast_count = count;
                    st.last_probe_ms = Some(0);
                }
                if bcast.len() == endpoints.len()
                    && endpoints
                        .iter()
                        .all(|e| bcast.get(&e.ctrl_addr.ip()).is_some_and(|old| old == e))
                {
                    return false;
                }
                *bcast = endpoints
                    .into_iter()
                    .map(|e| (e.ctrl_addr.ip(), e))
                    .collect();
                true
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
    /// control address), local-machine endpoints filtered out, sorted by
    /// display name then address for a stable UI.
    pub(crate) fn snapshot(&self) -> Vec<ReceiverEndpoint> {
        let bcast = self.bcast.lock().unwrap();
        let seen = self.seen.lock().unwrap();
        {
            let mut st = status().lock().unwrap();
            st.mdns_count = seen.len();
        }
        merge_snapshots(&bcast, &seen, &self.local_ips)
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
/// endpoints hosted on a local interface are dropped.
fn merge_snapshots(
    bcast: &BTreeMap<IpAddr, BroadcastEndpoint>,
    seen: &BTreeMap<String, ReceiverEndpoint>,
    local_ips: &HashSet<IpAddr>,
) -> Vec<ReceiverEndpoint> {
    let mut by_addr: HashMap<SocketAddr, ReceiverEndpoint> = HashMap::new();
    for (ip, e) in bcast {
        if local_ips.contains(ip) {
            continue;
        }
        by_addr.insert(
            e.ctrl_addr,
            ReceiverEndpoint {
                instance: format!("bcast-{ip}"),
                name: e.name.clone(),
                addr: e.ctrl_addr,
            },
        );
    }
    for ep in seen.values() {
        if local_ips.contains(&ep.addr.ip()) {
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

    fn mdns(instance: &str, name: &str, ip: [u8; 4]) -> ReceiverEndpoint {
        ReceiverEndpoint {
            instance: instance.to_owned(),
            addr: SocketAddr::from((ip, 46000)),
            name: name.to_owned(),
        }
    }

    #[test]
    fn merge_prefers_mdns_names_for_the_same_address() {
        let ip: IpAddr = IpAddr::from([192, 168, 5, 14]);
        let mut bcast = BTreeMap::new();
        bcast.insert(
            ip,
            BroadcastEndpoint {
                name: "broadcast 名".into(),
                ctrl_addr: SocketAddr::from(([192, 168, 5, 14], 46000)),
            },
        );
        let mut seen = BTreeMap::new();
        seen.insert(
            "desk".to_owned(),
            mdns("desk", "mDNS 名", [192, 168, 5, 14]),
        );

        let out = merge_snapshots(&bcast, &seen, &HashSet::new());
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].name, "mDNS 名");
        assert_eq!(out[0].instance, "desk");
    }

    #[test]
    fn merge_keeps_broadcast_only_receivers_and_sorts_by_name() {
        let mut bcast = BTreeMap::new();
        bcast.insert(
            IpAddr::from([192, 168, 5, 20]),
            BroadcastEndpoint {
                name: "书房接收端".into(),
                ctrl_addr: SocketAddr::from(([192, 168, 5, 20], 46000)),
            },
        );
        bcast.insert(
            IpAddr::from([192, 168, 5, 21]),
            BroadcastEndpoint {
                name: "客厅接收端".into(),
                ctrl_addr: SocketAddr::from(([192, 168, 5, 21], 46000)),
            },
        );
        let mut seen = BTreeMap::new();
        seen.insert(
            "phone".to_owned(),
            mdns("phone", "安卓接收端", [192, 168, 5, 30]),
        );

        let out = merge_snapshots(&bcast, &seen, &HashSet::new());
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
            BroadcastEndpoint {
                name: "本机".into(),
                ctrl_addr: SocketAddr::from(([192, 168, 5, 14], 46000)),
            },
        );
        let mut seen = BTreeMap::new();
        seen.insert("self".to_owned(), mdns("self", "本机", [192, 168, 5, 14]));
        seen.insert("peer".to_owned(), mdns("peer", "另一台", [192, 168, 5, 30]));

        let local: HashSet<IpAddr> = [IpAddr::from([192, 168, 5, 14])].into_iter().collect();
        let out = merge_snapshots(&bcast, &seen, &local);
        let names: Vec<&str> = out.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, ["另一台"]);
    }
}
