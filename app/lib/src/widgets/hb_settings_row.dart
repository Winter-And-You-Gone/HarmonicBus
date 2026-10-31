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
  });

  final String title;
  final String? description;

  /// 右侧控件。为空时整行只有文字（用于纯说明行）。
  final Widget? control;

  /// 右列宽度；ZCode 默认 192，`controlLayout="wide"` 时 280。
  final double controlWidth;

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
          // 响应式：宽度不够「左列 + 间距 + 控件列」时改成上下堆叠。
          // ZCode 的 wide 变体就是 `grid-cols-1 sm:grid-cols-[1fr_280px]`——
          // 窄屏单列，否则右列固定宽会把整行挤爆（360dp 下曾溢出 74px）。
          const minLabelWidth = 140.0;
          final stacked =
              constraints.maxWidth <
              controlWidth + TokSettings.columnGap + minLabelWidth;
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
                      width: controlWidth,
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
