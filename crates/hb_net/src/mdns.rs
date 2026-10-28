//! mDNS discovery of the receiver (docs/protocol.md §0): the receiver
//! advertises `_harmonicbus._tcp` with TXT `v=1`, `name=<display name>`;
//! the sender browses for it.
//!
//! Everything above raw multicast is behind the [`Discovery`] trait so hosts
//! (and tests) can inject [`FakeDiscovery`] and run with no network, no
//! multicast and no loopback at all. [`MdnsDiscovery`] is the real
//! implementation on top of the `mdns-sd` crate; its event mapping is a pure
//! function covered by unit tests.

use std::collections::HashMap;
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;

use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};

use crate::auth::{GID_LEN, gid_from_hex, gid_hex, optional_gid};

/// Service type in mdns-sd's fully-qualified form.
pub const MDNS_SERVICE_TYPE: &str = "_harmonicbus._tcp.local.";
/// TXT protocol version key; instances with a value other than `1` are ignored.
pub const TXT_KEY_VERSION: &str = "v";
/// TXT display-name key.
pub const TXT_KEY_NAME: &str = "name";
/// TXT group-fingerprint key (16 lowercase hex chars); absent = 默认群组
/// (docs/protocol.md §0「群组」). Browsers filter instances by it.
pub const TXT_KEY_GID: &str = "gid";

/// One discovered receiver: browse target (control TCP endpoint) + display
/// name from TXT + the announcing group.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceiverEndpoint {
    /// mDNS instance name (the part before the service type).
    pub instance: String,
    /// IP:port of the receiver's control channel (`welcome` handshake).
    pub addr: SocketAddr,
    /// Display name from TXT `name` (falls back to `instance`).
    pub name: String,
    /// Group fingerprint from TXT `gid`; `None` = 默认群组 (or a v1 peer).
    pub gid: Option<[u8; GID_LEN]>,
}

/// Discovery event stream, polled by the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DiscoveryEvent {
    /// A receiver became visible (or changed address). `addr` is the control
    /// endpoint to hand to [`crate::ControlClient::start`].
    Up(ReceiverEndpoint),
    /// A receiver disappeared.
    Down {
        /// mDNS instance name of the vanished receiver.
        instance: String,
    },
}

/// Injectable discovery interface: receiver-side advertise + sender-side
/// browse, decoupled from real multicast so assembly logic is testable
/// without any network.
pub trait Discovery: Send + Sync {
    /// Receiver: (re-)announce this control port with TXT `v=1`,
    /// `name=<display name>`, and `gid=<fingerprint>` when `group` is a
    /// non-empty name. Calling again re-registers (e.g. name change).
    fn advertise(&self, port: u16, name: &str, group: Option<&str>) -> io::Result<()>;

    /// Receiver: withdraw the announcement (graceful mDNS goodbye).
    fn stop_advertise(&self) -> io::Result<()>;

    /// Sender: start browsing for `_harmonicbus._tcp`.
    fn browse(&self) -> io::Result<()>;

    /// Sender: stop browsing.
    fn stop_browse(&self) -> io::Result<()>;

    /// Drain events since the last call. Non-blocking.
    fn poll(&self) -> Vec<DiscoveryEvent>;
}

/// Poll helper for the sender host: try up to `attempts` times with `pause`
/// between polls; return the first receiver seen.
pub fn next_receiver(
    disc: &dyn Discovery,
    attempts: u32,
    pause: Duration,
) -> Option<ReceiverEndpoint> {
    for _ in 0..attempts {
        for ev in disc.poll() {
            if let DiscoveryEvent::Up(ep) = ev {
                return Some(ep);
            }
        }
        if pause > Duration::ZERO {
            thread::sleep(pause);
        }
    }
    None
}

/// Strip the service-type suffix off a full instance name
/// (`"desk._harmonicbus._tcp.local."` → `"desk"`).
fn instance_of_fullname<'a>(fullname: &'a str, ty: &str) -> &'a str {
    fullname
        .strip_suffix(ty)
        .and_then(|s| s.strip_suffix('.'))
        .unwrap_or(fullname)
}

