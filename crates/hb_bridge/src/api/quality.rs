//! Link-quality classification for the UI status badge (好 / 中 / 差).
//!
//! Pure function: the UI feeds the latest 1 Hz measurements and renders the
//! returned bucket. No session state, no I/O — trivially unit-tested.

/// Coarse link-quality bucket.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkQuality {
    /// 好: comfortable headroom inside the latency budget.
    Good,
    /// 中: usable, but the jitter buffer may need to work harder.
    Fair,
    /// 差: audible loss/latency risk; the UI should warn.
    Poor,
}

/// Classify a link from its latest RTT, jitter and packet-loss measurements.
///
/// Thresholds are derived from docs/latency-budget.md (wired ≤50 ms, 5 GHz
/// WiFi ≤90 ms). RTT is a round trip, so `Good` requires ≤30 ms — that leaves
/// the WiFi budget room for the 40 ms jitter buffer plus capture/playback.
/// `Fair` covers ≤80 ms; anything worse is `Poor`. PCM v1 has no PLC, so
/// 0.5 % loss is already audible; 2 % is the fair/poor line.
///
/// Non-finite inputs (sensor not ready / NaN) and values outside the valid
/// range degrade to `Poor` rather than panicking.
#[flutter_rust_bridge::frb(sync)]
pub fn link_quality(rtt_ms: f32, jitter_ms: f32, loss_pct: f32) -> LinkQuality {
    if !rtt_ms.is_finite() || !jitter_ms.is_finite() || !loss_pct.is_finite() {
        return LinkQuality::Poor;
    }
    let rtt = rtt_ms.max(0.0);
    let jitter = jitter_ms.max(0.0);
    let loss = loss_pct.max(0.0);
    if loss <= 0.5 && rtt <= 30.0 && jitter <= 8.0 {
        LinkQuality::Good
    } else if loss <= 2.0 && rtt <= 80.0 && jitter <= 20.0 {
        LinkQuality::Fair
    } else {
        LinkQuality::Poor
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn good_fair_poor_boundaries() {
        // Comfortable wired / good WiFi link.
        assert_eq!(link_quality(1.0, 0.5, 0.0), LinkQuality::Good);
        assert_eq!(link_quality(30.0, 8.0, 0.5), LinkQuality::Good);
        // One metric over the good line, still inside the fair envelope.
        assert_eq!(link_quality(30.1, 8.0, 0.5), LinkQuality::Fair);
        assert_eq!(link_quality(10.0, 8.1, 0.0), LinkQuality::Fair);
        assert_eq!(link_quality(10.0, 1.0, 0.6), LinkQuality::Fair);
        // Fair envelope edges.
        assert_eq!(link_quality(80.0, 20.0, 2.0), LinkQuality::Fair);
        assert_eq!(link_quality(80.1, 20.0, 2.0), LinkQuality::Poor);
        assert_eq!(link_quality(80.0, 20.1, 2.0), LinkQuality::Poor);
        assert_eq!(link_quality(80.0, 20.0, 2.1), LinkQuality::Poor);
    }

    #[test]
    fn non_finite_and_negative_inputs_are_safe() {
        assert_eq!(link_quality(f32::NAN, 0.0, 0.0), LinkQuality::Poor);
        assert_eq!(link_quality(0.0, f32::INFINITY, 0.0), LinkQuality::Poor);
        assert_eq!(link_quality(0.0, 0.0, f32::NEG_INFINITY), LinkQuality::Poor);
        // Negative readings clamp to zero (a sensor glitch must not panic).
        assert_eq!(link_quality(-5.0, -1.0, -0.1), LinkQuality::Good);
    }
}
