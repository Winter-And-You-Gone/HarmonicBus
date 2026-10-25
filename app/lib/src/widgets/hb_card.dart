import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 统一卡片：12 圆角 + surfaceContainerLow 底 + outlineVariant 描边。
/// [onTap] 非空时整卡可点（带水波纹）。
class HbCard extends StatelessWidget {
  const HbCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(Dimens.lg),
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(Dimens.radiusLg),
      side: BorderSide(color: scheme.outlineVariant),
    );
    final content = Padding(padding: padding, child: child);
    return Material(
      color: scheme.surfaceContainerLow,
      shape: shape,
      child: onTap == null ? content : InkWell(customBorder: shape, onTap: onTap, child: content),
    );
  }
}
