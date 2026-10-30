import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 静音按钮：未静音为普通图标钮，静音后浅红底 + 红图标（rect，不是胶囊）。
class MuteButton extends StatelessWidget {
  const MuteButton({
    super.key,
    required this.muted,
    required this.onChanged,
    this.tooltip,
  });

  final bool muted;
  final ValueChanged<bool> onChanged;

  /// 无障碍提示文案（由页面传入本地化文案）。
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: () => onChanged(!muted),
      isSelected: muted,
      tooltip: tooltip,
      icon: const Icon(Icons.volume_up, size: 16),
      selectedIcon: const Icon(Icons.volume_off, size: 16),
      style: IconButton.styleFrom(
        minimumSize: const Size(Dimens.controlHeight, Dimens.controlHeight),
        maximumSize: const Size(Dimens.controlHeight, Dimens.controlHeight),
        padding: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
          side: BorderSide(
            color: muted
                ? AppColor.bad.withValues(alpha: 0.24)
                : AppColor.border,
          ),
        ),
        foregroundColor: muted ? AppColor.bad : AppColor.textSecondary,
        backgroundColor: muted ? AppColor.badBg : AppColor.panel,
        overlayColor: AppColor.hover,
      ),
    );
  }
}
