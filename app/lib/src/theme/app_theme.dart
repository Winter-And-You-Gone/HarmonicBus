import 'package:flutter/material.dart';

/// ZCode 复刻设计系统：中性灰阶 + 1px 描边分层，几乎不用彩色。
///
/// 令牌来源：`docs/zcode-ui-reference.md`（从 ZCode 真实样式表提取）。
/// 页面不得自造色值/圆角/间距，全部从这里取。
class AppTheme {
  AppTheme._();

  /// 全应用统一字体族。Windows 自带的微软雅黑中英文字面完整，避免默认
  /// Segoe UI + 中文回退导致的“同一段文字粗细/字形混杂”。
  ///
  /// 只按名字查系统字体，不打包字体文件（不新增 pubspec assets）。
  static const fontFamily = 'Microsoft YaHei';

  /// 字重只有两档，且都落在微软雅黑的**真实字面**上。
  ///
  /// 雅黑只有 Regular(400) 与 Bold(700)。此前用 w500/w600，引擎会把它们
  /// 分别吸附到 400/700 两个不同字面，于是同一页相邻文字时粗时细，看起来
  /// 像"字体不适配"。全应用只用这两档后，粗细完全由字面决定，没有中间态
  /// 的伪半粗，也不会出现同一段文字里部分字重不同。
  static const weightRegular = FontWeight.w400;
  static const weightStrong = FontWeight.w700;

  /// 等宽展示（日志 / 诊断 / 原始错误）：日志必须等宽才能对齐时间列。
  /// 不指定中文回退族——缺字交给引擎默认回退，避免正文与日志用两套字面。
  static const monoTextStyle = TextStyle(fontFamily: 'monospace');

  static ThemeData light() {
    const scheme = ColorScheme(
      brightness: Brightness.light,
      // primary 就是“主文字/主按钮”的黑：ZCode 浅色主题不用品牌蓝做按钮。
      primary: AppColor.foreground,
      onPrimary: AppColor.onBrand,
      primaryContainer: AppColor.sidebar,
      onPrimaryContainer: AppColor.foreground,
      secondary: AppColor.textSecondary,
      onSecondary: AppColor.onBrand,
      secondaryContainer: AppColor.sidebar,
      onSecondaryContainer: AppColor.foreground,
      tertiary: AppColor.chartBuffer,
      onTertiary: AppColor.onBrand,
      tertiaryContainer: AppColor.accent,
      onTertiaryContainer: AppColor.foreground,
      error: AppColor.destructive,
      onError: AppColor.onBrand,
      errorContainer: AppColor.badBg,
      onErrorContainer: AppColor.destructive,
      surface: AppColor.background,
      onSurface: AppColor.foreground,
      surfaceDim: AppColor.sidebar,
      surfaceBright: AppColor.panel,
      surfaceContainerLowest: AppColor.panel,
      surfaceContainerLow: AppColor.panel,
      surfaceContainer: AppColor.background,
      surfaceContainerHigh: AppColor.sidebar,
      surfaceContainerHighest: AppColor.surface,
      onSurfaceVariant: AppColor.textSecondary,
      outline: AppColor.borderHover,
      outlineVariant: AppColor.border,
      shadow: Color(0xFF000000),
      scrim: Color(0xFF000000),
      inverseSurface: AppColor.foreground,
      onInverseSurface: AppColor.background,
      inversePrimary: AppColorDark.brand,
      surfaceTint: Colors.transparent,
    );

    final base = ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      fontFamily: fontFamily,
      scaffoldBackgroundColor: AppColor.background,
      hoverColor: AppColor.hover,
      highlightColor: AppColor.hover,
      splashColor: AppColor.hover,
      dividerColor: AppColor.border,
    );
    final text = _textTheme(base.textTheme);

