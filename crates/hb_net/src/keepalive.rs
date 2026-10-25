//! Keepalive decision core (pure logic, no I/O): per protocol.md §1, when a
//! connection is idle for `keepalive_idle` send a ping, and when no message
//! has been received for `idle_timeout` declare the peer dead. Both the
//! server-side reader threads and the tests share this exact code so the
//! timing semantics are covered by deterministic unit tests.

use std::time::Duration;

/// What the owning connection loop should do on this tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TickAction {
    /// Keep waiting.
    Nothing,
    /// Idle long enough: send a keepalive ping now.
    SendPing,
    /// No sign of life for the full timeout: close the connection.
    TimedOut,
}

/// Tracks the last inbound message and last keepalive ping of one connection.
///
/// "Alive" means *any* inbound control frame (hello/ping/pong/stats/bye),
/// since the peer's regular traffic (client pings at 1 Hz) refreshes it too.
#[derive(Debug, Clone)]
pub struct KeepaliveTracker {
    last_recv_ns: u64,
    // None = no ping sent since the last inbound message.
    last_ping_ns: Option<u64>,
}

impl KeepaliveTracker {
    /// Start tracking a connection that just showed signs of life at `now_ns`.
    pub fn new(now_ns: u64) -> Self {
        Self {
            last_recv_ns: now_ns,
            last_ping_ns: None,
        }
    }

    /// Record an inbound message at `now_ns` (also re-arms the ping cadence).
    pub fn on_recv(&mut self, now_ns: u64) {
        self.last_recv_ns = now_ns;
        self.last_ping_ns = None;
    }

    /// Record that we sent a keepalive ping at `now_ns`.
    pub fn on_ping_sent(&mut self, now_ns: u64) {
        self.last_ping_ns = Some(now_ns);
    }

    /// Time of the last inbound message.
    pub fn last_recv_ns(&self) -> u64 {
        self.last_recv_ns
    }

    /// Decide the action for the current tick. `TimedOut` wins over
    /// `SendPing`. While the connection stays idle this re-pings every
    /// `idle` interval, and times out once the silence reaches `timeout`.
    pub fn tick(&mut self, now_ns: u64, idle: Duration, timeout: Duration) -> TickAction {
        let idle_ns = idle.as_nanos() as u64;
        let timeout_ns = timeout.as_nanos() as u64;
        if now_ns.saturating_sub(self.last_recv_ns) >= timeout_ns {
            return TickAction::TimedOut;
        }
        let since_ping = now_ns.saturating_sub(self.last_ping_ns.unwrap_or(self.last_recv_ns));
        if now_ns.saturating_sub(self.last_recv_ns) >= idle_ns && since_ping >= idle_ns {
            return TickAction::SendPing;
        }
        TickAction::Nothing
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const IDLE: Duration = Duration::from_secs(10);
    const TIMEOUT: Duration = Duration::from_secs(30);

    #[test]
    fn pings_at_idle_and_again_every_idle_window() {
        let mut t = KeepaliveTracker::new(0);
        // 刚建立连接不算空闲。
        assert_eq!(t.tick(0, IDLE, TIMEOUT), TickAction::Nothing);
        assert_eq!(t.tick(9_999_999_999, IDLE, TIMEOUT), TickAction::Nothing);
        // 满 10s 空闲 → 发 ping。
        assert_eq!(t.tick(10_000_000_000, IDLE, TIMEOUT), TickAction::SendPing);
        t.on_ping_sent(10_000_000_000);
        // 20s 内不重复发。
        assert_eq!(t.tick(15_000_000_000, IDLE, TIMEOUT), TickAction::Nothing);
        assert_eq!(t.tick(19_999_999_999, IDLE, TIMEOUT), TickAction::Nothing);
        assert_eq!(t.tick(20_000_000_000, IDLE, TIMEOUT), TickAction::SendPing);
    }

    #[test]
    fn any_inbound_message_resets_everything() {
        let mut t = KeepaliveTracker::new(0);
        t.on_ping_sent(10_000_000_000);
        t.on_recv(12_000_000_000);
        // 12s 收到消息后，下一个 ping 要等到 22s，超时要等到 42s。
        assert_eq!(t.tick(21_999_999_999, IDLE, TIMEOUT), TickAction::Nothing);
        assert_eq!(t.tick(22_000_000_000, IDLE, TIMEOUT), TickAction::SendPing);
        assert_eq!(t.tick(41_999_999_999, IDLE, TIMEOUT), TickAction::SendPing);
        assert_eq!(t.tick(42_000_000_000, IDLE, TIMEOUT), TickAction::TimedOut);
    }

    #[test]
    fn timeout_wins_over_ping() {
        let mut t = KeepaliveTracker::new(0);
        // 30s 无任何来包：即使刚好也满足 ping 条件，也必须报超时。
        assert_eq!(t.tick(30_000_000_000, IDLE, TIMEOUT), TickAction::TimedOut);
    }

    #[test]
    fn pong_counts_as_response() {
        let mut t = KeepaliveTracker::new(0);
        t.on_ping_sent(10_000_000_000);
        // 对端在 29.9s 才回 pong：续命，不超时。
        t.on_recv(29_900_000_000);
        assert_eq!(t.tick(30_000_000_000, IDLE, TIMEOUT), TickAction::Nothing);
        assert_eq!(t.tick(59_800_000_000, IDLE, TIMEOUT), TickAction::SendPing);
        assert_eq!(t.tick(59_900_000_000, IDLE, TIMEOUT), TickAction::TimedOut);
    }
}
