import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/palette.dart';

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
    final c = context.palette;
    return IconButton(
      onPressed: () => onChanged(!muted),
      isSelected: muted,
      tooltip: tooltip,
      icon: const Icon(Icons.volume_up_outlined, size: 16),
      selectedIcon: const Icon(Icons.volume_off_outlined, size: 16),
      style: IconButton.styleFrom(
        minimumSize: const Size(Dimens.controlHeight, Dimens.controlHeight),
        maximumSize: const Size(Dimens.controlHeight, Dimens.controlHeight),
        padding: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
          side: BorderSide(
            color: muted ? c.bad.withValues(alpha: 0.24) : c.border,
          ),
        ),
        foregroundColor: muted ? c.bad : c.textSecondary,
        backgroundColor: muted ? c.badBg : c.panel,
        overlayColor: c.hover,
      ),
    );
  }
}
