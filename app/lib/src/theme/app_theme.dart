import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';

import 'generated/tokens.g.dart';

/// ZCode 复刻设计系统：中性灰阶 + 1px 描边分层，几乎不用彩色。
///
/// **令牌唯一来源是 `ui-contract/tokens.json`**，由
/// `scripts/gen-ui-tokens.py` 生成 `generated/tokens.g.dart`（Flutter）与
/// `harmonyos/.../generated/Theme.ets`（ArkTS）。页面与组件不得自造色值、
/// 圆角、字号或控件尺寸——否则同一种控件在两端/两页之间就会长得不一样。
/// 令牌来源考证见 `docs/zcode-ui-reference.md`。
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

  /// 触摸平台判定：决定控件高度与字号档位（见 [HbMetrics]）。
  ///
  /// 只看 `TargetPlatform`，不看窗口宽度——桌面窄窗仍是鼠标，手机再接大屏
  /// 也仍是手指。`ThemeData.platform` 会跟着这里的取值走，所以测试与生产
  /// 用的是同一条判据。
  static bool isTouchPlatform(TargetPlatform platform) =>
      platform == TargetPlatform.android || platform == TargetPlatform.iOS;

  static ThemeData light({TargetPlatform? platform}) {
    final effectivePlatform = platform ?? defaultTargetPlatform;
    final touch = isTouchPlatform(effectivePlatform);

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
      platform: effectivePlatform,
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
          borderRadius: BorderRadius.circular(TokCard.radius),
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
        size: TokControl.iconSize,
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
      // 输入框：取 ZCode `input size=lg`（settings 类界面主流）——高 32、radius 8、
      // 内边距 12/6、字号 14；触摸平台整体放大到 48/15。聚焦只加深描边，
      // 底色 `input-focused` 在 Zai Light 里等于 `input`（源码事实：不变色）。
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        filled: true,
        fillColor: AppColor.input,
        constraints: BoxConstraints(
          minHeight: touch
              ? TokControl.fieldHeightMobile
              : TokControl.fieldHeight,
        ),
        contentPadding: EdgeInsets.symmetric(
          horizontal: touch ? TokControl.fieldPadXMobile : TokControl.fieldPadX,
          vertical: touch ? TokControl.fieldPadYMobile : TokControl.fieldPadY,
        ),
        // 标签浮到 1px 描边缺口里，聚焦时只加深描边，没有 Material 的蓝色光晕。
        floatingLabelBehavior: FloatingLabelBehavior.auto,
        floatingLabelStyle: TextStyle(
          fontSize: touch
              ? TokControl.fieldLabelFontMobile
              : TokControl.fieldLabelFont,
          color: AppColor.textSecondary,
          fontWeight: weightRegular,
        ),
        hintStyle: TextStyle(
          fontSize: touch
              ? TokControl.fieldHintFontMobile
              : TokControl.fieldHintFont,
          color: AppColor.textTertiary,
          fontWeight: weightRegular,
        ),
        labelStyle: TextStyle(
          fontSize: touch
              ? TokControl.fieldHintFontMobile
              : TokControl.fieldHintFont,
          color: AppColor.textTertiary,
          fontWeight: weightRegular,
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
      filledButtonTheme: FilledButtonThemeData(
        style: _filledButtonStyle(touch: touch),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: _outlinedButtonStyle(touch: touch),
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
        // ZCode switch：32×18 胶囊，开=primary、关=primary@30%，滑块 primary-foreground。
        thumbColor: const WidgetStatePropertyAll(AppColor.onBrand),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? AppColor.primary
              : AppColor.primary.withValues(alpha: 0.3),
        ),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      checkboxTheme: CheckboxThemeData(
        // ZCode checkbox：16×16、radius 4、选中黑底白勾。
        side: const BorderSide(color: AppColor.border),
        fillColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? AppColor.primary
              : Colors.transparent,
        ),
        checkColor: const WidgetStatePropertyAll(AppColor.onBrand),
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
              ? AppColor.scrollbarActive
              : states.contains(WidgetState.hovered)
              ? AppColor.scrollbarHover
              : AppColor.scrollbar,
        ),
        crossAxisMargin: 2,
      ),
      // ZCode tooltip：浅灰底（#f0f0f0）+ 深字 + radius 8 + px-3 py-1.5 + 12px。
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: AppColor.tooltip,
          borderRadius: BorderRadius.circular(TokTooltip.radius),
          border: Border.all(color: AppColor.border),
        ),
        textStyle: const TextStyle(
          fontSize: TokTooltip.font,
          color: AppColor.tooltipForeground,
          fontFamily: fontFamily,
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: TokTooltip.padX,
          vertical: TokTooltip.padY,
        ),
        waitDuration: const Duration(milliseconds: 500),
      ),
      // ZCode toast：白底（60% + 毛玻璃）+ 1px 描边 + radius 16 + 阴影。
      snackBarTheme: SnackBarThemeData(
        backgroundColor: AppColor.toast.withValues(
          alpha: TokToast.backgroundAlpha,
        ),
        contentTextStyle: const TextStyle(
          fontSize: 14,
          fontWeight: weightRegular,
          color: AppColor.foreground,
          fontFamily: fontFamily,
        ),
        behavior: SnackBarBehavior.floating,
        elevation: 6,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TokToast.radius),
          side: const BorderSide(color: AppColor.border),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: AppColor.panel,
        surfaceTintColor: Colors.transparent,
        elevation: 8,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Dimens.radiusXl),
          side: const BorderSide(color: AppColor.border),
        ),
        titleTextStyle: text.titleMedium,
        contentTextStyle: text.bodyMedium,
      ),
      // 下拉面板与菜单：白底 + 1px 描边 + radius 6 + 无阴影，与卡片/输入框
      // 同一套分层语言（HbDropdown 直接吃这里的样式）。
      popupMenuTheme: PopupMenuThemeData(
        color: AppColor.panel,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        textStyle: text.bodyMedium,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TokSelect.menuRadius),
          side: const BorderSide(color: AppColor.border),
        ),
      ),
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: const WidgetStatePropertyAll(AppColor.panel),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          // ZCode 的下拉面板是"白底 + 1px 描边"分层，没有投影。Material 的
          // MenuAnchor 默认会给面板加 elevation（悬停/滚动时看得到一圈阴影），
          // 这里把 elevation 与 shadowColor 都显式清零。
          elevation: const WidgetStatePropertyAll(0),
          shadowColor: const WidgetStatePropertyAll(Colors.transparent),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(vertical: TokSelect.menuPadY),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(TokSelect.menuRadius),
              side: const BorderSide(color: AppColor.border),
            ),
          ),
        ),
      ),
      menuButtonTheme: MenuButtonThemeData(style: _menuItemStyle(touch: touch)),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: AppColor.foreground,
        linearTrackColor: AppColor.surface,
        circularTrackColor: AppColor.surface,
      ),
      splashFactory: InkSparkle.splashFactory,
    );
  }

  static OutlineInputBorder _inputBorder(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(TokControl.radius),
    borderSide: BorderSide(color: color, width: 1),
    gapPadding: 0,
  );

  /// 主按钮：黑底白字、高 32（触摸平台 44）、radius 6、无胶囊无投影。
  static ButtonStyle _filledButtonStyle({required bool touch}) => ButtonStyle(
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
    iconSize: const WidgetStatePropertyAll(TokControl.iconSize),
    iconColor: const WidgetStatePropertyAll(AppColor.onBrand),
  );

  /// 次按钮：透明底 + 1px 描边（悬停底色加深）。
  static ButtonStyle _outlinedButtonStyle({required bool touch}) => ButtonStyle(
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
        color: states.contains(WidgetState.hovered)
            ? AppColor.borderHover
            : AppColor.border,
      ),
    ),
    backgroundColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.hovered)
          ? AppColor.input.withValues(alpha: 0.5)
          : Colors.transparent,
    ),
    foregroundColor: const WidgetStatePropertyAll(AppColor.foreground),
    overlayColor: const WidgetStatePropertyAll(Colors.transparent),
    iconSize: const WidgetStatePropertyAll(TokControl.iconSize),
  );

  /// 幽灵按钮（文字/图标）。
  static ButtonStyle _textButtonStyle() => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(0, TokControl.buttonHeight)),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: Dimens.sm),
    ),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TokControl.radius),
      ),
    ),
    textStyle: const WidgetStatePropertyAll(
      TextStyle(
        fontSize: TokControl.fieldFont,
        fontWeight: weightRegular,
        height: 1.2,
      ),
    ),
    foregroundColor: const WidgetStatePropertyAll(AppColor.foreground),
    overlayColor: const WidgetStatePropertyAll(AppColor.hover),
    iconSize: const WidgetStatePropertyAll(TokControl.iconSize),
  );

  static ButtonStyle _iconButtonStyle() => ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(28, 28)),
    maximumSize: const WidgetStatePropertyAll(Size(28, 28)),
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

  /// 下拉菜单项：与输入框同一套字号/内边距/圆角，悬停浅灰，选中浅蓝。
  static ButtonStyle _menuItemStyle({required bool touch}) => ButtonStyle(
    minimumSize: WidgetStatePropertyAll(
      Size(0, touch ? TokSelect.itemHeightMobile : TokSelect.itemHeight),
    ),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(
        horizontal: TokSelect.itemPadX,
        vertical: TokSelect.itemPadY,
      ),
    ),
    // ZCode 的高亮块左右各缩进（itemInsetX）、自带 itemRadius 圆角，不贯穿
    // 到面板边缘；项本身用 padding 而不是整行底色来实现这个内缩。
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TokSelect.itemRadius),
      ),
    ),
    elevation: const WidgetStatePropertyAll(0),
    textStyle: WidgetStatePropertyAll(
      TextStyle(
        fontSize: touch ? TokSelect.itemFontMobile : TokSelect.itemFont,
        fontWeight: weightRegular,
        // ZCode 菜单项用 `text-ui-base/relaxed`（1.625），行间才有呼吸感。
        height: 1.625,
      ),
    ),
    foregroundColor: const WidgetStatePropertyAll(AppColor.foreground),
    overlayColor: const WidgetStatePropertyAll(Colors.transparent),
    // ZCode 菜单 hover 用 --color-menu-hover = neutral-100（≈#f0f0f0 实测），
    // 不是浅蓝（浅蓝 accent 留给"已选中"）。
    backgroundColor: WidgetStateProperty.resolveWith(
      (states) =>
          states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.pressed) ||
              states.contains(WidgetState.focused)
          ? AppColor.menuHover
          : Colors.transparent,
    ),
    iconSize: const WidgetStatePropertyAll(TokSelect.chevronSize),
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
            EdgeInsets.symmetric(horizontal: TokTabs.pad),
          ),
          elevation: const WidgetStatePropertyAll(0),
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 12, fontWeight: weightRegular, height: 1.2),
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
            (states) => states.contains(WidgetState.hovered)
                ? AppColor.hover
                : Colors.transparent,
          ),
        ),
      );

  /// 字号阶梯全部来自令牌（`ui-contract/tokens.json` → `TokText`）。
  /// 字重只有 400（正文/标签/按钮）与 700（标题/卡片标题）两档。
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
        color: AppColor.textSecondary,
      ),
      labelSmall: style(
        base.labelSmall,
        TokText.labelSmall,
        weightRegular,
        height: 1.2,
        color: AppColor.textSecondary,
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
        color: AppColor.textSecondary,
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

  /// 聚焦/展开态底色（ZCode `--color-input-focused` = neutral-50 #fafafa）。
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