    return base.copyWith(
      textTheme: text,
      primaryTextTheme: text,
      canvasColor: AppColor.panel,
      cardColor: AppColor.panel,
      appBarTheme: AppBarTheme(
        backgroundColor: AppColor.header,
        foregroundColor: AppColor.foreground,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: text.titleMedium,
      ),
      cardTheme: CardThemeData(
        color: AppColor.panel,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusLg),
          side: const BorderSide(color: AppColor.border),
        ),
      ),
      dividerTheme: const DividerThemeData(
        color: AppColor.border,
        thickness: 1,
        space: 1,
      ),
      iconTheme: const IconThemeData(
        color: AppColor.textSecondary,
        size: 18,
      ),
      listTileTheme: ListTileThemeData(
        dense: true,
        iconColor: AppColor.textSecondary,
        textColor: AppColor.foreground,
        contentPadding: const EdgeInsets.symmetric(horizontal: Dimens.sm),
        minVerticalPadding: 4,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        filled: true,
        fillColor: AppColor.input,
        constraints: const BoxConstraints(minHeight: 32),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 7,
        ),
        // 标签浮到 1px 描边缺口里（isDense + 小内边距维持 ~34px 高度），
        // 聚焦时只加深描边，没有 Material 的蓝色光晕。
        floatingLabelBehavior: FloatingLabelBehavior.auto,
        floatingLabelStyle: const TextStyle(
          fontSize: 11,
          color: AppColor.textSecondary,
          fontWeight: FontWeight.w400,
        ),
        hintStyle: const TextStyle(
          fontSize: 13,
          color: AppColor.textTertiary,
          fontWeight: FontWeight.w400,
        ),
        labelStyle: const TextStyle(
          fontSize: 13,
          color: AppColor.textTertiary,
          fontWeight: FontWeight.w400,
        ),
        border: _inputBorder(AppColor.border),
        enabledBorder: _inputBorder(AppColor.border),
        disabledBorder: _inputBorder(AppColor.border),
        focusedBorder: _inputBorder(AppColor.borderHover),
        errorBorder: _inputBorder(AppColor.destructive),
        focusedErrorBorder: _inputBorder(AppColor.destructive),
      ),
      textSelectionTheme: const TextSelectionThemeData(
        cursorColor: AppColor.foreground,
        selectionColor: AppColor.selection,
        selectionHandleColor: AppColor.brand,
      ),
      filledButtonTheme: FilledButtonThemeData(style: _filledButtonStyle()),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: _outlinedButtonStyle(),
      ),
      textButtonTheme: TextButtonThemeData(style: _textButtonStyle()),
      iconButtonTheme: IconButtonThemeData(style: _iconButtonStyle()),
      segmentedButtonTheme: _segmentedButtonTheme(),
      sliderTheme: const SliderThemeData(
        trackHeight: 3,
        activeTrackColor: AppColor.foreground,
        inactiveTrackColor: AppColor.surface,
        disabledActiveTrackColor: AppColor.textTertiary,
        disabledInactiveTrackColor: AppColor.surface,
        thumbColor: AppColor.foreground,
        disabledThumbColor: AppColor.textTertiary,
        overlayColor: AppColor.hover,
        thumbShape: RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: RoundSliderOverlayShape(overlayRadius: 12),
        trackShape: RoundedRectSliderTrackShape(),
        valueIndicatorColor: AppColor.foreground,
        valueIndicatorTextStyle: TextStyle(
          fontSize: 11,
          color: AppColor.onBrand,
          fontFamily: fontFamily,
        ),
        showValueIndicator: ShowValueIndicator.onlyForDiscrete,
        padding: EdgeInsets.symmetric(horizontal: 8),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? AppColor.onBrand
              : AppColor.textTertiary,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? AppColor.foreground
              : AppColor.surface,
        ),
        trackOutlineColor: const WidgetStatePropertyAll(AppColor.border),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: const WidgetStatePropertyAll(6),
        radius: const Radius.circular(3),
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.hovered)
              ? AppColor.borderHover
              : AppColor.scrollbar,
        ),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: AppColor.foreground,
          borderRadius: BorderRadius.circular(Dimens.radiusSm),
        ),
        textStyle: const TextStyle(
          fontSize: 11,
          color: AppColor.onBrand,
          fontFamily: fontFamily,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        waitDuration: const Duration(milliseconds: 500),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: AppColor.foreground,
        contentTextStyle: const TextStyle(
          fontSize: 13,
          color: AppColor.onBrand,
          fontFamily: fontFamily,
        ),
        behavior: SnackBarBehavior.floating,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: AppColor.panel,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusLg),
          side: const BorderSide(color: AppColor.border),
        ),
        titleTextStyle: text.titleMedium,
        contentTextStyle: text.bodyMedium,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: AppColor.panel,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        textStyle: text.bodyMedium,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
          side: const BorderSide(color: AppColor.border),
        ),
      ),
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: const WidgetStatePropertyAll(AppColor.panel),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          elevation: const WidgetStatePropertyAll(0),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(vertical: 4),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(Dimens.radiusMd),
              side: const BorderSide(color: AppColor.border),
            ),
          ),
        ),
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: AppColor.foreground,
        linearTrackColor: AppColor.surface,
        circularTrackColor: AppColor.surface,
      ),
      splashFactory: InkSparkle.splashFactory,
    );
  }

  static OutlineInputBorder _inputBorder(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(Dimens.radiusMd),
    borderSide: BorderSide(color: color, width: 1),
    gapPadding: 0,
  );

  /// 主按钮：黑底白字、高 32、radius 6、14/500。没有胶囊、没有投影。
  static ButtonStyle _filledButtonStyle() => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(0, 32)),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: 12),
    ),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Dimens.radiusMd),
      ),
    ),
    elevation: const WidgetStatePropertyAll(0),
    textStyle: const WidgetStatePropertyAll(
      TextStyle(fontSize: 14, fontWeight: FontWeight.w400, height: 1.2),
    ),
    backgroundColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.disabled)
          ? AppColor.disabledFill
          : states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.pressed)
          ? AppColor.foregroundHover
          : AppColor.brandButton,
    ),
    foregroundColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.disabled)
          ? AppColor.disabledText
          : AppColor.onBrand,
    ),
    overlayColor: const WidgetStatePropertyAll(Colors.transparent),
    iconSize: const WidgetStatePropertyAll(16),
    iconColor: const WidgetStatePropertyAll(AppColor.onBrand),
  );

  /// 次按钮：透明底 + 1px 描边（悬停底色加深）。
  static ButtonStyle _outlinedButtonStyle() => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(0, 32)),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: 12),
    ),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Dimens.radiusMd),
      ),
    ),
    elevation: const WidgetStatePropertyAll(0),
    textStyle: const WidgetStatePropertyAll(
      TextStyle(fontSize: 14, fontWeight: FontWeight.w400, height: 1.2),
    ),
    side: const WidgetStatePropertyAll(BorderSide(color: AppColor.border)),
    backgroundColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.hovered)
          ? AppColor.hover
          : Colors.transparent,
    ),
    foregroundColor: const WidgetStatePropertyAll(AppColor.foreground),
    overlayColor: const WidgetStatePropertyAll(Colors.transparent),
    iconSize: const WidgetStatePropertyAll(16),
  );

  /// 幽灵按钮（文字/图标）。
  static ButtonStyle _textButtonStyle() => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(0, 32)),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: 8),
    ),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Dimens.radiusMd),
      ),
    ),
    textStyle: const WidgetStatePropertyAll(
      TextStyle(fontSize: 13, fontWeight: FontWeight.w400, height: 1.2),
    ),
    foregroundColor: const WidgetStatePropertyAll(AppColor.foreground),
    overlayColor: const WidgetStatePropertyAll(AppColor.hover),
    iconSize: const WidgetStatePropertyAll(16),
  );

  static ButtonStyle _iconButtonStyle() => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(32, 32)),
    maximumSize: const WidgetStatePropertyAll(Size(32, 32)),
    padding: const WidgetStatePropertyAll(EdgeInsets.zero),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Dimens.radiusMd),
      ),
    ),
    foregroundColor: const WidgetStatePropertyAll(AppColor.textSecondary),
    overlayColor: const WidgetStatePropertyAll(AppColor.hover),
    iconSize: const WidgetStatePropertyAll(18),
  );

  /// 分段控件：浅灰底槽 + 白底选中项。Material 的默认胶囊形状必须去掉。
  ///
  /// [SegmentedButton] 的每个分段共享同一个 side（内部分隔线也用它），无法
  /// 只给选中项描边；因此这里把 side 设为 none（去掉分隔线），选中态由
  /// 每段标签内的 [HbSegmentChip] 自己画白底 + 1px 描边。
  static SegmentedButtonThemeData _segmentedButtonTheme() =>
      SegmentedButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(Size(0, 26)),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 3),
          ),
          elevation: const WidgetStatePropertyAll(0),
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 12, fontWeight: FontWeight.w400, height: 1.2),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(Dimens.radiusSm),
            ),
          ),
          side: const WidgetStatePropertyAll(BorderSide.none),
          backgroundColor: const WidgetStatePropertyAll(Colors.transparent),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled)
                ? AppColor.disabledText
                : states.contains(WidgetState.selected)
                ? AppColor.foreground
                : AppColor.textSecondary,
          ),
          overlayColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? AppColor.hover
                : AppColor.hover,
          ),
        ),
      );

  /// 字号阶梯：页面标题 15/600、卡片标题 14/500、正文 13/400、辅助 12。
  /// 字重只用 400/500/600 三档，避免全屏加粗。
  static TextTheme _textTheme(TextTheme base) {
    TextStyle style(
      TextStyle? source,
      double size,
      FontWeight weight, {
      double? height,
      Color color = AppColor.foreground,
    }) => (source ?? const TextStyle()).copyWith(
      fontSize: size,
      fontWeight: weight,
      height: height,
      color: color,
    );

    return base.copyWith(
      displayLarge: style(base.displayLarge, 28, FontWeight.w700, height: 1.2),
      displayMedium: style(base.displayMedium, 24, FontWeight.w700, height: 1.2),
      displaySmall: style(base.displaySmall, 20, FontWeight.w700, height: 1.25),
      headlineLarge: style(base.headlineLarge, 18, FontWeight.w700, height: 1.3),
      headlineMedium: style(
        base.headlineMedium,
        17,
        FontWeight.w700,
        height: 1.3,
      ),
      headlineSmall: style(base.headlineSmall, 16, FontWeight.w700, height: 1.3),
      titleLarge: style(base.titleLarge, 16, FontWeight.w700, height: 1.3),
      titleMedium: style(base.titleMedium, 15, FontWeight.w700, height: 1.3),
      // 卡片/分区标题（「本机」「群组」…）走粗体：层级只靠 400/700 两档表达。
      titleSmall: style(base.titleSmall, 14, FontWeight.w700, height: 1.35),
      labelLarge: style(base.labelLarge, 14, FontWeight.w400, height: 1.2),
      labelMedium: style(
        base.labelMedium,
        12,
        FontWeight.w400,
        height: 1.2,
        color: AppColor.textSecondary,
      ),
      labelSmall: style(
        base.labelSmall,
        11,
        FontWeight.w400,
        height: 1.2,
        color: AppColor.textSecondary,
      ),
      bodyLarge: style(base.bodyLarge, 14, FontWeight.w400, height: 1.45),
      bodyMedium: style(base.bodyMedium, 13, FontWeight.w400, height: 1.45),
      bodySmall: style(
        base.bodySmall,
        12,
        FontWeight.w400,
        height: 1.45,
        color: AppColor.textSecondary,
      ),
    );
  }
}

