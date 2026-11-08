//! Bridged 链路质量打分（frb 导入壳）。
//!
//! 实现本体在 [`crate::quality`]（crate 根，纯函数、无 frb 依赖）：
//! HarmonyOS 的 C ABI `hb_link_score` 直接调本体，公式只有一份。
//! 这里保持 `crate::api::quality::link_score` 的路径与签名不变，
//! flutter_rust_bridge codegen 的 Dart 侧不受影响。

/// 链路质量分（0–100，越高越好）。语义见 [`crate::quality`] 模块文档。
#[flutter_rust_bridge::frb(sync)]
pub fn link_score(rtt_ms: f32, jitter_ms: f32, loss_pct: f32) -> u32 {
    crate::quality::link_score(rtt_ms, jitter_ms, loss_pct)
}
