import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';

/// 徽章语气：ok/warn/bad 对应语义色，info 强调链路过程态，neutral 弱化展示。
enum BadgeTone { ok, warn, bad, info, neutral }

extension BadgeToneColor on BadgeTone {
  /// 文字色（深色前景）。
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

/// 状态徽章：ZCode `badge` —— **胶囊**（rounded-full）、高 20、横向内边距 8、
/// 字号 10（text-ui-xs）、字重 500（本项目映射 700）、**没有圆点**。
///
/// 旧版是"圆角矩形 + 圆点"，与 ZCode 源码不符，这里按源码改正。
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
      height: TokBadge.height,
      padding: const EdgeInsets.symmetric(
        horizontal: TokBadge.padX,
        vertical: TokBadge.padY,
      ),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: tone.background,
        borderRadius: BorderRadius.circular(Dimens.radiusFull),
        border: Border.all(color: color.withValues(alpha: 0.16)),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: TokBadge.font,
          fontWeight: AppTheme.weightStrong,
          color: color,
          height: 1.2,
        ),
      ),
    );
  }
}
