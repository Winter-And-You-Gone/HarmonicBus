import 'package:flutter/material.dart';

/// 设计系统：低饱和蓝灰主色、紧凑信息密度（桌面工具软件观感）。
/// 色板/间距/圆角常量集中在此，页面不得自造魔法数。
class AppTheme {
  AppTheme._();

  static const _seed = Color(0xFF46688A);

  /// 全应用统一字体族。Windows 自带的微软雅黑中英文字面完整，避免默认
  /// Segoe UI + 中文回退导致的“同一段文字粗细/字形混杂”。
  ///
  /// 只按名字查系统字体，不打包字体文件（不新增 pubspec assets）。
  static const fontFamily = 'Microsoft YaHei';

  /// 字体族回退：YaHei UI 是雅黑的面板变体，Segoe UI 兜住极端缺字，
  /// sans-serif 让非 Windows 平台走各自的默认无衬线族。
  static const fontFallback = <String>[
    'Microsoft YaHei UI',
    'Segoe UI',
    'sans-serif',
  ];

  /// 等宽展示（日志 / 诊断 / 原始错误）：日志必须等宽才能对齐时间列；
  /// 回退链保证日志里混入的中文不会变成方块。
  static const monoTextStyle = TextStyle(
    fontFamily: 'monospace',
    fontFamilyFallback: <String>[
      'Microsoft YaHei UI',
      'Microsoft YaHei',
      'Segoe UI',
    ],
  );

  static ThemeData light() {
    final scheme = ColorScheme.fromSeed(seedColor: _seed);
    final base = ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      fontFamily: fontFamily,
      fontFamilyFallback: fontFallback,
    );
    final text = _textTheme(base.textTheme);
    return base.copyWith(
      textTheme: text,
      scaffoldBackgroundColor: scheme.surface,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        scrolledUnderElevation: 1,
        centerTitle: false,
        // 显式给的 titleTextStyle 不继承 theme 的 fontFamily，从 textTheme
        // 派生即可保持字体族一致。
        titleTextStyle: text.titleMedium?.copyWith(
          fontSize: 16,
          color: scheme.onSurface,
        ),
      ),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant,
        thickness: 1,
        space: 1,
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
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

  /// 字重层级只在这里定义一次：标题 600、正文 400、辅助 400。辅助色仍由
  /// 页面按语义给（错误/提示/次级色），避免全局 bodySmall 染成一种灰。
  /// 页面仅在语义不同（徽章加粗、错误色）时覆盖单个样式。
  static TextTheme _textTheme(TextTheme base) => base.copyWith(
    headlineSmall: base.headlineSmall?.copyWith(fontWeight: FontWeight.w600),
    titleLarge: base.titleLarge?.copyWith(fontWeight: FontWeight.w600),
    titleMedium: base.titleMedium?.copyWith(fontWeight: FontWeight.w600),
    titleSmall: base.titleSmall?.copyWith(fontWeight: FontWeight.w600),
    labelLarge: base.labelLarge?.copyWith(fontWeight: FontWeight.w600),
    labelMedium: base.labelMedium?.copyWith(fontWeight: FontWeight.w500),
    labelSmall: base.labelSmall?.copyWith(fontWeight: FontWeight.w400),
    bodyLarge: base.bodyLarge?.copyWith(fontWeight: FontWeight.w400),
    bodyMedium: base.bodyMedium?.copyWith(fontWeight: FontWeight.w400),
    bodySmall: base.bodySmall?.copyWith(fontWeight: FontWeight.w400),
  );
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

/// 音频设备下拉框（采集端「本机」卡 / 接收端「运行设置」共用）。
///
/// 首项恒为「默认设备」（值 null = 交给系统选）。持久化的设备名可能已被
/// 拔掉或改名，这时回落到默认项，而不是让 Dropdown 在外层断言失败。
/// 放在设计系统文件里而不是单独的 widget 文件：它是表单控件的标准外观之一，
/// 两个页面的选中态修正逻辑必须只有一份。
class AudioDeviceDropdown extends StatelessWidget {
  const AudioDeviceDropdown({
    super.key,
    required this.label,
    required this.defaultLabel,
    required this.devices,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  final String label;
  final String defaultLabel;

  /// 桥返回的设备友好名（不含「默认设备」项）。
  final List<String> devices;

  /// 当前选中项；null = 默认设备。
  final String? value;

  final ValueChanged<String?> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    // Dropdown 断言要求每个 value 只出现一次：端点友好名理论上唯一，
    // 但重名/空串会让整个页面炸掉，这里先清洗一遍。
    final unique = <String>[];
    for (final device in devices) {
      final name = device.trim();
      if (name.isEmpty || unique.contains(name)) continue;
      unique.add(name);
    }
    final current = value;
    final selected = current != null && unique.contains(current)
        ? current
        : null;
    return DropdownButtonFormField<String?>(
      initialValue: selected,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        DropdownMenuItem<String?>(value: null, child: Text(defaultLabel)),
        for (final device in unique)
          DropdownMenuItem<String?>(
            value: device,
            child: Text(device, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: enabled ? onChanged : null,
    );
  }
}
