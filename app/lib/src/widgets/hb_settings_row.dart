import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';

/// 设置项分组：**分组标题/描述在卡片外面**，卡片里只有行。
///
/// 版式照 ZCode 设置页实拍（2x 截图量得）：
/// ```
/// 界面设置                       ← 16px / 700 / 正文色（卡片外）
/// 设置应用主题和界面文字大小。     ← 14px / 60% 前景色（卡片外）
/// ┌───────────────────────────┐
/// │ 界面主题          [🌙 深色] │  ← 行，首行无上边框
/// ├───────────────────────────┤
/// │ 界面字号           [14 px] │
/// └───────────────────────────┘
/// ```
/// 卡片本体 `rounded-xl border bg-card py-0`，每行 `px-4 py-3`。
/// 标题**不要**放进卡片里——ZCode 的分组标题始终在卡片外侧。
class HbSettingsGroup extends StatelessWidget {
  const HbSettingsGroup({
    super.key,
    this.title,
    this.description,
    required this.children,
  });

  /// 分组标题（卡片外）。为空则不画。
  final String? title;

  /// 分组描述（标题下方、卡片外）。
  final String? description;

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final title = this.title;
    final description = this.description;
    final hasHeader =
        (title != null && title.isNotEmpty) ||
        (description != null && description.isNotEmpty);

    final card = Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(Dimens.radiusXl),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );

    if (!hasHeader) return card;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (title != null && title.isNotEmpty)
          Text(
            title,
            style: TextStyle(
              fontSize: TokText.headlineMedium,
              letterSpacing: AppTheme.trackingFor(TokText.headlineMedium),
              fontWeight: AppTheme.weightStrong,
              fontFamily: AppTheme.fontFamilyStrong,
              color: c.foreground,
              height: 1.2,
            ),
          ),
        if (description != null && description.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              description,
              style: TextStyle(
                fontSize: TokText.bodyMedium,
                letterSpacing: AppTheme.trackingFor(TokText.bodyMedium),
                height: 24 / TokText.bodyMedium,
                color: c.foregroundSubtle,
              ),
            ),
          ),
        const SizedBox(height: 16),
        card,
      ],
    );
  }
}

/// 一行设置项：**左侧标题 + 描述，右侧控件**（ZCode `SettingsRow`）。
///
/// 关键规格（源码 `grid-cols-[minmax(0,1fr)_192px] gap-4 items-center`）：
/// * 左列弹性、右列固定 [controlWidth]（默认 192），控件在右列内右对齐；
/// * 标题 `text-ui-base font-medium text-foreground` → 14 / 500 / 正文色；
/// * 描述 `mt-1 text-ui-base leading-6 text-foreground-subtle` → 14 / 行高 24 / 60%；
/// * 行内边距 `px-4 py-3`（16 / 12），除首行外顶部有 1px 分隔线。
class HbSettingsRow extends StatelessWidget {
  const HbSettingsRow({
    super.key,
    required this.title,
    this.description,
    this.control,
    this.controlWidth = TokSettings.controlWidth,
    this.isFirst = false,
    this.detail,
    this.minControlWidth = 140,
  });

  final String title;
  final String? description;

  /// 右侧控件。为空时整行只有文字（用于纯说明行）。
  final Widget? control;

  /// 右列宽度；ZCode 默认 192，`controlLayout="wide"` 时 280。
  final double controlWidth;

  /// 右列能被压到的最小宽度。
  ///
  /// 窄屏时不堆叠、改为收窄控件列；但不能无限缩——
  /// 三档分段控件压到 200dp 以下就会变成「有…」「Wi-…」「稳…」。
  /// 所以每类控件自报一个下限：输入框 140，分段控件 240。
  /// 连「标签下限 + 这个下限」都放不下时，这一行才堆叠。
  final double minControlWidth;

  final bool isFirst;

  /// 行下方整宽区域（ZCode 的 `detail`），用于日志块这类大块内容。
  final Widget? detail;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final description = this.description;
    final control = this.control;
    final detail = this.detail;

    final label = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: TokText.bodyMedium,
            letterSpacing: AppTheme.trackingFor(TokText.bodyMedium),
            fontWeight: AppTheme.weightMedium,
            color: c.foreground,
            height: 1.2,
          ),
        ),
        if (description != null && description.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              description,
              style: TextStyle(
                fontSize: TokText.bodyMedium,
                letterSpacing: AppTheme.trackingFor(TokText.bodyMedium),
                // ZCode: `leading-6` = 24px → 24/14 ≈ 1.714
                height: 24 / TokText.bodyMedium,
                color: c.foregroundSubtle,
              ),
            ),
          ),
      ],
    );

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: TokSettings.rowPadX,
        vertical: TokSettings.rowPadY,
      ),
      decoration: BoxDecoration(
        border: isFirst
            ? null
            : Border(top: BorderSide(color: c.border, width: 1)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // 永远不堆叠：标题在左、控件在右，宽度不够时**收窄控件列**，
          // 而不是把整行改成上下堆叠。
          //
          // 之前照搬 ZCode 的 `grid-cols-1 sm:grid-cols-[1fr_280px]`，窄屏会变成
          // 单列堆叠；实际看下来输入框占满整行、每项占两行，
          // 卡片被拉得很长，与设计意图不符。改为保持两列：
          // 左列最少保留 [minLabelWidth]，余下全给右列。
          const minLabelWidth = 96.0;
          final available = constraints.maxWidth - TokSettings.columnGap;
          // 只有连「标签下限 + 控件下限」都放不下时才堆叠。
          final stacked = available < minLabelWidth + minControlWidth;
          final fitted = available - minLabelWidth;
          final effectiveControlWidth = fitted > controlWidth
              ? controlWidth
              : (fitted < minControlWidth ? minControlWidth : fitted);
          final body = stacked
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    label,
                    const SizedBox(height: 8),
                    SizedBox(width: double.infinity, child: control),
                  ],
                )
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(child: label),
                    const SizedBox(width: TokSettings.columnGap),
                    SizedBox(
                      width: effectiveControlWidth,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: control,
                      ),
                    ),
                  ],
                );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              body,
              if (detail != null)
                Padding(
                  padding: const EdgeInsets.only(top: TokSettings.detailGap),
                  child: detail,
                ),
            ],
          );
        },
      ),
    );
  }
}