/// 浅色主题令牌（ZCode `theme-zai-light`）。深色值集中在 [AppColorDark]。
class AppColor {
  AppColor._();

  // —— 面 ——
  static const background = Color(0xFFF8F8F8);
  static const sidebar = Color(0xFFF0F0F0);
  static const header = Color(0xFFFFFFFF);
  static const panel = Color(0xFFFFFFFF);
  static const card = Color(0xFFFFFFFF);
  static const input = Color(0xFFFFFFFF);

  /// 黑 8%：极淡的面（分组/次级块/分段槽）。
  static const surface = Color(0x0D0D0D08);

  // —— 描边 ——
  static const border = Color(0x0D0D0D1A);
  static const borderHover = Color(0x0D0D0D26);

  // —— 文字 ——
  static const foreground = Color(0xFF0D0D0D);
  static const textSecondary = Color(0xFF5C5C5C);
  static const textTertiary = Color(0xFF8A8A8A);

  // —— 交互 ——
  static const hover = Color(0x0D0D0D0D);
  static const selected = Color(0x0D0D0D0D);
  static const accent = Color(0xFFEBF4FF);
  static const brand = Color(0xFF0B7FFF);
  static const selection = Color(0x330B7FFF);
  static const brandButton = Color(0xFF000000);
  static const foregroundHover = Color(0xFF262626);
  static const onBrand = Color(0xFFFFFFFF);
  static const destructive = Color(0xFFE03131);
  static const scrollbar = Color(0x0D0D0D33);

