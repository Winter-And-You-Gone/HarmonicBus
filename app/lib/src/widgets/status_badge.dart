import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 徽章语气：ok/warn/bad 对应语义色，info 强调链路过程态，neutral 弱化展示。
enum BadgeTone { ok, warn, bad, info, neutral }

extension BadgeToneColor on BadgeTone {
  /// 文字与圆点色（深色前景）。
  Color get color => switch (this) {
    BadgeTone.ok => AppColor.ok,
    BadgeTone.warn => AppColor.warn,
    BadgeTone.bad => AppColor.bad,
    BadgeTone.info => AppColor.info,
    BadgeTone.neutral => AppColor.neutral,
  };

  /// 极淡底色。
  Color get background => switch (this) {
    BadgeTone.ok => AppColor.okBg,
    BadgeTone.warn => AppColor.warnBg,
    BadgeTone.bad => AppColor.badBg,
    BadgeTone.info => AppColor.infoBg,
    BadgeTone.neutral => AppColor.neutralBg,
  };
}

/// 状态徽章：小圆角 rect 标签（radius 4），浅底 + 深字，不是胶囊。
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
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: tone.background,
        borderRadius: BorderRadius.circular(Dimens.radiusSm),
        border: Border.all(color: color.withValues(alpha: 0.16)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              fontSize: 11,
              fontWeight: FontWeight.w400,
              color: color,
              height: 1.25,
            ),
          ),
        ],
      ),
    );
  }
}
