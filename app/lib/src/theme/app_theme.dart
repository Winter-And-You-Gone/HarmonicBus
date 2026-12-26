import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';

import 'generated/tokens.g.dart';
import 'palette.dart';

/// ZCode 复刻设计系统：中性灰阶 + 1px 描边分层，几乎不用彩色。
///
/// **令牌唯一来源是 `ui-contract/tokens.json`**，由
/// `scripts/gen-ui-tokens.py` 生成 `generated/tokens.g.dart`（Flutter）与
/// `harmonyos/.../generated/Theme.ets`（ArkTS）。页面与组件不得自造色值、
/// 圆角、字号或控件尺寸——否则同一种控件在两端/两页之间就会长得不一样。
/// 令牌来源考证见 `docs/zcode-ui-reference.md`。
class AppTheme {
  AppTheme._();

  /// 全应用统一字体族。
  ///
  /// ZCode 的字体栈是 CSS 的“系统默认”（`system-ui` 一族），在 Windows 上
  /// 拉丁字符落到 **Segoe UI**、汉字才回退到 **Microsoft YaHei**。此前我们
  /// 直接把整族设成 `Microsoft YaHei`，于是**拉丁字母也用了雅黑的拉丁字面**
  /// ——它比 Segoe UI 更宽、更粗，这是"字体粗细和大小跟 ZCode 对不上"的
  /// 主要来源（同样的 14px，肉眼看着更重）。
  ///
  /// 现在按 ZCode 的语义还原：主族 Segoe UI Semibold，CJK 回退雅黑。
  /// 只按名字查系统字体，不打包字体文件（不新增 pubspec assets）。
  ///
  /// **为什么是 Semibold 而不是 Segoe UI**：ZCode 的正文/控件字重是 CSS
  /// `font-medium`(500)。Chromium 在 Windows 上把 500 解析成 **Segoe UI
  /// Semibold**，而中文因为雅黑没有 500 字面，回退成 Regular —— 于是正文是
  /// "拉丁半粗 + 中文常规"。
  ///
  /// Flutter 做不到这件事：实测 w500 被匹配成 400（和 Regular 逐像素相同），
  /// w600 又会让中文直接变 Bold。没法用 fontWeight 表达"只让拉丁变粗"。
  ///
  /// 所以改用独立的族名 **Segoe UI Semibold**、字重仍写 400：
  /// 拉丁拿到半粗字面，中文走回退拿 Regular，与 ZCode 的混合渲染一致。
  static const fontFamily = 'Segoe UI Semibold';

  /// 加粗（标题/徽章）用真正的 Segoe UI Bold，而不是对 Semibold 做合成加粗。
  static const fontFamilyStrong = 'Segoe UI';

  /// 主族缺字时的回退顺序（顺序有意义：先中文系统字形，再 emoji）。
  /// ZCode 的字体栈是 CSS system-ui：Windows 下拉丁字母落 Segoe UI，
  /// 中文落 **Microsoft YaHei UI**（系统 UI 变体，字形比普通 YaHei 更紧凑）。
  /// 所以这里让 UI 变体优先——顺序写反会用上普通 YaHei，观感偏粗。
  static const fontFamilyFallback = <String>[
    // 先兜一层 Segoe UI 常规：万一系统没把 `Segoe UI Semibold` 暴露成独立
    // 族名，拉丁会降级成常规，而不是掉进雅黑的拉丁字形。
    'Segoe UI',
    'Microsoft YaHei UI',
    'Microsoft YaHei',
    'Segoe UI Emoji',
  ];

  /// 字重三档，对齐 ZCode 的 400 / 500 / 600。
  ///
  /// ZCode 的 `font-medium`(500) 与 `font-semibold`(600) 在 Segoe UI 上都有
  /// 真实字面（segoeui.ttf / seguisb.ttf / segoeuib.ttf），所以能原样还原；
  /// 汉字没有 500/600 字面，引擎会挑最近的 Regular——这与 ZCode 在 Windows
  /// 上的表现一致（它同样只有雅黑 400/700 可用）。
  static const weightRegular = FontWeight.w400;
  static const weightMedium = FontWeight.w500;
  static const weightStrong = FontWeight.w700;