  /// 轨道 / 网格线：黑 5%（比 [border] 再淡一档）。
  static const track = Color(0x0D0D0D0D);
  static const grid = Color(0x0D0D0D0D);

  // —— 禁用 ——
  static const disabledFill = Color(0x0D0D0D14);
  static const disabledText = Color(0x0D0D0D40);

  // —— 状态（浅底 + 深字） ——
  static const okBg = Color(0xFFE9F7EE);
  static const ok = Color(0xFF1E8A3E);
  static const warnBg = Color(0xFFFFF4E5);
  static const warn = Color(0xFFE07B00);
  static const badBg = Color(0xFFFDECEC);
  static const bad = Color(0xFFE03131);
  static const infoBg = Color(0xFFEBF4FF);
  static const info = Color(0xFF0B7FFF);
  static const neutralBg = Color(0xFFF0F0F0);
  static const neutral = Color(0xFF5C5C5C);

  // —— 图表 ——
  static const chartRtt = Color(0xFF0B7FFF);
  static const chartBuffer = Color(0xFF7B5CE5);
}

/// 深色主题令牌（ZCode `theme-zai-dark`，本期不启用，仅供后续切换）。
///
/// background `#161616`、sidebar `#161616`、header/panel `#202020`、
/// card `#2b2b2b`、input `#2b2b2b`、border `#ffffff1a`、foreground `#f8f8f8`、
/// brand `#4099ff`、accent `#001d3d`。
class AppColorDark {
  AppColorDark._();

