import 'package:flutter/material.dart';

import '../bridge/api.dart';
import '../util/format.dart';

/// 增益滑条：UI 契约范围 -60..+12 dB，1dB 步进，拖动/悬浮显示格式化标签。
class DbSlider extends StatelessWidget {
  const DbSlider({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final double value;
  final ValueChanged<double>? onChanged;

  @override
  Widget build(BuildContext context) {
    return Slider(
      value: value.clamp(minGainDb, maxGainDb),
      min: minGainDb,
      max: maxGainDb,
      divisions: (maxGainDb - minGainDb).round(),
      label: fmtDb(value),
      onChanged: onChanged,
    );
  }
}
