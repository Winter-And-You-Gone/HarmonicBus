//! `hb_host browse`: discovery diagnostic — prints UDP-broadcast
//! (protocol.md §0.1) receiver answers so a human can check what a sender on
//! this machine would see (docs/manual-test-checklist.md M-23: discovery can
//! only be verified across two devices; this tool substitutes for the sender
//! UI when debugging firewalls / AP isolation).
//!
//! mDNS was removed on 2026-11-01: the multicast path never resolved a
//! receiver on the target networks, so this tool now reports the only channel
//! that matters. It also mirrors the UI's two windows, so "the list jumps"
//! reports can be reproduced from the command line.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use hb_net::{BROADCAST_PORT, optional_gid, probe_sweep, probe_with_unicast};

/// Loop cadence; keeps Ctrl-C responsive between probes.
const POLL: Duration = Duration::from_millis(200);
/// Broadcast re-probe cadence (mirrors the UI's discovery core).
const BCAST_INTERVAL: Duration = Duration::from_secs(1);
/// Reply-collection window of one broadcast probe.
const BCAST_WINDOW: Duration = Duration::from_millis(300);
/// Silence after which the UI greys a listed receiver out.
const STALE_AFTER: Duration = Duration::from_secs(4);

pub fn run(seconds: u64, group: &str) -> Result<(), String> {
    let group = group.trim();
    let want_gid = optional_gid(group);

    let stop = Arc::new(AtomicBool::new(false));
    {
        let stop = Arc::clone(&stop);
        if let Err(e) = ctrlc::set_handler(move || stop.store(true, Ordering::SeqCst)) {
            eprintln!("warning: no Ctrl-C handler ({e}); wait {seconds}s or kill the process");
        }
    }

    eprintln!(
        "[browse] probing broadcast :{BROADCAST_PORT} (group: {}) for {seconds}s — Ctrl-C to stop",
        if group.is_empty() { "default" } else { group }
    );
    let t0 = Instant::now();
    let deadline = t0 + Duration::from_secs(seconds);
    let mut last_probe = Option::<Instant>::None;
    // addr → (name, last answer) for broadcast replies; printed on change.
    let mut seen: HashMap<SocketAddr, (String, Instant)> = HashMap::new();
    let mut ups = 0u32;
    while !stop.load(Ordering::SeqCst) && Instant::now() < deadline {
        if last_probe.is_none_or(|t| t.elapsed() >= BCAST_INTERVAL) {
            last_probe = Some(Instant::now());
            let target = SocketAddr::from(([255, 255, 255, 255], BROADCAST_PORT));
            let known: Vec<SocketAddr> = seen.keys().copied().collect();
            let probed = if known.is_empty() {
                probe_sweep(target, BCAST_WINDOW, want_gid)
            } else {
                probe_with_unicast(target, BCAST_WINDOW, want_gid, &known)
            };
            match probed {
                Ok(endpoints) => {
                    let now = Instant::now();
                    let t = t0.elapsed().as_secs_f32();
                    for e in endpoints {
                        match seen.get(&e.ctrl_addr) {
                            Some((old, _)) if *old == e.name => {}
                            Some(_) => {
                                eprintln!(
                                    "[browse] +{t:6.1}s  bcast RENAME \"{}\" {}",
                                    e.name, e.ctrl_addr
                                );
                            }
                            None => {
                                ups += 1;
                                eprintln!(
                                    "[browse] +{t:6.1}s  bcast UP   \"{}\" {}",
                                    e.name, e.ctrl_addr
                                );
                            }
                        }
                        seen.insert(e.ctrl_addr, (e.name, now));
                    }
                    // 与 UI 一致：先灰显（stale），久无应答才真正移除——
                    // 单轮漏答不该让设备从列表里消失。
                    for (addr, (name, at)) in &seen {
                        let age = now.duration_since(*at);
                        if age >= STALE_AFTER && age < STALE_AFTER + BCAST_INTERVAL {
                            eprintln!(
                                "[browse] +{t:6.1}s  bcast STALE \"{name}\" {addr} (no reply for {:.0}s)",
                                age.as_secs_f32()
                            );
                        }
                    }
                }
                Err(e) => eprintln!("[browse] broadcast probe unavailable: {e}"),
            }
        }
        std::thread::sleep(POLL);
    }
    eprintln!("[browse] done: {ups} receiver(s) answered at least once");
    Ok(())
}
