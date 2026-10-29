import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 徽章语气：ok/warn/bad 对应语义色，info 强调链路过程态，neutral 弱化展示。
enum BadgeTone { ok, warn, bad, info, neutral }

extension BadgeToneColor on BadgeTone {
  Color get color => switch (this) {
        BadgeTone.ok => HbTone.ok,
        BadgeTone.warn => HbTone.warn,
        BadgeTone.bad => HbTone.bad,
        BadgeTone.info => HbTone.info,
        BadgeTone.neutral => HbTone.neutral,
      };
}

/// 状态徽章：圆点 + 11px 加粗短文案的紧凑药丸。
class StatusBadge extends StatelessWidget {
  const StatusBadge({
    super.key,
    required this.label,
    this.tone = BadgeTone.neutral,
  });

  final String label;
  final BadgeTone tone;

  @override
  Widget build(BuildContext context) {
    final color = tone.color;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: color,
              letterSpacing: 0.1,
            ),
          ),
        ],
      ),
    );
  }
}