  static const background = Color(0xFF161616);
  static const sidebar = Color(0xFF161616);
  static const header = Color(0xFF202020);
  static const panel = Color(0xFF202020);
  static const card = Color(0xFF2B2B2B);
  static const input = Color(0xFF2B2B2B);
  static const surface = Color(0xFFFFFF08);
  static const border = Color(0xFFFFFF1A);
  static const borderHover = Color(0xFFFFFF26);
  static const foreground = Color(0xFFF8F8F8);
  static const textSecondary = Color(0xFFB4B4B4);
  static const textTertiary = Color(0xFF8A8A8A);
  static const hover = Color(0xFFFFFF0D);
  static const selected = Color(0xFFFFFF0D);
  static const accent = Color(0xFF001D3D);
  static const brand = Color(0xFF4099FF);
  static const destructive = Color(0xFFE03131);
}

/// 语义色：徽章 / 电平条 / 仪表统一取色（浅色主题）。
class HbTone {
  HbTone._();

  static const Color ok = AppColor.ok;
  static const Color warn = AppColor.warn;
  static const Color bad = AppColor.bad;
  static const Color info = AppColor.info;
  static const Color neutral = AppColor.neutral;

  static const Color okBg = AppColor.okBg;
  static const Color warnBg = AppColor.warnBg;
  static const Color badBg = AppColor.badBg;
  static const Color infoBg = AppColor.infoBg;
  static const Color neutralBg = AppColor.neutralBg;

  /// 电平条：绿 → 黄 → 红（按 -60..0 dBFS 归一化位置）。
  static const List<Color> meter = [ok, warn, bad];
}

/// 间距（4 的倍数刻度）与圆角（ZCode radius 阶梯 2/4/6/8/12）。
class Dimens {
  Dimens._();

  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;

  static const double radiusXs = 2;
  static const double radiusSm = 4;
  static const double radiusMd = 6;
  static const double radiusLg = 8;
  static const double radiusXl = 12;

  /// 控件标准高度：按钮、输入框、导航项、标题栏按钮的基底。
  static const double controlHeight = 32;
  static const double titleBarHeight = 38;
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
      isDense: true,
      style: Theme.of(context).textTheme.bodyMedium,
      icon: const Icon(
        Icons.expand_more,
        size: 16,
        color: AppColor.textSecondary,
      ),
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
