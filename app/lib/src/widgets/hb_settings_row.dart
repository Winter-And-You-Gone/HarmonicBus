import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';

/// 设置项分组卡片：一行一项，项与项之间用 1px 描边分隔，首项不画。
///
/// 版式照 ZCode `SettingsGroupCard` + `SettingsRow`：
/// 卡片 `rounded-xl border bg-card py-0`，每行 `px-4 py-3`。
class HbSettingsGroup extends StatelessWidget {
  const HbSettingsGroup({super.key, this.title, required this.children});

  /// 卡片标题（ZCode 里是卡片顶部的分组标题）。为空则不画标题行。
  final String? title;

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final title = this.title;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(Dimens.radiusXl),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (title != null && title.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: TokSettings.rowPadX,
                vertical: TokSettings.rowPadY,
              ),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: c.border, width: 1)),
              ),
              child: Text(
                title,
                style: TextStyle(
                  fontSize: TokText.bodyMedium,
                  fontWeight: AppTheme.weightStrong,
                  color: c.foreground,
                  height: 1.2,
                ),
              ),
            ),
          ...children,
        ],
      ),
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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: TokText.bodyMedium,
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
                            // ZCode: `leading-6` = 24px → 24/14 ≈ 1.714
                            height: 24 / TokText.bodyMedium,
                            color: c.foregroundSubtle,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: TokSettings.columnGap),
              SizedBox(
                width: controlWidth,
                child: Align(alignment: Alignment.centerRight, child: control),
              ),
            ],
          ),
          if (detail != null)
            Padding(
              padding: const EdgeInsets.only(top: TokSettings.detailGap),
              child: detail,
            ),
        ],
      ),
    );
  }
}