/// mdns-sd-independent snapshot of one resolved instance. `ResolvedService`
/// is `#[non_exhaustive]`, so tests cannot build it; the mapping into this
/// plain struct is the only mdns-sd-coupled line, and everything below is
/// unit-testable without any network.
struct ResolvedSnapshot {
    ty_domain: String,
    fullname: String,
    port: u16,
    addresses: Vec<IpAddr>,
    txt: HashMap<String, String>,
}

fn snapshot_from_resolved(info: &mdns_sd::ResolvedService) -> ResolvedSnapshot {
    ResolvedSnapshot {
        ty_domain: info.ty_domain.clone(),
        fullname: info.fullname.clone(),
        port: info.port,
        addresses: info.addresses.iter().map(|s| s.to_ip_addr()).collect(),
        txt: info
            .txt_properties
            .iter()
            .map(|p| (p.key().to_owned(), p.val_str().to_owned()))
            .collect(),
    }
}

/// Map one resolved instance to an endpoint. Rejects instances whose TXT
/// `v` is missing or != `1` (protocol.md §0: v1 is fixed, no negotiation).
/// A malformed TXT `gid` is treated as absent (默认群组) rather than fatal —
/// it can only come from a broken advertiser, never a security boundary here
/// (the TCP handshake re-verifies group membership).
fn endpoint_from_snapshot(s: &ResolvedSnapshot) -> Option<ReceiverEndpoint> {
    if s.ty_domain != MDNS_SERVICE_TYPE {
        return None;
    }
    if s.txt.get(TXT_KEY_VERSION).map(String::as_str) != Some("1") {
        return None;
    }
    let instance = instance_of_fullname(&s.fullname, MDNS_SERVICE_TYPE).to_owned();
    let name = match s.txt.get(TXT_KEY_NAME) {
        Some(n) if !n.is_empty() => n.clone(),
        _ => instance.clone(),
    };
    let gid = s.txt.get(TXT_KEY_GID).and_then(|v| gid_from_hex(v));
    // 选择顺序：最小的 IPv4（确定性），否则最小的 IPv6。
    let ip = *s.addresses.iter().min_by_key(|ip| match ip {
        IpAddr::V4(v4) => (0u8, u128::from(u32::from(*v4))),
        IpAddr::V6(v6) => (1u8, u128::from(*v6)),
    })?;
    Some(ReceiverEndpoint {
        instance,
        addr: SocketAddr::new(ip, s.port),
        name,
        gid,
    })
}

/// Test double: records advertise calls and lets tests inject events.
#[derive(Debug, Default)]
pub struct FakeDiscovery {
    events: Mutex<Vec<DiscoveryEvent>>,
    advertised: Mutex<Option<(u16, String, Option<String>)>>,
    advertise_stopped: AtomicBool,
    browsing: AtomicBool,
}

impl FakeDiscovery {
    /// Empty fake with no recorded calls.
    pub fn new() -> Self {
        Self::default()
    }

    /// Queue an event the next `poll` will report.
    pub fn push(&self, ev: DiscoveryEvent) {
        self.events.lock().unwrap().push(ev);
    }

    /// Last `advertise` call, for assertions.
    pub fn advertised(&self) -> Option<(u16, String, Option<String>)> {
        self.advertised.lock().unwrap().clone()
    }

    /// Whether `stop_advertise` was called last.
    pub fn advertise_stopped(&self) -> bool {
        self.advertise_stopped.load(Ordering::SeqCst)
    }

    /// Whether browsing is currently "on".
    pub fn is_browsing(&self) -> bool {
        self.browsing.load(Ordering::SeqCst)
    }
}

impl Discovery for FakeDiscovery {
    fn advertise(&self, port: u16, name: &str, group: Option<&str>) -> io::Result<()> {
        *self.advertised.lock().unwrap() = Some((port, name.to_owned(), group.map(str::to_owned)));
        self.advertise_stopped.store(false, Ordering::SeqCst);
        Ok(())
    }

    fn stop_advertise(&self) -> io::Result<()> {
        *self.advertised.lock().unwrap() = None;
        self.advertise_stopped.store(true, Ordering::SeqCst);
        Ok(())
    }

    fn browse(&self) -> io::Result<()> {
        self.browsing.store(true, Ordering::SeqCst);
        Ok(())
    }

