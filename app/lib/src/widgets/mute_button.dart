import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 静音按钮：未静音为普通图标钮，静音后填充红色语义色。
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
      icon: const Icon(Icons.volume_up),
      selectedIcon: const Icon(Icons.volume_off),
      style: muted
          ? IconButton.styleFrom(
              foregroundColor: HbTone.bad,
              backgroundColor: HbTone.bad.withValues(alpha: 0.16),
            )
          : null,
    );
  }
}