  /// 等宽展示（日志 / 诊断 / 原始错误）：日志必须等宽才能对齐时间列。
  /// 不指定中文回退族——缺字交给引擎默认回退，避免正文与日志用两套字面。
  static const monoTextStyle = TextStyle(fontFamily: 'monospace');

  /// 组件主题里的独立 [TextStyle] **不会**继承 ThemeData 级的 fontFamilyFallback。
  /// 直接写 fontFamily: fontFamily 的样式在中文环境下会退回 tofu（方块）——
  /// 日志目录按钮的「打开日志目录」就曾整串显示成方框。凡是自建 TextStyle，
  /// 一律从这里起手。
  static const TextStyle baseTextStyle = TextStyle(
    fontFamily: fontFamily,
    fontFamilyFallback: fontFamilyFallback,
  );

  /// 触摸平台判定：决定控件高度与字号档位（见 [HbMetrics]）。
  ///
  /// 只看 `TargetPlatform`，不看窗口宽度——桌面窄窗仍是鼠标，手机再接大屏
  /// 也仍是手指。`ThemeData.platform` 会跟着这里的取值走，所以测试与生产
  /// 用的是同一条判据。
  static bool isTouchPlatform(TargetPlatform platform) =>
      platform == TargetPlatform.android || platform == TargetPlatform.iOS;

  /// 浅色主题（ZCode .theme-zai-light）。platform 只影响控件尺寸档位。
  static ThemeData light({TargetPlatform? platform}) =>
      _build(HbPalette.light, Brightness.light, platform: platform);

  /// 暗色主题（ZCode .theme-zai-dark）。
  static ThemeData dark({TargetPlatform? platform}) =>
      _build(HbPalette.dark, Brightness.dark, platform: platform);

  static ThemeData _build(
    HbPalette c,
    Brightness brightness, {
    TargetPlatform? platform,
  }) {
    final effectivePlatform = platform ?? defaultTargetPlatform;
    final touch = isTouchPlatform(effectivePlatform);

    final scheme = ColorScheme(
      brightness: brightness,
      // primary 就是“主文字/主按钮”的黑：ZCode 浅色主题不用品牌蓝做按钮。
      primary: c.foreground,
      onPrimary: c.onBrand,
      primaryContainer: c.sidebar,
      onPrimaryContainer: c.foreground,
      secondary: c.textSecondary,
      onSecondary: c.onBrand,
      secondaryContainer: c.sidebar,
      onSecondaryContainer: c.foreground,
      tertiary: c.chartBuffer,
      onTertiary: c.onBrand,
      tertiaryContainer: c.accent,
      onTertiaryContainer: c.foreground,
      error: c.destructive,
      onError: c.onBrand,
      errorContainer: c.badBg,
      onErrorContainer: c.destructive,
      surface: c.background,
      onSurface: c.foreground,
      surfaceDim: c.sidebar,
      surfaceBright: c.panel,
      surfaceContainerLowest: c.panel,
      surfaceContainerLow: c.panel,
      surfaceContainer: c.background,
      surfaceContainerHigh: c.sidebar,
      surfaceContainerHighest: c.surface,
      onSurfaceVariant: c.textSecondary,
      outline: c.borderHover,
      outlineVariant: c.border,
      shadow: Color(0xFF000000),
      scrim: Color(0xFF000000),
      inverseSurface: c.foreground,
      onInverseSurface: c.background,
      inversePrimary: AppColorDark.brand,
      surfaceTint: Colors.transparent,
    );

    final base = ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      platform: effectivePlatform,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamilyFallback,
      scaffoldBackgroundColor: c.background,
      hoverColor: c.hover,
      highlightColor: c.hover,
      splashColor: c.hover,
      dividerColor: c.border,
    );
    final text = _textTheme(c, base.textTheme);

