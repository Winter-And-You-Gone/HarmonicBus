//! Link-quality scoring for the UI status badge (0–100, higher is better).
//!
//! Pure function: the UI feeds the latest 1 Hz measurements and renders the
//! returned score. No session state, no I/O — trivially unit-tested.
//!
//! 本体放在 crate 根而不是 `api/`：Flutter（frb）与 HarmonyOS（C ABI
//! `hb_link_score`）共用这一份公式，而 `api` 模块在 OHOS 目标下整体被裁。
//! `api/quality.rs` 只保留 frb 导入壳；公式不允许在任何 UI 侧复写。
//!
//! # 为什么是分数而不是三档
//!
//! 三档（好/中/差）颗粒度太粗：现场一条听感完全正常的链路，因为抖动长期在
//! 16 ms 而「好」的门槛是 8 ms，永远显示「中」，一次突发又直接跳「差」，
//! 和耳朵对不上（2026-11-08 反馈）。分数能把「还行」和「勉强」区分开，
//! 也便于用户看到趋势。
//!
//! # 打分口径（分数回答的是「会不会听到问题」）
//!
//! 抖动本身由接收端的抖动缓冲吸收：目标 40 ms（Wi-Fi 档）时，几十毫秒的
//! 到达抖动只是被缓冲吃掉，听感完好。所以抖动分在 35 ms 以内给满分，
//! 之后随超出量衰减；丢包在 PCM v1（无 PLC）下最难听，权重最高；
//! RTT 只影响端到端延迟、不影响连续性，权重最低。
//!
//! 满分 = 100（有线/近距离 5 GHz 的典型值），0 分 = 必然听得出来。

/// 抖动满分线（ms）：40 ms 目标水位能吸收的量。
const JITTER_FREE_MS: f32 = 35.0;
/// 抖动衰减到 30 分的拐点（ms）。
const JITTER_BAD_MS: f32 = 150.0;
/// 抖动归零线（ms）。
const JITTER_ZERO_MS: f32 = 300.0;
/// 丢包满分线（%）：PCM 无 PLC，高于此已偶有可听咔哒。
const LOSS_FREE_PCT: f32 = 0.1;
/// 丢包掉到 60 分的点（%）。
const LOSS_FAIR_PCT: f32 = 2.0;
/// 丢包归零线（%）。
const LOSS_ZERO_PCT: f32 = 5.0;
/// RTT 满分线（ms，往返）：留足采集/播放预算。
const RTT_FREE_MS: f32 = 30.0;
/// RTT 掉到 70 分的点（ms）。
const RTT_FAIR_MS: f32 = 80.0;
/// RTT 归零线（ms）。
const RTT_ZERO_MS: f32 = 200.0;

/// 分档文案门槛：≥80 优秀、≥60 良好、≥40 一般、其余差。
pub const SCORE_GOOD: u32 = 80;
pub const SCORE_FAIR: u32 = 60;
pub const SCORE_POOR: u32 = 40;

/// 线性插值：`x` 从 `x0`（得 `y0`）到 `x1`（得 `y1`）。
fn lerp_score(x: f32, x0: f32, y0: f32, x1: f32, y1: f32) -> f32 {
    if x1 <= x0 {
        return y1;
    }
    let t = ((x - x0) / (x1 - x0)).clamp(0.0, 1.0);
    y0 + (y1 - y0) * t
}

/// 抖动的分数贡献（0–100）。
fn jitter_score(jitter_ms: f32) -> f32 {
    if jitter_ms <= JITTER_FREE_MS {
        100.0
    } else if jitter_ms <= JITTER_BAD_MS {
        lerp_score(jitter_ms, JITTER_FREE_MS, 100.0, JITTER_BAD_MS, 30.0)
    } else {
        lerp_score(jitter_ms, JITTER_BAD_MS, 30.0, JITTER_ZERO_MS, 0.0)
    }
}

