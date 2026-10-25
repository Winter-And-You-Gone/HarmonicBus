import 'package:flutter/material.dart';

/// 设计系统：低饱和蓝灰主色、紧凑信息密度（桌面工具软件观感）。
/// 色板/间距/圆角常量集中在此，页面不得自造魔法数。
class AppTheme {
  AppTheme._();

  static const _seed = Color(0xFF46688A);

  static ThemeData light() {
    final scheme = ColorScheme.fromSeed(seedColor: _seed);
    final base = ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    return base.copyWith(
      scaffoldBackgroundColor: scheme.surface,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        scrolledUnderElevation: 1,
        centerTitle: false,
        titleTextStyle: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w600,
          color: scheme.onSurface,
        ),
      ),
      dividerTheme: DividerThemeData(color: scheme.outlineVariant, thickness: 1, space: 1),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      sliderTheme: const SliderThemeData(trackHeight: 4),
    );
  }
}

/// 语义色（低饱和，不随主题切换）：徽章 / 电平条 / 仪表统一取色。
class HbTone {
  HbTone._();

  static const Color ok = Color(0xFF3E7A50);
  static const Color warn = Color(0xFF8A6A2A);
  static const Color bad = Color(0xFFA05050);
  static const Color info = Color(0xFF4A6E96);
  static const Color neutral = Color(0xFF6B6F73);

  /// 电平条渐变：绿 → 黄 → 红（按 -60..0 dBFS 归一化位置）。
  static const List<Color> meter = [ok, warn, bad];
}

/// 间距（逻辑像素，4 的倍数刻度）与圆角。
class Dimens {
  Dimens._();

  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;

  static const double radiusSm = 6;
  static const double radiusMd = 8;
  static const double radiusLg = 12;
}
