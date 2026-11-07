import 'package:flutter/material.dart';

import '../theme/palette.dart';
import '../theme/generated/tokens.g.dart';

/// 分段控件的底槽：ZCode `tabs` 槽——muted(#f0f0f0) 底 + radius 8 + 3px 内边距。
///
/// 只包住 Material [SegmentedButton]，不改其类型（页面与测试仍按
/// SegmentedButton 定位/取状态）；槽内的选中项外观由 [HbSegmentChip] 提供。
class HbSegmentedGroove extends StatelessWidget {
  const HbSegmentedGroove({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return Container(
      padding: const EdgeInsets.all(TokTabs.pad),
      decoration: BoxDecoration(
        color: c.muted,
        borderRadius: BorderRadius.circular(TokTabs.radius),
      ),
      child: child,
    );
  }
}

/// 分段项标签：选中 = 白底 + 1px 描边 + 主文字；未选中 = 透明 + 次文字。
///
/// [SegmentedButton] 的所有分段共享同一条 side（也用作内部分隔线），做不到
/// “只给选中项描边”，因此把描边画在标签自己身上，主题里 side 设 none。
class HbSegmentChip extends StatelessWidget {
  const HbSegmentChip({
    super.key,
    required this.label,
    required this.selected,
    this.subLabel,
  });

  /// 主文案（档位名，如「有线」）。
  final String label;

  /// 可选副文案（延迟值，如「15 ms」）。给了就排成上下两行。
  ///
  /// 四档并排时「有线 · 15」这种单行串在窄屏上会被压成「有线 ·…」；
  /// 拆成两行后每档只需容纳最宽的一个词（Wi-Fi / 稳定），宽度立刻够用。
  final String? subLabel;

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final base = Theme.of(context).textTheme.bodySmall;
    final main = base?.copyWith(
      fontSize: TokText.labelSmall,
      height: 1.2,
      color: selected ? c.foreground : c.textSecondary,
    );
    final sub = base?.copyWith(
      fontSize: TokText.labelSmall - 1,
      height: 1.15,
      color: selected
          ? c.textSecondary
          : c.textSecondary.withValues(alpha: 0.75),
    );
    return Container(
      // 两行时不再固定高度：由内容撑开，槽的高度随之一致（Row 内 stretch 对齐）。
      constraints: const BoxConstraints(
        minHeight: TokTabs.height - TokTabs.pad * 2,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: selected ? c.panel : Colors.transparent,
        borderRadius: BorderRadius.circular(TokTabs.itemRadius),
        border: Border.all(color: selected ? c.border : Colors.transparent),
      ),
      child: subLabel == null
          ? Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: main,
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: main,
                ),
                Text(
                  subLabel!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: sub,
                ),
              ],
            ),
    );
  }
}
