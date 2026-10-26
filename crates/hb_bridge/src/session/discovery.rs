//! Sender-side mDNS browsing core (docs/protocol.md §0): owns one
//! `MdnsDiscovery` and the last-seen receiver map. The FRB facade
//! (`api::discovery`) polls it from a pusher thread; this module stays free
//! of FFI types so it is unit-testable without a Dart isolate.
//!
//! Lifecycle: `start` opens the daemon and starts browsing; `stop` withdraws
//! the browse and is idempotent; `Drop` is the backstop. A stopped core
//! keeps its last snapshot — the UI clears the list when it stops the
//! session, not by watching a partial teardown.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use anyhow::Context;
use hb_net::{Discovery, DiscoveryEvent, MdnsDiscovery, ReceiverEndpoint};

pub(crate) struct DiscoveryCore {
    mdns: MdnsDiscovery,
    stop: AtomicBool,
    /// Last announced endpoints keyed by mDNS instance (BTreeMap keeps the
    /// UI order stable across polls).
    seen: Mutex<BTreeMap<String, ReceiverEndpoint>>,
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
        }))
    }

    /// Drain pending mDNS events into the snapshot. Returns whether the
    /// visible set changed (the pusher may use it to avoid redundant sends).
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
        changed
    }

    /// Current receivers, sorted by instance for a stable UI list.
    pub(crate) fn snapshot(&self) -> Vec<ReceiverEndpoint> {
        self.seen.lock().unwrap().values().cloned().collect()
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
