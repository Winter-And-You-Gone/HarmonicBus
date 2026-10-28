//! `hb_host browse`: discovery diagnostic — prints mDNS (`_harmonicbus._tcp`)
//! and UDP-broadcast (protocol.md §0.1) receiver announcements so a human can
//! check what a sender on this machine would see (docs/manual-test-checklist.md
//! M-23: discovery can only be verified across two devices; this tool
//! substitutes for the sender UI when debugging firewalls / AP isolation /
//! multicast locks / the broadcast fallback).

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use hb_net::{BROADCAST_PORT, Discovery, DiscoveryEvent, MdnsDiscovery, optional_gid, probe};

/// Poll cadence; mDNS events are asynchronous, 200 ms keeps the output live.
const POLL: Duration = Duration::from_millis(200);
/// Broadcast re-probe cadence (mirrors the UI's discovery core).
const BCAST_INTERVAL: Duration = Duration::from_secs(1);
/// Reply-collection window of one broadcast probe.
const BCAST_WINDOW: Duration = Duration::from_millis(300);

pub fn run(seconds: u64, group: &str) -> Result<(), String> {
    let group = group.trim();
    let want_gid = optional_gid(group);
    let disc = MdnsDiscovery::new().map_err(|e| format!("mDNS daemon: {e}"))?;
    disc.browse().map_err(|e| format!("browse: {e}"))?;

    let stop = Arc::new(AtomicBool::new(false));
    {
        let stop = Arc::clone(&stop);
        if let Err(e) = ctrlc::set_handler(move || stop.store(true, Ordering::SeqCst)) {
            eprintln!("warning: no Ctrl-C handler ({e}); wait {seconds}s or kill the process");
        }
    }

    eprintln!(
        "[browse] searching _harmonicbus._tcp + broadcast :{BROADCAST_PORT} (group: {}) for {seconds}s — Ctrl-C to stop",
        if group.is_empty() { "default" } else { group }
    );
    let t0 = Instant::now();
    let deadline = t0 + Duration::from_secs(seconds);
    let mut last_probe = Option::<Instant>::None;
    // addr → (name, source) for broadcast answers; printed on change.
    let mut bcast: HashMap<SocketAddr, String> = HashMap::new();
    let mut ups = 0u32;
    while !stop.load(Ordering::SeqCst) && Instant::now() < deadline {
        for ev in disc.poll() {
            let t = t0.elapsed().as_secs_f32();
            match ev {
                // 群组过滤：只看目标群组的接收端（其他群组对发送端不可见）。
                DiscoveryEvent::Up(ep) if ep.gid == want_gid => {
                    ups += 1;
                    eprintln!(
                        "[browse] +{t:6.1}s  mDNS  UP   \"{}\" {} ({})",
                        ep.name, ep.addr, ep.instance
                    );
                }
                DiscoveryEvent::Up(_) => {}
                DiscoveryEvent::Down { instance } => {
                    eprintln!("[browse] +{t:6.1}s  mDNS  DOWN {instance}");
                }
            }
        }
        if last_probe.is_none_or(|t| t.elapsed() >= BCAST_INTERVAL) {
            last_probe = Some(Instant::now());
            let target = SocketAddr::from(([255, 255, 255, 255], BROADCAST_PORT));
            match probe(target, BCAST_WINDOW, want_gid) {
                Ok(endpoints) => {
                    let fresh: HashMap<SocketAddr, String> = endpoints
                        .into_iter()
                        .map(|e| (e.ctrl_addr, e.name))
                        .collect();
                    let t = t0.elapsed().as_secs_f32();
                    for (addr, name) in &fresh {
                        if !bcast.contains_key(addr) {
                            ups += 1;
                            eprintln!("[browse] +{t:6.1}s  bcast UP   \"{name}\" {addr}");
                        }
                    }
                    for addr in bcast.keys() {
                        if !fresh.contains_key(addr) {
                            eprintln!("[browse] +{t:6.1}s  bcast DOWN {addr}");
                        }
                    }
                    bcast = fresh;
                }
                Err(e) => eprintln!("[browse] broadcast probe unavailable: {e}"),
            }
        }
        std::thread::sleep(POLL);
    }
    eprintln!("[browse] done: {ups} announcement(s) seen");
    Ok(())
}
