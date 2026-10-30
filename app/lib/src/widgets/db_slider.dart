import 'package:flutter/material.dart';

import '../bridge/api.dart';
import '../util/format.dart';
import '../theme/app_theme.dart';
import '../theme/palette.dart';

/// 增益滑条：UI 契约范围 -60..+12 dB，1dB 步进，拖动/悬浮显示格式化标签。
///
/// 视觉：2–4px 细轨 + 12px 圆形滑块，主色是前景黑（不是蓝色）。
class DbSlider extends StatelessWidget {
  const DbSlider({super.key, required this.value, required this.onChanged});

  final double value;
  final ValueChanged<double>? onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: 3,
        activeTrackColor: c.foreground,
        inactiveTrackColor: c.track,
        disabledActiveTrackColor: c.disabledText,
        disabledInactiveTrackColor: c.track,
        thumbColor: c.foreground,
        disabledThumbColor: c.textTertiary,
        overlayColor: c.hover,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
        trackShape: const RoundedRectSliderTrackShape(),
        valueIndicatorColor: c.foreground,
        valueIndicatorTextStyle: TextStyle(
          fontSize: 11,
          color: c.onBrand,
          fontFamily: AppTheme.fontFamily,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 6),
      ),
      child: Slider(
        value: value.clamp(minGainDb, maxGainDb),
        min: minGainDb,
        max: maxGainDb,
        divisions: (maxGainDb - minGainDb).round(),
        label: fmtDb(value),
        onChanged: onChanged,
      ),
    );
  }
}
