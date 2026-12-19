//! PI drift controller and rubato SincFixedIn resampler builder.

use rubato::{SincFixedIn, SincInterpolationParameters, SincInterpolationType, WindowFunction};

use super::{CHUNK_FRAMES, INTEG_GATE_MS, INTEG_LIMIT, KI, KP, RATIO_MAX, RATIO_MIN};

/// PI 控制器：输出重采样比率（1.0±1% 钳位；下限受 rubato 倒数域约束）。
pub(super) struct DriftCtrl {
    pub(super) integ: f64,
}

impl DriftCtrl {
    pub(super) fn new() -> Self {
        Self { integ: 0.0 }
    }

    /// err_ms：目标水位−实际水位（契约 §3 的误差方向，ms）。
    /// ff_ppm：漂移前馈（发送采集钟↔接收钟速率差的中位数估计）；I 项只需
    /// 修 DAC↔系统钟残差与估计偏差，跨设备大漂移不再依赖慢积分。
    /// 水位低于目标 → 正误差 → ratio > 1 → 固定输出需求下每回调消耗的输入帧
    /// 变少（D/r）→ 水位回升。注意 pull 型拓扑里比率符号与"输出端速率可变"的
    /// 推型拓扑相反。
    pub(super) fn update(&mut self, err_ms: f32, dt_s: f32, ff_ppm: f32) -> f64 {
        let err = err_ms as f64;
        if err.abs() <= INTEG_GATE_MS {
            self.integ = (self.integ + err * dt_s as f64).clamp(-INTEG_LIMIT, INTEG_LIMIT);
        }
        let u = ff_ppm as f64 * 1.0e-6 + KP * err + KI * self.integ;
        // 钳合成的比率而不是钳 u：0.99 < 1/1.01，钳 u 会让下半侧越出 rubato 倒数域。
        (1.0 + u).clamp(RATIO_MIN, RATIO_MAX)
    }

    pub(super) fn reset(&mut self) {
        self.integ = 0.0;
    }
}

pub(super) fn build_resampler() -> SincFixedIn<f32> {
    let params = SincInterpolationParameters {
        sinc_len: 64,
        f_cutoff: rubato::calculate_cutoff(64, WindowFunction::BlackmanHarris2),
        interpolation: SincInterpolationType::Cubic,
        oversampling_factor: 128,
        window: WindowFunction::BlackmanHarris2,
    };
    // max_relative 1.01 → 允许比率 [1/1.01, 1.01]（倒数域），覆盖钳位域
    // [RATIO_MIN, RATIO_MAX]。
    SincFixedIn::<f32>::new(1.0, 1.01, params, CHUNK_FRAMES, 2)
        .expect("resampler params are constant-valid")
}
