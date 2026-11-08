import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';

/// 徽章语气：ok/warn/bad 对应语义色，info 强调链路过程态，neutral 弱化展示。
enum BadgeTone { ok, warn, bad, info, neutral }

extension BadgeToneColor on BadgeTone {
  /// 文字色（深色前景）。语义色随明暗主题变化，所以必须从 [HbPalette] 取。
  Color color(HbPalette c) => switch (this) {
    BadgeTone.ok => c.ok,
    BadgeTone.warn => c.warn,
    BadgeTone.bad => c.bad,
    BadgeTone.info => c.info,
    BadgeTone.neutral => c.neutral,
  };

  /// 极淡底色。
  Color background(HbPalette c) => switch (this) {
    BadgeTone.ok => c.okBg,
    BadgeTone.warn => c.warnBg,
    BadgeTone.bad => c.badBg,
    BadgeTone.info => c.infoBg,
    BadgeTone.neutral => c.neutralBg,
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
    final c = context.palette;
    final color = tone.color(c);
    return Container(
      height: TokBadge.height,
      padding: const EdgeInsets.symmetric(
        horizontal: TokBadge.padX,
        vertical: TokBadge.padY,
      ),
      decoration: BoxDecoration(
        color: tone.background(c),
        borderRadius: BorderRadius.circular(Dimens.radiusFull),
        // 描边浓度来自令牌（badge.borderAlpha，当前 0 = 无描边）。此前硬编码
        // 0.16，与令牌脱节，也和鸿蒙端（按令牌生成、无描边）不一致。
        border: TokBadge.borderAlpha > 0
            ? Border.all(color: color.withValues(alpha: TokBadge.borderAlpha))
            : null,
      ),
      // 不要用 Container.alignment：它等价于 Align(widthFactor: null)，在
      // 有界约束下会把容器撑满整行（Wrap/Expanded 里徽章会变成一条长条）。
      // Center 加 widthFactor/heightFactor = 1 才是"按内容收缩 + 文字居中"。
      child: Center(
        widthFactor: 1,
        heightFactor: 1,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: TokBadge.font,
            fontWeight: AppTheme.weightStrong,
            fontFamily: AppTheme.fontFamilyStrong,
            color: color,
            height: 1.2,
          ),
        ),
      ),
    );
  }
}
