import 'package:flutter/material.dart';

import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';

/// 表单控件（输入框 / 下拉框触发器）共用的外框语言。
///
/// 抽出来只有一个目的：**输入框和下拉框不可能长得不一样**。ZCode 里两者
/// 都是 `size=lg`：`h-8 rounded-lg border bg-input`，描边 1px、圆角 8。
/// 以前输入框走 `InputDecorationTheme`、下拉框走自己的 `Container`，两套
/// 内边距算法各自为政，才会出现"调好一个另一个又不对"。
///
/// 颜色从 [HbPalette] 取（不是 `AppColor` 常量），所以暗色主题下自动跟随。
BoxDecoration hbControlDecoration({
  required HbPalette palette,
  required Color borderColor,
}) => BoxDecoration(
  color: palette.input,
  borderRadius: BorderRadius.circular(TokControl.radius),
  border: Border.all(color: borderColor, width: 1),
);

/// 控件描边状态机（完全照 ZCode `input` 变体）：
///
/// * 默认 `border`
/// * 悬停 / 聚焦 / 展开 → `border-hover`——**不是**品牌蓝，
///   zai-light 里 `input-border-focused` 就等于 `border-hover`
/// * 禁用 → 仍是 `border`，整体 `opacity-50`，不换色
Color hbControlBorderColor({
  required HbPalette palette,
  required bool enabled,
  required bool hovered,
  required bool active,
}) {
  if (!enabled) return palette.border;
  return (hovered || active) ? palette.borderHover : palette.border;
}
