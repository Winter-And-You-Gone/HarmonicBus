import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'app_theme.dart';
import 'palette.dart';
import 'generated/tokens.g.dart';

/// 平台相关的控件尺寸（同一份令牌的两种档位）。
///
/// 桌面用鼠标：控件 32 高、字号 13；触摸平台用指头：控件 44 高（Android 的
/// 最小触摸目标）、字号放大一档。**所有**自绘控件（输入框、下拉框、按钮、
/// 导航项）都从这里取尺寸，不要各自写死——这就是"同一种控件在两页之间长得
/// 不一样"的根治办法。
class HbMetrics {
  const HbMetrics._(this.touch);

  factory HbMetrics.of(BuildContext context) =>
      HbMetrics._(AppTheme.isTouchPlatform(Theme.of(context).platform));

  /// 是否触摸平台（决定用移动档位）。
  final bool touch;

  double get fieldHeight =>
      touch ? TokControl.fieldHeightMobile : TokControl.fieldHeight;

  double get fieldPadX =>
      touch ? TokControl.fieldPadXMobile : TokControl.fieldPadX;

  double get fieldPadY =>
      touch ? TokControl.fieldPadYMobile : TokControl.fieldPadY;

  double get fieldFont =>
      touch ? TokControl.fieldFontMobile : TokControl.fieldFont;

  double get fieldLabelFont =>
      touch ? TokControl.fieldLabelFontMobile : TokControl.fieldLabelFont;

  double get fieldHintFont =>
      touch ? TokControl.fieldHintFontMobile : TokControl.fieldHintFont;

  double get buttonHeight =>
      touch ? TokControl.buttonHeightMobile : TokControl.buttonHeight;

  /// 下拉项高度：ZCode 是 min-h-7(28) 由行高撑开，实际高度 = 字号×1.625 + 上下
  /// 内边距；按同一公式算，不要把它写死成 28。
  double get selectItemHeight {
    final text = selectItemFont * TokSelect.itemLineHeight;
    return math.max(selectItemMinHeight, text + TokSelect.itemPadY * 2);
  }

  double get selectItemMinHeight =>
      touch ? TokSelect.itemMinHeightMobile : TokSelect.itemMinHeight;

  double get selectItemFont =>
      touch ? TokSelect.itemFontMobile : TokSelect.itemFont;

  double get selectItemPadX => TokSelect.itemPadX;

  double get selectMenuPadY => TokSelect.panelPad;

  double get selectMenuRadius => TokSelect.panelRadius;

  double get selectMenuMaxHeight => TokSelect.panelMaxHeight;

  double get selectChevronSize => TokSelect.chevronSize;

  double get navItemHeight =>
      touch ? TokNav.itemHeightMobile : TokNav.itemHeight;

  double get navIconSize => touch ? TokNav.iconSizeMobile : TokNav.iconSize;

  double get navLabelFont => touch ? TokNav.labelFontMobile : TokNav.labelFont;

  double get tapTarget => TokControl.tapTargetMin;

  /// 表单控件统一文本样式（输入框、下拉框共用）。
  ///
  /// 关于"文字纵向居中"：不要用 `height` / `strutStyle` / `leadingDistribution`
  /// 去"算"中心，也不要用 `textAlignVertical: center`——实测那三组分别偏上
  /// 2px、偏下 5px、偏下 6px，而 `textAlignVertical.center` 配 `isCollapsed`
  /// 会把文字直接压到框底（这是 v1.6.1 "文字不居中"的真凶）。
  ///
  /// 稳定做法：`isCollapsed` + 默认对齐（Container 的 centerLeft），此时
  /// 行盒自然居中，只剩中文基线造成的 2px 偏上，用
  /// [fieldOpticalBottomOffset] 补掉。
  TextStyle fieldTextStyle(BuildContext context) => TextStyle(
    fontSize: fieldFont,
    fontWeight: AppTheme.weightRegular,
    color: context.palette.foreground,
    height: 1.2,
    letterSpacing: AppTheme.trackingFor(fieldFont),
  );

  /// 控件内文字的光学补偿：**加在下内边距**上，居中后整体上移 1/2。
  /// 4 → 视觉上移 2px，抵消中文基线偏上（实测 10/6 的不对称）。
  double get fieldOpticalBottomOffset => 4;

  /// 字段标签（ZCode `SettingsPageParts` 的 `text-ui-base font-medium
  /// text-foreground`）：14px / 500 / 正文色，不是 13px 的次要灰。
  TextStyle fieldLabelStyle(BuildContext context) => TextStyle(
    fontSize: fieldLabelFont,
    fontWeight: AppTheme.weightMedium,
    color: context.palette.foreground,
    height: 1.2,
    letterSpacing: AppTheme.trackingFor(fieldLabelFont),
  );
}