    return base.copyWith(
      // 组件统一通过 context.palette 取语义色；挂在 extension 上，明暗切换
      // 只换 ThemeData，不需要任何全局状态。
      extensions: <ThemeExtension<dynamic>>[c],
      textTheme: text,
      primaryTextTheme: text,
      canvasColor: c.panel,
      cardColor: c.panel,
      appBarTheme: AppBarTheme(
        backgroundColor: c.header,
        foregroundColor: c.foreground,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: text.titleMedium,
      ),
      cardTheme: CardThemeData(
        color: c.panel,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TokCard.radius),
          side: BorderSide(color: c.border),
        ),
      ),
      dividerTheme: DividerThemeData(color: c.border, thickness: 1, space: 1),
      iconTheme: IconThemeData(
        color: c.textSecondary,
        size: TokControl.iconSize,
      ),
      listTileTheme: ListTileThemeData(
        dense: true,
        iconColor: c.textSecondary,
        textColor: c.foreground,
        contentPadding: const EdgeInsets.symmetric(horizontal: Dimens.sm),
        minVerticalPadding: 4,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
        ),
      ),
      // 输入框的样式**不在这里**：HbTextField 自绘外框（hb_control.dart），
      // 高度/内边距/圆角/描边/悬停态都由组件自己按令牌算。这里曾经有一份
      // InputDecorationTheme，它的 enabledBorder（OutlineInputBorder 圆角 8）
      // 会被 TextField 优先采用，在自绘外框里又画一个内嵌圆角矩形——现在
      // 整块删掉，避免"两套规格打架"。裸 TextField 不应再出现在页面里。
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: c.foreground,
        selectionColor: c.selection,
        selectionHandleColor: c.brand,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: _filledButtonStyle(c, touch: touch),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: _outlinedButtonStyle(c, touch: touch),
      ),
      textButtonTheme: TextButtonThemeData(style: _textButtonStyle(c)),
      iconButtonTheme: IconButtonThemeData(style: _iconButtonStyle(c)),
      segmentedButtonTheme: _segmentedButtonTheme(c),
      sliderTheme: SliderThemeData(
        trackHeight: 3,
        activeTrackColor: c.foreground,
        inactiveTrackColor: c.surface,
        disabledActiveTrackColor: c.textTertiary,
        disabledInactiveTrackColor: c.surface,
        thumbColor: c.foreground,
        disabledThumbColor: c.textTertiary,
        overlayColor: c.hover,
        thumbShape: RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: RoundSliderOverlayShape(overlayRadius: 12),
        trackShape: RoundedRectSliderTrackShape(),
        valueIndicatorColor: c.foreground,
        valueIndicatorTextStyle: baseTextStyle.copyWith(
          fontSize: 11,
          color: c.onBrand,
        ),
        showValueIndicator: ShowValueIndicator.onlyForDiscrete,
        padding: EdgeInsets.symmetric(horizontal: 8),
      ),
      switchTheme: SwitchThemeData(
        // Soft green translucent on-track + muted off-track (matches HbSwitch).
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? c.ok
              : (c.isDark ? c.textSecondary : c.panel),
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? c.okBg
              : (c.isDark ? c.surfaceHover : c.border),
        ),
        trackOutlineColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? c.ok.withValues(alpha: 0.45)
              : c.border,
        ),
      ),
      checkboxTheme: CheckboxThemeData(
        // 18x18 rounded 5px, soft green checked state (matches HbCheckbox).
        side: BorderSide(color: c.borderHover, width: 1.2),
        fillColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? c.okBg
              : Colors.transparent,
        ),
        checkColor: WidgetStatePropertyAll(c.ok),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TokCheckbox.radius),
        ),
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
      ),
      scrollbarTheme: ScrollbarThemeData(
        // ZCode 滚动条：8px 轨道 / 约 4px 圆角 thumb，悬停加深、拖动再深。
        thickness: const WidgetStatePropertyAll(8),
        radius: const Radius.circular(4),
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.dragged)
              ? c.scrollbarActive
              : states.contains(WidgetState.hovered)
              ? c.scrollbarHover
              : c.scrollbar,
        ),
        crossAxisMargin: 2,
      ),
      // ZCode tooltip：浅灰底（#f0f0f0）+ 深字 + radius 8 + px-3 py-1.5 + 12px。
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: c.tooltip,
          borderRadius: BorderRadius.circular(TokTooltip.radius),
          border: Border.all(color: c.border),
        ),
        textStyle: baseTextStyle.copyWith(
          fontSize: TokTooltip.font,
          color: c.tooltipForeground,
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: TokTooltip.padX,
          vertical: TokTooltip.padY,
        ),
        waitDuration: const Duration(milliseconds: 500),
      ),
      // ZCode toast：白底（60% + 毛玻璃）+ 1px 描边 + radius 16 + 阴影。
      snackBarTheme: SnackBarThemeData(
        backgroundColor: c.toast.withValues(alpha: TokToast.backgroundAlpha),
        contentTextStyle: baseTextStyle.copyWith(
          fontSize: 14,
          fontWeight: weightRegular,
          color: c.foreground,
        ),
        behavior: SnackBarBehavior.floating,
        elevation: 6,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TokToast.radius),
          side: BorderSide(color: c.border),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: c.panel,
        surfaceTintColor: Colors.transparent,
        elevation: 8,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusXl),
          side: BorderSide(color: c.border),
        ),
        titleTextStyle: text.titleMedium,
        contentTextStyle: text.bodyMedium,
      ),
      // 下拉面板由 HbSelect 自绘（见 widgets/hb_select.dart），不再走 Material
      // 的 menuTheme / menuButtonTheme：那两套主题的最小尺寸、墨水扩散、
      // 焦点环和 elevation 会覆盖掉 ZCode 的规格，v1.5.1–v1.5.5 反复调参仍
      // 对不上的根因就在这儿。这里只留 popupMenuTheme 给通用右键菜单用。
      popupMenuTheme: PopupMenuThemeData(
        color: c.panel,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        textStyle: text.bodyMedium,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TokSelect.panelRadius),
          side: BorderSide(color: c.border),
        ),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: c.foreground,
        linearTrackColor: c.surface,
        circularTrackColor: c.surface,
      ),
      splashFactory: InkSparkle.splashFactory,
    );
  }

  /// 主按钮：黑底白字、高 32（触摸平台 44）、radius 6、无胶囊无投影。
  static ButtonStyle _filledButtonStyle(
    HbPalette c, {
    required bool touch,
  }) => ButtonStyle(
    minimumSize: WidgetStatePropertyAll(
      Size(0, touch ? TokControl.buttonHeightMobile : TokControl.buttonHeight),
    ),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: TokControl.buttonPadX),
    ),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TokControl.radius),
      ),
    ),
    elevation: const WidgetStatePropertyAll(0),
    textStyle: WidgetStatePropertyAll(
      TextStyle(
        fontSize: touch ? TokControl.fieldFontMobile : TokControl.fieldFont,
        fontWeight: weightRegular,
        height: 1.2,
      ),
    ),
    backgroundColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.disabled)
          ? c.disabledFill
          : states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.pressed)
          ? c.foregroundHover
          : c.brandButton,
    ),
    foregroundColor: WidgetStateProperty.resolveWith(
      (states) =>
          states.contains(WidgetState.disabled) ? c.disabledText : c.onBrand,
    ),
    overlayColor: const WidgetStatePropertyAll(Colors.transparent),
    iconSize: const WidgetStatePropertyAll(TokControl.iconSize),
    iconColor: WidgetStatePropertyAll(c.onBrand),
  );

  /// 次按钮：透明底 + 1px 描边（悬停底色加深）。
  static ButtonStyle _outlinedButtonStyle(
    HbPalette c, {
    required bool touch,
  }) => ButtonStyle(
    minimumSize: WidgetStatePropertyAll(
      Size(0, touch ? TokControl.buttonHeightMobile : TokControl.buttonHeight),
    ),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: TokControl.buttonPadX),
    ),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TokControl.radius),
      ),
    ),
    elevation: const WidgetStatePropertyAll(0),
    textStyle: WidgetStatePropertyAll(
      TextStyle(
        fontSize: touch ? TokControl.fieldFontMobile : TokControl.fieldFont,
        fontWeight: weightRegular,
        height: 1.2,
      ),
    ),
    // ZCode outline：悬停时描边加深 + 底色 input/50。
    side: WidgetStateProperty.resolveWith(
      (states) => BorderSide(
        color: states.contains(WidgetState.hovered) ? c.borderHover : c.border,
      ),
    ),
    backgroundColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.hovered)
          ? c.input.withValues(alpha: 0.5)
          : Colors.transparent,
    ),
    foregroundColor: WidgetStatePropertyAll(c.foreground),
    overlayColor: const WidgetStatePropertyAll(Colors.transparent),
    iconSize: const WidgetStatePropertyAll(TokControl.iconSize),
  );

  /// 幽灵按钮（文字/图标）。
  static ButtonStyle _textButtonStyle(HbPalette c) => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(0, TokControl.buttonHeight)),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: Dimens.sm),
    ),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TokControl.radius),
      ),
    ),
    textStyle: WidgetStatePropertyAll(
      baseTextStyle.copyWith(
        fontSize: TokControl.fieldFont,
        fontWeight: weightRegular,
        height: 1.2,
      ),
    ),
    foregroundColor: WidgetStatePropertyAll(c.foreground),
    overlayColor: WidgetStatePropertyAll(c.hover),
    iconSize: const WidgetStatePropertyAll(TokControl.iconSize),
  );

  static ButtonStyle _iconButtonStyle(HbPalette c) => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(28, 28)),
    maximumSize: const WidgetStatePropertyAll(Size(28, 28)),
    padding: const WidgetStatePropertyAll(EdgeInsets.zero),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Dimens.radiusMd),
      ),
    ),
    foregroundColor: WidgetStatePropertyAll(c.textSecondary),
    overlayColor: WidgetStatePropertyAll(c.hover),
    iconSize: const WidgetStatePropertyAll(18),
  );

  /// 分段控件：浅灰底槽 + 白底选中项。Material 的默认胶囊形状必须去掉。
  ///
  /// [SegmentedButton] 的每个分段共享同一个 side（内部分隔线也用它），无法
  /// 只给选中项描边；因此这里把 side 设为 none（去掉分隔线），选中态由
  /// 每段标签内的 [HbSegmentChip] 自己画白底 + 1px 描边。
  static SegmentedButtonThemeData _segmentedButtonTheme(HbPalette c) =>
      SegmentedButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(Size(0, 26)),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: TokTabs.pad),
          ),
          elevation: const WidgetStatePropertyAll(0),
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: WidgetStatePropertyAll(
            baseTextStyle.copyWith(
              fontSize: 12,
              fontWeight: weightRegular,
              height: 1.2,
            ),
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
                ? c.disabledText
                : states.contains(WidgetState.selected)
                ? c.foreground
                : c.textSecondary,
          ),
          overlayColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.hovered)
                ? c.hover
                : Colors.transparent,
          ),
        ),
      );

  /// 字号阶梯全部来自令牌（`ui-contract/tokens.json` → `TokText`）。
  /// 字重只有 400（正文/标签/按钮）与 700（标题/卡片标题）两档。
  ///
  /// 字距统一收紧 `TokText.trackingEm`（-0.01em）：实拍比对我们这版中文比
  /// ZCode 宽约 2%（同一串 14 字：我们 190px、ZCode 185px），把 14px 下的
  /// letterSpacing 设为 -0.14 后宽度精确回到 185。凡是自建 TextStyle 都要
  /// 用 [trackingFor] 带上这个值，否则跨控件的字距会不一致。
  static double trackingFor(double fontSize) => fontSize * TokText.trackingEm;

  static TextTheme _textTheme(HbPalette c, TextTheme base) {
    TextStyle style(
      TextStyle? source,
      double size,
      FontWeight weight, {
      double? height,
      Color? color,
    }) => (source ?? const TextStyle()).copyWith(
      fontSize: size,
      color: color ?? c.foreground,
      fontWeight: weight,
      height: height,
      letterSpacing: trackingFor(size),
      // 加粗档换回真正的 Segoe UI Bold：主族是 Semibold（只有一份字面），
      // 在它上面请求 w700 会走合成加粗，笔画会糊。
      fontFamily: weight == weightStrong ? fontFamilyStrong : null,
    );

    return base.copyWith(
      displayLarge: style(
        base.displayLarge,
        TokText.displayLarge,
        weightStrong,
        height: 1.2,
      ),
      displayMedium: style(
        base.displayMedium,
        TokText.displayMedium,
        weightStrong,
        height: 1.2,
      ),
      displaySmall: style(
        base.displaySmall,
        TokText.displaySmall,
        weightStrong,
        height: 1.25,
      ),
      headlineLarge: style(
        base.headlineLarge,
        TokText.headlineLarge,
        weightStrong,
        height: 1.3,
      ),
      headlineMedium: style(
        base.headlineMedium,
        TokText.headlineMedium,
        weightStrong,
        height: 1.3,
      ),
      headlineSmall: style(
        base.headlineSmall,
        TokText.headlineSmall,
        weightStrong,
        height: 1.3,
      ),
      titleLarge: style(
        base.titleLarge,
        TokText.titleLarge,
        weightStrong,
        height: 1.3,
      ),
      titleMedium: style(
        base.titleMedium,
        TokText.titleMedium,
        weightStrong,
        height: 1.3,
      ),
      // 卡片/分区标题（「本机」「群组」…）走粗体：层级只靠 400/700 两档表达。
      titleSmall: style(
        base.titleSmall,
        TokText.titleSmall,
        weightStrong,
        height: 1.35,
      ),
      labelLarge: style(
        base.labelLarge,
        TokText.labelLarge,
        weightRegular,
        height: 1.2,
      ),
      labelMedium: style(
        base.labelMedium,
        TokText.labelMedium,
        weightRegular,
        height: 1.2,
        color: c.textSecondary,
      ),
      labelSmall: style(
        base.labelSmall,
        TokText.labelSmall,
        weightRegular,
        height: 1.2,
        color: c.textSecondary,
      ),
      bodyLarge: style(
        base.bodyLarge,
        TokText.bodyLarge,
        weightRegular,
        height: 1.45,
      ),
      bodyMedium: style(
        base.bodyMedium,
        TokText.bodyMedium,
        weightRegular,
        height: 1.45,
      ),
      bodySmall: style(
        base.bodySmall,
        TokText.bodySmall,
        weightRegular,
        height: 1.45,
        color: c.textSecondary,
      ),
    );
  }
}

