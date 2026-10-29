import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 统一卡片：白底 + 1px 描边 + radius 8，无阴影（ZCode 浅色主题靠描边分层）。
/// [onTap] 非空时整卡可点（带水波纹）。
class HbCard extends StatelessWidget {
  const HbCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(Dimens.md),
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(Dimens.radiusLg),
      side: const BorderSide(color: AppColor.border),
    );
    final content = Padding(padding: padding, child: child);
    return Material(
      color: AppColor.card,
      shape: shape,
      // 显式 0：避免 Material 在浅色主题上叠投影（ZCode 无阴影）。
      elevation: 0,
      child: onTap == null
          ? content
          : InkWell(customBorder: shape, onTap: onTap, child: content),
    );
  }
}
