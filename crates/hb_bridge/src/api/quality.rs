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
/// **这个分档回答的是「会不会听到问题」，不是「网络抖不抖」。** 抖动本身
/// 由接收端的抖动缓冲吸收：目标水位 40 ms（Wi-Fi 档）时，几十毫秒的到达
/// 抖动只是被缓冲吃掉，听感完好。此前用 `jitter ≤ 8 ms` 当「好」线，导致
/// 现场一条听感完全正常的链路永远显示「中」，一有突发就跳「差」
/// （2026-11-08 反馈：链路一直显示中和差，但听感还行）。
///
/// 因此抖动门槛按**缓冲能吸收的量**来定，而不是按网络理想值：
/// * 好：抖动 ≤35 ms —— 40 ms 目标水位内可吸收，听不出差别；
/// * 中：抖动 ≤80 ms —— 接近/超过目标水位，缓冲会被迫加深，偶有欠载；
/// * 差：>80 ms —— 缓冲扛不住，必然出现可听的断音（PCM v1 无 PLC）。
///
/// RTT 沿用 docs/latency-budget.md（有线 ≤50 ms、5 GHz WiFi ≤90 ms）：
/// 往返 ≤30 ms 留足采集/播放预算，≤80 ms 仍是可接受范围。
/// PCM v1 没有 PLC，0.5 % 丢包已经可听，2 % 是中和差的分界。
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
    if loss <= 0.5 && rtt <= 30.0 && jitter <= 35.0 {
        LinkQuality::Good
    } else if loss <= 2.0 && rtt <= 80.0 && jitter <= 80.0 {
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
        assert_eq!(link_quality(30.0, 35.0, 0.5), LinkQuality::Good);
        // 现场稳态：jitter≈16ms、rtt≈6ms、0 丢包 —— 听感正常，必须给「好」
        assert_eq!(link_quality(6.0, 16.0, 0.0), LinkQuality::Good);
        // One metric over the good line, still inside the fair envelope.
        assert_eq!(link_quality(30.1, 35.0, 0.5), LinkQuality::Fair);
        assert_eq!(link_quality(10.0, 35.1, 0.0), LinkQuality::Fair);
        assert_eq!(link_quality(10.0, 1.0, 0.6), LinkQuality::Fair);
        // 突发期：jitter 58ms 仍属「中」（缓冲能吸收，不报警）
        assert_eq!(link_quality(6.0, 58.0, 0.0), LinkQuality::Fair);
        // Fair envelope edges.
        assert_eq!(link_quality(80.0, 80.0, 2.0), LinkQuality::Fair);
        assert_eq!(link_quality(80.1, 80.0, 2.0), LinkQuality::Poor);
        assert_eq!(link_quality(80.0, 80.1, 2.0), LinkQuality::Poor);
        assert_eq!(link_quality(80.0, 80.0, 2.1), LinkQuality::Poor);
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
