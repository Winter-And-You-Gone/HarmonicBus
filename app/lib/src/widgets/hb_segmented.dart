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
  const HbSegmentChip({super.key, required this.label, required this.selected});

  final String label;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return Container(
      height: TokTabs.height - TokTabs.pad * 2,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: selected ? c.panel : Colors.transparent,
        borderRadius: BorderRadius.circular(TokTabs.itemRadius),
        border: Border.all(color: selected ? c.border : Colors.transparent),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          fontSize: TokText.labelSmall,
          height: 1.2,
          color: selected ? c.foreground : c.textSecondary,
        ),
      ),
    );
  }
}
