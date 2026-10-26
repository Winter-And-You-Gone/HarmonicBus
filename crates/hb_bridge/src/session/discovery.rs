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
//! canonical display name; broadcast fills the gaps.

use std::collections::{BTreeMap, HashMap};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Context;
use hb_net::{
    BROADCAST_PORT, BroadcastEndpoint, Discovery, DiscoveryEvent, MdnsDiscovery, ReceiverEndpoint,
    probe,
};

/// How often the sender re-probes via broadcast while browsing.
const BCAST_PROBE_INTERVAL: Duration = Duration::from_secs(1);
/// Reply-collection window of one probe.
const BCAST_PROBE_WINDOW: Duration = Duration::from_millis(300);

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
}

impl DiscoveryCore {
    /// Open the mDNS daemon and start browsing. Fails only on daemon/browse
    /// setup errors; "no receiver found" is an empty snapshot, not an error.
    pub(crate) fn start() -> anyhow::Result<Arc<Self>> {
        Self::with_mdns(MdnsDiscovery::new().context("start mDNS daemon")?)
    }

    /// Wrap an existing daemon and start browsing. `start` is the production
    /// entry point; this helper keeps the daemon construction separate.
    pub(crate) fn with_mdns(mdns: MdnsDiscovery) -> anyhow::Result<Arc<Self>> {
        mdns.browse().context("browse _harmonicbus._tcp")?;
        Ok(Arc::new(Self {
            mdns,
            stop: AtomicBool::new(false),
            seen: Mutex::new(BTreeMap::new()),
            bcast: Mutex::new(BTreeMap::new()),
            last_probe: Mutex::new(None),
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
                let mut bcast = self.bcast.lock().unwrap();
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
                // Probe socket setup failed (e.g. no broadcast route); keep
                // the previous snapshot and retry on the next interval.
                eprintln!("hb_bridge discovery: broadcast probe unavailable: {e}");
                false
            }
        }
    }

    /// Current receivers: broadcast entries overlaid by mDNS (mDNS wins per
    /// control address), sorted by display name then address for a stable UI.
    pub(crate) fn snapshot(&self) -> Vec<ReceiverEndpoint> {
        merge_snapshots(&self.bcast.lock().unwrap(), &self.seen.lock().unwrap())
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
    }
}

impl Drop for DiscoveryCore {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Pure merge (unit tested): broadcast endpoints become `bcast-<ip>` pseudo
/// instances; an mDNS endpoint with the same control address replaces them.
/// Output is sorted by name then address.
fn merge_snapshots(
    bcast: &BTreeMap<IpAddr, BroadcastEndpoint>,
    seen: &BTreeMap<String, ReceiverEndpoint>,
) -> Vec<ReceiverEndpoint> {
    let mut by_addr: HashMap<SocketAddr, ReceiverEndpoint> = HashMap::new();
    for (ip, e) in bcast {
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

        let out = merge_snapshots(&bcast, &seen);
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

        let out = merge_snapshots(&bcast, &seen);
        // Sort is by Unicode code point: 书(U+4E66) < 安(U+5B89) < 客(U+5BA2).
        let names: Vec<&str> = out.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, ["书房接收端", "安卓接收端", "客厅接收端"]);
        // Broadcast-only receivers carry a stable pseudo instance for selection.
        assert!(out.iter().any(|e| e.instance == "bcast-192.168.5.20"));
    }
}