    fn stop_browse(&self) -> io::Result<()> {
        self.browsing.store(false, Ordering::SeqCst);
        Ok(())
    }

    fn poll(&self) -> Vec<DiscoveryEvent> {
        let mut q = self.events.lock().unwrap();
        std::mem::take(&mut *q)
    }
}

/// Real implementation over the `mdns-sd` daemon (multicast DNS on the LAN).
pub struct MdnsDiscovery {
    daemon: ServiceDaemon,
    /// Fullname of the currently registered service, if any.
    registered: Mutex<Option<String>>,
    browse_rx: Mutex<Option<mdns_sd::Receiver<ServiceEvent>>>,
    /// Dedup: fullname → last announced control endpoint.
    seen: Mutex<HashMap<String, SocketAddr>>,
}

impl MdnsDiscovery {
    /// Start the mDNS daemon thread.
    pub fn new() -> io::Result<Self> {
        let daemon = ServiceDaemon::new().map_err(|e| io::Error::other(e.to_string()))?;
        Ok(Self {
            daemon,
            registered: Mutex::new(None),
            browse_rx: Mutex::new(None),
            seen: Mutex::new(HashMap::new()),
        })
    }
}

impl Default for MdnsDiscovery {
    fn default() -> Self {
        Self::new().expect("mdns daemon start failed")
    }
}

impl Drop for MdnsDiscovery {
    fn drop(&mut self) {
        let _ = self.stop_advertise();
        let _ = self.stop_browse();
        if let Ok(rx) = self.daemon.shutdown() {
            // 不在析构里等满 1 秒：daemon 线程自行收尾，进程退出不受阻。
            let _ = rx.recv_timeout(Duration::from_millis(100));
        }
    }
}

/// Display name → DNS-safe host label (letters/digits/'-'), so multiple
/// receivers don't share one A-record name.
fn host_label(name: &str) -> String {
    let mapped: String = name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' {
                c.to_ascii_lowercase()
            } else {
                '-'
            }
        })
        .collect();
    let mut label = String::new();
    let mut prev_dash = true; // 也吞掉开头连字符
    for c in mapped.chars() {
        if c == '-' {
            if !prev_dash {
                label.push('-');
                prev_dash = true;
            }
        } else {
            label.push(c);
            prev_dash = false;
        }
    }
    while label.ends_with('-') {
        label.pop();
    }
    label.truncate(63);
    while label.ends_with('-') {
        label.pop();
    }
    if label.is_empty() {
        label = "harmonicbus".to_owned();
    }
    label
}