/// 浅色主题语义色板（ZCode `theme-zai-light`），值来自生成令牌。
class AppColor {
  AppColor._();

  // —— 面 ——
  static const background = TokColor.background;
  static const sidebar = TokColor.sidebar;
  static const header = TokColor.header;
  static const panel = TokColor.panel;
  static const card = TokColor.card;
  static const input = TokColor.input;

  /// 聚焦/展开态底色。v1.5.4 再裁定为**纯白**（不再是 neutral-50 #fafafa），
  /// 聚焦态的层次改由描边加深表达。
  static const inputFocused = TokColor.inputFocused;

  /// 下拉项悬停底色（ZCode `--color-menu-hover` = neutral-100）。
  static const menuHover = TokColor.menuHover;

  /// 黑 8%：极淡的面（分组/次级块/分段槽）。
  static const surface = TokColor.surface;

  // —— 描边 ——
  static const border = TokColor.border;
  static const borderHover = TokColor.borderHover;

  // —— 文字 ——
  static const foreground = TokColor.foreground;

  /// 次文字（ZCode `foreground-subtle` = 前景 60%）。
  static const textSecondary = TokColor.foregroundSubtle;

  /// 弱文字 / placeholder（ZCode `foreground-subtlest` = 前景 40%）。
  static const textTertiary = TokColor.foregroundSubtlest;