/// 丢包的分数贡献（0–100）。PCM v1 无 PLC，权重最高。
fn loss_score(loss_pct: f32) -> f32 {
    if loss_pct <= LOSS_FREE_PCT {
        100.0
    } else if loss_pct <= LOSS_FAIR_PCT {
        lerp_score(loss_pct, LOSS_FREE_PCT, 100.0, LOSS_FAIR_PCT, 60.0)
    } else {
        lerp_score(loss_pct, LOSS_FAIR_PCT, 60.0, LOSS_ZERO_PCT, 0.0)
    }
}

/// RTT 的分数贡献（0–100）。只影响延迟、不影响连续性，权重最低。
fn rtt_score(rtt_ms: f32) -> f32 {
    if rtt_ms <= RTT_FREE_MS {
        100.0
    } else if rtt_ms <= RTT_FAIR_MS {
        lerp_score(rtt_ms, RTT_FREE_MS, 100.0, RTT_FAIR_MS, 70.0)
    } else {
        lerp_score(rtt_ms, RTT_FAIR_MS, 70.0, RTT_ZERO_MS, 0.0)
    }
}

/// 链路质量分（0–100，越高越好）。
///
/// 用**加权几何平均**而不是加权和：任何一项归零（比如 5% 丢包），总分也归零。
/// 加权和会让「一项全坏、两项满分」还拿到 70 分——3% 丢包听感已经很糟，
/// 不可能还算「良好」。指数即权重：抖动 0.55、丢包 0.30、RTT 0.15。
///
/// 非有限值（传感器未就绪 / NaN）返回 0 分，不 panic。
pub fn link_score(rtt_ms: f32, jitter_ms: f32, loss_pct: f32) -> u32 {
    if !rtt_ms.is_finite() || !jitter_ms.is_finite() || !loss_pct.is_finite() {
        return 0;
    }
    let jf = (jitter_score(jitter_ms.max(0.0)) / 100.0).max(0.0);
    let lf = (loss_score(loss_pct.max(0.0)) / 100.0).max(0.0);
    let rf = (rtt_score(rtt_ms.max(0.0)) / 100.0).max(0.0);
    if jf <= 0.0 || lf <= 0.0 || rf <= 0.0 {
        return 0;
    }
    let total = 100.0 * jf.powf(0.55) * lf.powf(0.30) * rf.powf(0.15);
    total.round().clamp(0.0, 100.0) as u32
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn perfect_link_scores_100() {
        assert_eq!(link_score(1.0, 0.5, 0.0), 100);
        assert_eq!(link_score(30.0, 35.0, 0.1), 100);
    }

    #[test]
    fn field_values_match_perception() {
        // 现场稳态：rtt≈6ms、jitter≈16ms、0 丢包 —— 听感正常，应接近满分
        assert_eq!(link_score(6.0, 16.0, 0.0), 100);
        // 突发期 jitter≈58ms：缓冲仍能吸收，只是余量变小
        let burst = link_score(6.0, 58.0, 0.0);
        assert!(
            (85..=95).contains(&burst),
            "突发期应仍在 85–95，实际 {burst}"
        );
        // 严重突发 jitter≈150ms + 1% 丢包：开始可听
        let bad = link_score(6.0, 150.0, 1.0);
        assert!(bad < 70, "严重突发应低于 70，实际 {bad}");
    }

    #[test]
    fn loss_dominates_because_pcm_has_no_plc() {
        // 5% 丢包无论如何都很难听
        assert!(link_score(6.0, 10.0, 5.0) <= 45);
        assert!(link_score(6.0, 10.0, 2.0) < link_score(6.0, 10.0, 0.2));
    }

    #[test]
    fn score_is_monotonic_and_bounded() {
        let mut prev = 101;
        for jitter in [0.0, 10.0, 35.0, 60.0, 120.0, 200.0, 400.0] {
            let s = link_score(6.0, jitter, 0.0);
            assert!(s <= prev, "抖动变大分数不应上升: {jitter} -> {s}");
            prev = s;
        }
        assert_eq!(link_score(6.0, f32::NAN, 0.0), 0);
        assert_eq!(link_score(6.0, 10_000.0, 100.0), 0);
        assert!(link_score(-5.0, -1.0, -0.1) == 100, "负值钳到 0 后应满分");
    }
}