impl Discovery for MdnsDiscovery {
    fn advertise(&self, port: u16, name: &str, group: Option<&str>) -> io::Result<()> {
        // 先撤旧实例，避免同名残留。
        if let Some(old) = self.registered.lock().unwrap().take()
            && let Ok(status) = self.daemon.unregister(&old)
        {
            let _ = status.recv_timeout(Duration::from_secs(1));
        }
        let name = if name.is_empty() { "HarmonicBus" } else { name };
        let host = format!("{}.local.", host_label(name));
        let mut props: HashMap<String, String> = [
            (TXT_KEY_VERSION.to_owned(), "1".to_owned()),
            (TXT_KEY_NAME.to_owned(), name.to_owned()),
        ]
        .into_iter()
        .collect();
        if let Some(gid) = group.and_then(optional_gid) {
            props.insert(TXT_KEY_GID.to_owned(), gid_hex(&gid));
        }
        let info = ServiceInfo::new(
            MDNS_SERVICE_TYPE,
            name,
            &host,
            (), // 空 IP → daemon 自动绑定所有接口地址
            port,
            props,
        )
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e.to_string()))?;
        let fullname = info.get_fullname().to_owned();
        self.daemon
            .register(info)
            .map_err(|e| io::Error::other(e.to_string()))?;
        *self.registered.lock().unwrap() = Some(fullname);
        Ok(())
    }

    fn stop_advertise(&self) -> io::Result<()> {
        if let Some(fullname) = self.registered.lock().unwrap().take()
            && let Ok(status) = self.daemon.unregister(&fullname)
        {
            // 退出路径上不为 goodbye 报文等 2 秒（现场：托盘「退出」卡住几秒）。
            // 200ms 足够本地栈把报文排进发送队列，剩下的交给 daemon 线程。
            let _ = status.recv_timeout(Duration::from_millis(200));
        }
        Ok(())
    }

    fn browse(&self) -> io::Result<()> {
        let mut rx = self.browse_rx.lock().unwrap();
        if rx.is_some() {
            return Ok(());
        }
        self.seen.lock().unwrap().clear();
        let r = self
            .daemon
            .browse(MDNS_SERVICE_TYPE)
            .map_err(|e| io::Error::other(e.to_string()))?;
        *rx = Some(r);
        Ok(())
    }

    fn stop_browse(&self) -> io::Result<()> {
        if self.browse_rx.lock().unwrap().take().is_some() {
            self.daemon
                .stop_browse(MDNS_SERVICE_TYPE)
                .map_err(|e| io::Error::other(e.to_string()))?;
        }
        Ok(())
    }

    fn poll(&self) -> Vec<DiscoveryEvent> {
        let rx = self.browse_rx.lock().unwrap();
        let Some(rx) = rx.as_ref() else {
            return Vec::new();
        };
        let mut out = Vec::new();
        loop {
            match rx.try_recv() {
                Ok(ServiceEvent::ServiceResolved(info)) => {
                    let Some(ep) = endpoint_from_snapshot(&snapshot_from_resolved(&info)) else {
                        continue;
                    };
                    let mut seen = self.seen.lock().unwrap();
                    match seen.get(&ep.instance) {
                        Some(old) if *old == ep.addr => {} // 重复通告：去重
                        _ => {
                            seen.insert(ep.instance.clone(), ep.addr);
                            out.push(DiscoveryEvent::Up(ep));
                        }
                    }
                }
                Ok(ServiceEvent::ServiceRemoved(_ty, fullname)) => {
                    let instance = instance_of_fullname(&fullname, MDNS_SERVICE_TYPE);
                    if self.seen.lock().unwrap().remove(instance).is_some() {
                        out.push(DiscoveryEvent::Down {
                            instance: instance.to_owned(),
                        });
                    }
                }
                Ok(_) => {}
                Err(mdns_sd::TryRecvError::Empty) => break,
                Err(mdns_sd::TryRecvError::Disconnected) => break,
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn snapshot(
        fullname: &str,
        port: u16,
        addrs: &[IpAddr],
        txt: &[(&str, &str)],
    ) -> ResolvedSnapshot {
        ResolvedSnapshot {
            ty_domain: MDNS_SERVICE_TYPE.to_owned(),
            fullname: fullname.to_owned(),
            port,
            addresses: addrs.to_vec(),
            txt: txt
                .iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect(),
        }
    }

    #[test]
    fn instance_name_is_stripped() {
        assert_eq!(
            instance_of_fullname("desk._harmonicbus._tcp.local.", MDNS_SERVICE_TYPE),
            "desk"
        );
        // 无后缀（异常输入）：原样返回。
        assert_eq!(instance_of_fullname("weird", MDNS_SERVICE_TYPE), "weird");
    }

    #[test]
    fn resolved_maps_to_endpoint_picking_lowest_v4() {
        let s = snapshot(
            "客厅接收端._harmonicbus._tcp.local.",
            46000,
            &[IpAddr::from([127, 0, 0, 2]), IpAddr::from([127, 0, 0, 1])],
            &[("v", "1"), ("name", "接收端A")],
        );
        let ep = endpoint_from_snapshot(&s).unwrap();
        assert_eq!(ep.instance, "客厅接收端");
        assert_eq!(ep.name, "接收端A");
        assert_eq!(ep.addr, SocketAddr::from(([127, 0, 0, 1], 46000)));
        // 无 gid TXT = 默认群组。
        assert_eq!(ep.gid, None);
    }

    /// TXT gid 契约：合法 hex 解析为指纹，非法值按默认群组处理（不致命）。
    #[test]
    fn resolved_gid_txt_is_parsed_leniently() {
        let gid = crate::auth::group_gid("客厅");
        let ok = snapshot(
            "a._harmonicbus._tcp.local.",
            46000,
            &[IpAddr::from([127, 0, 0, 1])],
            &[("v", "1"), ("gid", &crate::auth::gid_hex(&gid))],
        );
        assert_eq!(endpoint_from_snapshot(&ok).unwrap().gid, Some(gid));
        let bad = snapshot(
            "b._harmonicbus._tcp.local.",
            46000,
            &[IpAddr::from([127, 0, 0, 1])],
            &[("v", "1"), ("gid", "nothex!!")],
        );
        assert_eq!(endpoint_from_snapshot(&bad).unwrap().gid, None);
    }

    #[test]
    fn resolved_without_v1_is_ignored() {
        let bad_v = snapshot(
            "x._harmonicbus._tcp.local.",
            46000,
            &[IpAddr::from([127, 0, 0, 1])],
            &[("v", "2"), ("name", "X")],
        );
        assert!(endpoint_from_snapshot(&bad_v).is_none());
        let no_v = snapshot(
            "y._harmonicbus._tcp.local.",
            46000,
            &[IpAddr::from([127, 0, 0, 1])],
            &[("name", "Y")],
        );
        assert!(endpoint_from_snapshot(&no_v).is_none());
        let wrong_ty = ResolvedSnapshot {
            ty_domain: "_other._tcp.local.".to_owned(),
            fullname: "z._other._tcp.local.".to_owned(),
            port: 46000,
            addresses: vec![IpAddr::from([127, 0, 0, 1])],
            txt: [("v".to_owned(), "1".to_owned())].into_iter().collect(),
        };
        assert!(endpoint_from_snapshot(&wrong_ty).is_none());
    }

    #[test]
    fn missing_txt_name_falls_back_to_instance() {
        let s = snapshot(
            "inst1._harmonicbus._tcp.local.",
            46000,
            &[IpAddr::from([127, 0, 0, 1])],
            &[("v", "1")],
        );
        let ep = endpoint_from_snapshot(&s).unwrap();
        assert_eq!(ep.name, "inst1");
    }

    #[test]
    fn fake_discovery_is_injectable_and_records_calls() {
        let fake = FakeDiscovery::new();
        fake.advertise(46000, "recvr", None).unwrap();
        assert_eq!(fake.advertised(), Some((46000, "recvr".to_owned(), None)));
        fake.browse().unwrap();
        assert!(fake.is_browsing());

        let ep = ReceiverEndpoint {
            instance: "recvr._harmonicbus._tcp.local.".into(),
            addr: SocketAddr::from(([192, 168, 1, 9], 46000)),
            name: "recvr".into(),
            gid: None,
        };
        fake.push(DiscoveryEvent::Up(ep.clone()));
        fake.push(DiscoveryEvent::Down {
            instance: "recvr._harmonicbus._tcp.local.".into(),
        });
        assert_eq!(fake.poll().len(), 2);
        assert!(fake.poll().is_empty()); // 已排空

        fake.stop_advertise().unwrap();
        assert!(fake.advertise_stopped());
        assert_eq!(fake.advertised(), None);

        // next_receiver 直接消费注入的事件。
        fake.push(DiscoveryEvent::Up(ep.clone()));
        assert_eq!(next_receiver(&fake, 1, Duration::ZERO), Some(ep));

        // advertise 记录群组参数。
        fake.advertise(46000, "recvr", Some("客厅")).unwrap();
        assert_eq!(
            fake.advertised(),
            Some((46000, "recvr".to_owned(), Some("客厅".to_owned())))
        );
    }

    #[test]
    fn host_label_is_dns_safe() {
        assert_eq!(host_label("My Receiver #2"), "my-receiver-2");
        assert_eq!(host_label("接收端"), "harmonicbus");
        assert_eq!(host_label("---"), "harmonicbus");
        assert_eq!(host_label("AB".repeat(100).as_str()).len(), 63);
    }

    /// 真实 mdns-sd 冒烟（需有网络接口，多播无对端也能跑）：注册→注销→关停。
    /// 默认 ignore：CI/离线环境用 `cargo test -p hb_net -- --ignored` 手动跑。
    #[test]
    #[ignore = "needs real network interfaces"]
    fn real_daemon_register_unregister_smoke() {
        let d = MdnsDiscovery::new().unwrap();
        d.advertise(46000, "smoke-receiver", None).unwrap();
        thread::sleep(Duration::from_millis(200));
        d.stop_advertise().unwrap();
    }
}