  // —— 交互 ——
  static const hover = TokColor.hover;
  static const surfaceHover = TokColor.surfaceHover;
  static const selected = TokColor.selected;
  static const accent = TokColor.accent;
  static const brand = TokColor.brand;
  static const selection = TokColor.selection;
  static const brandButton = TokColor.brandButton;

  /// 主按钮悬停：ZCode `bg-primary/80`（黑 80% 叠白 = #333）。
  static const foregroundHover = TokColor.primaryHover;
  static const onBrand = TokColor.primaryForeground;
  static const secondary = TokColor.secondary;
  static const primary = TokColor.primary;
  static const toast = TokColor.toast;
  static const popover = TokColor.popover;
  static const popoverHeader = TokColor.popoverHeader;
  static const destructive = TokColor.destructive;
  static const success = TokColor.success;
  static const warning = TokColor.warning;
  static const link = TokColor.link;
  static const muted = TokColor.muted;
  static const tooltip = TokColor.tooltip;
  static const tooltipForeground = TokColor.tooltipForeground;
  static const scrollbar = TokColor.scrollbar;
  static const scrollbarHover = TokColor.scrollbarHover;
  static const scrollbarActive = TokColor.scrollbarActive;

  /// 轨道 / 网格线：黑 5%（比 [border] 再淡一档）。
  static const track = TokColor.track;
  static const grid = TokColor.grid;

