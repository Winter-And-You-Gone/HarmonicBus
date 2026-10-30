import 'package:flutter/material.dart';

import '../theme/palette.dart';
import '../theme/generated/tokens.g.dart';

/// 统一卡片：ZCode `card`——白底 + 1px 描边 + radius 12 + 内边距 16，无阴影。
/// [onTap] 非空时整卡可点（带水波纹）。
class HbCard extends StatelessWidget {
  const HbCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(TokCard.pad),
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(TokCard.radius),
      side: BorderSide(color: c.border),
    );
    final content = Padding(padding: padding, child: child);
    return Material(
      color: c.card,
      shape: shape,
      // 显式 0：避免 Material 在浅色主题上叠投影（ZCode 无阴影）。
      elevation: 0,
      child: onTap == null
          ? content
          : InkWell(customBorder: shape, onTap: onTap, child: content),
    );
  }
}