  // —— 禁用 ——
  static const disabledFill = TokColor.disabledFill;
  static const disabledText = TokColor.disabledText;

  // —— 状态（浅底 + 深字） ——
  static const okBg = TokColor.okBg;
  static const ok = TokColor.ok;
  static const warnBg = TokColor.warnBg;
  static const warn = TokColor.warn;
  static const badBg = TokColor.badBg;
  static const bad = TokColor.bad;
  static const infoBg = TokColor.infoBg;
  static const info = TokColor.info;
  static const neutralBg = TokColor.neutralBg;
  static const neutral = TokColor.neutral;

  // —— 图表 ——
  static const chartRtt = TokColor.chartRtt;
  static const chartBuffer = TokColor.chartSecond;
}

/// 深色主题令牌（ZCode `theme-zai-dark`，本期不启用，仅供后续切换）。
class AppColorDark {
  AppColorDark._();

  static const background = TokColorDark.background;
  static const sidebar = TokColorDark.sidebar;
  static const header = TokColorDark.header;
  static const panel = TokColorDark.panel;
  static const card = TokColorDark.card;
  static const input = TokColorDark.input;
  static const surface = TokColorDark.surface;
  static const border = TokColorDark.border;
  static const borderHover = TokColorDark.borderHover;
  static const foreground = TokColorDark.foreground;
  static const textSecondary = TokColorDark.foregroundSubtle;
  static const textTertiary = TokColorDark.foregroundSubtlest;
  static const hover = TokColorDark.surfaceHover;
  static const selected = TokColorDark.surfaceHover;
  static const accent = TokColorDark.accent;
  static const brand = TokColorDark.brand;
  static const destructive = TokColorDark.destructive;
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

  static const double xs = TokDimens.xs;
  static const double sm = TokDimens.sm;
  static const double md = TokDimens.md;
  static const double lg = TokDimens.lg;
  static const double xl = TokDimens.xl;
  static const double xxl = TokDimens.xxl;

  static const double radiusXs = TokDimens.radiusXs;
  static const double radiusSm = TokDimens.radiusSm;
  static const double radiusMd = TokDimens.radiusMd;
  static const double radiusLg = TokDimens.radiusLg;
  static const double radiusXl = TokDimens.radiusXl;
  static const double radius2xl = TokDimens.radius2xl;
  static const double radiusFull = TokDimens.radiusFull;

  /// 桌面控件标准高度：按钮、输入框、导航项、标题栏按钮的基底。
  /// 触摸平台的控件高度由 [HbMetrics] 提供（44），不要用这个常量铺到手机上。
  static const double controlHeight = TokControl.buttonHeight;
  static const double titleBarHeight = TokControl.titleBarHeight;
}
