import 'package:flutter/material.dart';

import 'generated/tokens.g.dart';

/// 一套语义色。**所有会随明暗主题变化的颜色都必须从这里取**，
/// 不要再直接用 `AppColor.*`（那是浅色的静态常量，切到暗色不会变）。
///
/// 它是一份 [ThemeExtension]：挂在 `ThemeData.extensions` 上，用
/// `context.palette` 取。这样同一棵树上所有组件拿到的都是同一套颜色，
/// 明暗切换只换 ThemeData，不需要重建任何全局状态。
@immutable
class HbPalette extends ThemeExtension<HbPalette> {
  const HbPalette({
    required this.background,
    required this.backgroundAlt,
    required this.sidebar,
    required this.header,
    required this.panel,
    required this.card,
    required this.input,
    required this.inputFocused,
    required this.popover,
    required this.popoverHeader,
    required this.menu,
    required this.menuHover,
    required this.toast,
    required this.surface,
    required this.surfaceHover,
    required this.hover,
    required this.selected,
    required this.muted,
    required this.border,
    required this.borderHover,
    required this.inputBorderFocused,
    required this.foreground,
    required this.foregroundSubtle,
    required this.foregroundSubtlest,
    required this.foregroundInverse,
    required this.tooltip,
    required this.tooltipForeground,
    required this.tag,
    required this.accent,
    required this.brand,
    required this.brandButton,
    required this.primary,
    required this.primaryForeground,
    required this.primaryHover,
    required this.secondary,
    required this.info,
    required this.link,
    required this.selection,
    required this.destructive,
    required this.success,
    required this.warning,
    required this.scrollbar,
    required this.scrollbarHover,
    required this.scrollbarActive,
    required this.track,
    required this.grid,
    required this.disabledFill,
    required this.disabledText,
    required this.okBg,
    required this.ok,
    required this.warnBg,
    required this.warn,
    required this.badBg,
    required this.bad,
    required this.infoBg,
    required this.neutralBg,
    required this.neutral,
    required this.chartRtt,
    required this.chartSecond,
  });

  final Color background;
  final Color backgroundAlt;
  final Color sidebar;
  final Color header;
  final Color panel;
  final Color card;
  final Color input;
  final Color inputFocused;
  final Color popover;
  final Color popoverHeader;
  final Color menu;
  final Color menuHover;
  final Color toast;
  final Color surface;
  final Color surfaceHover;
  final Color hover;
  final Color selected;
  final Color muted;
  final Color border;
  final Color borderHover;
  final Color inputBorderFocused;

  /// 主文字。`textSecondary` / `textTertiary` 是历史别名，分别等于
  /// [foregroundSubtle] / [foregroundSubtlest]。
  final Color foreground;
  final Color foregroundSubtle;
  final Color foregroundSubtlest;
  final Color foregroundInverse;
  final Color tooltip;
  final Color tooltipForeground;
  final Color tag;
  final Color accent;
  final Color brand;
  final Color brandButton;
  final Color primary;
  final Color primaryForeground;
  final Color primaryHover;
  final Color secondary;
  final Color info;
  final Color link;
  final Color selection;
  final Color destructive;
  final Color success;
  final Color warning;
  final Color scrollbar;
  final Color scrollbarHover;
  final Color scrollbarActive;
  final Color track;
  final Color grid;
  final Color disabledFill;
  final Color disabledText;
  final Color okBg;
  final Color ok;
  final Color warnBg;
  final Color warn;
  final Color badBg;
  final Color bad;
  final Color infoBg;
  final Color neutralBg;
  final Color neutral;
  final Color chartRtt;
  final Color chartSecond;

  Color get textSecondary => foregroundSubtle;
  Color get textTertiary => foregroundSubtlest;
  Color get foregroundHover => primaryHover;
  Color get onBrand => primaryForeground;
  Color get chartBuffer => chartSecond;

  /// 浅色：直接取 `tokens.json → color`（与 ZCode `.theme-zai-light` 一致）。
  static const light = HbPalette(
    background: TokColor.background,
    backgroundAlt: TokColor.backgroundAlt,
    sidebar: TokColor.sidebar,
    header: TokColor.header,
    panel: TokColor.panel,
    card: TokColor.card,
    input: TokColor.input,
    inputFocused: TokColor.inputFocused,
    popover: TokColor.popover,
    popoverHeader: TokColor.popoverHeader,
    menu: TokColor.menu,
    menuHover: TokColor.menuHover,
    toast: TokColor.toast,
    surface: TokColor.surface,
    surfaceHover: TokColor.surfaceHover,
    hover: TokColor.hover,
    selected: TokColor.selected,
    muted: TokColor.muted,
    border: TokColor.border,
    borderHover: TokColor.borderHover,
    inputBorderFocused: TokColor.inputBorderFocused,
    foreground: TokColor.foreground,
    foregroundSubtle: TokColor.foregroundSubtle,
    foregroundSubtlest: TokColor.foregroundSubtlest,
    foregroundInverse: TokColor.foregroundInverse,
    tooltip: TokColor.tooltip,
    tooltipForeground: TokColor.tooltipForeground,
    tag: TokColor.tag,
    accent: TokColor.accent,
    brand: TokColor.brand,
    brandButton: TokColor.brandButton,
    primary: TokColor.primary,
    primaryForeground: TokColor.primaryForeground,
    primaryHover: TokColor.primaryHover,
    secondary: TokColor.secondary,
    info: TokColor.info,
    link: TokColor.link,
    selection: TokColor.selection,
    destructive: TokColor.destructive,
    success: TokColor.success,
    warning: TokColor.warning,
    scrollbar: TokColor.scrollbar,
    scrollbarHover: TokColor.scrollbarHover,
    scrollbarActive: TokColor.scrollbarActive,
    track: TokColor.track,
    grid: TokColor.grid,
    disabledFill: TokColor.disabledFill,
    disabledText: TokColor.disabledText,
    okBg: TokColor.okBg,
    ok: TokColor.ok,
    warnBg: TokColor.warnBg,
    warn: TokColor.warn,
    badBg: TokColor.badBg,
    bad: TokColor.bad,
    infoBg: TokColor.infoBg,
    neutralBg: TokColor.neutralBg,
    neutral: TokColor.neutral,
    chartRtt: TokColor.chartRtt,
    chartSecond: TokColor.chartSecond,
  );

  /// 暗色：取 `tokens.json → dark`（ZCode `.theme-zai-dark`）。
  static const dark = HbPalette(
    background: TokColorDark.background,
    backgroundAlt: TokColorDark.backgroundAlt,
    sidebar: TokColorDark.sidebar,
    header: TokColorDark.header,
    panel: TokColorDark.panel,
    card: TokColorDark.card,
    input: TokColorDark.input,
    inputFocused: TokColorDark.inputFocused,
    popover: TokColorDark.popover,
    popoverHeader: TokColorDark.popoverHeader,
    menu: TokColorDark.menu,
    menuHover: TokColorDark.menuHover,
    toast: TokColorDark.toast,
    surface: TokColorDark.surface,
    surfaceHover: TokColorDark.surfaceHover,
    hover: TokColorDark.hover,
    selected: TokColorDark.selected,
    muted: TokColorDark.muted,
    border: TokColorDark.border,
    borderHover: TokColorDark.borderHover,
    inputBorderFocused: TokColorDark.inputBorderFocused,
    foreground: TokColorDark.foreground,
    foregroundSubtle: TokColorDark.foregroundSubtle,
    foregroundSubtlest: TokColorDark.foregroundSubtlest,
    foregroundInverse: TokColorDark.foregroundInverse,
    tooltip: TokColorDark.tooltip,
    tooltipForeground: TokColorDark.tooltipForeground,
    tag: TokColorDark.tag,
    accent: TokColorDark.accent,
    brand: TokColorDark.brand,
    brandButton: TokColorDark.brandButton,
    primary: TokColorDark.primary,
    primaryForeground: TokColorDark.primaryForeground,
    primaryHover: TokColorDark.primaryHover,
    secondary: TokColorDark.secondary,
    info: TokColorDark.info,
    link: TokColorDark.link,
    selection: TokColorDark.selection,
    destructive: TokColorDark.destructive,
    success: TokColorDark.success,
    warning: TokColorDark.warning,
    scrollbar: TokColorDark.scrollbar,
    scrollbarHover: TokColorDark.scrollbarHover,
    scrollbarActive: TokColorDark.scrollbarActive,
    track: TokColorDark.track,
    grid: TokColorDark.grid,
    disabledFill: TokColorDark.disabledFill,
    disabledText: TokColorDark.disabledText,
    okBg: TokColorDark.okBg,
    ok: TokColorDark.ok,
    warnBg: TokColorDark.warnBg,
    warn: TokColorDark.warn,
    badBg: TokColorDark.badBg,
    bad: TokColorDark.bad,
    infoBg: TokColorDark.infoBg,
    neutralBg: TokColorDark.neutralBg,
    neutral: TokColorDark.neutral,
    chartRtt: TokColorDark.chartRtt,
    chartSecond: TokColorDark.chartSecond,
  );

  bool get isDark => background.computeLuminance() < 0.5;

  @override
  HbPalette copyWith({
    Color? background,
    Color? backgroundAlt,
    Color? sidebar,
    Color? header,
    Color? panel,
    Color? card,
    Color? input,
    Color? inputFocused,
    Color? popover,
    Color? popoverHeader,
    Color? menu,
    Color? menuHover,
    Color? toast,
    Color? surface,
    Color? surfaceHover,
    Color? hover,
    Color? selected,
    Color? muted,
    Color? border,
    Color? borderHover,
    Color? inputBorderFocused,
    Color? foreground,
    Color? foregroundSubtle,
    Color? foregroundSubtlest,
    Color? foregroundInverse,
    Color? tooltip,
    Color? tooltipForeground,
    Color? tag,
    Color? accent,
    Color? brand,
    Color? brandButton,
    Color? primary,
    Color? primaryForeground,
    Color? primaryHover,
    Color? secondary,
    Color? info,
    Color? link,
    Color? selection,
    Color? destructive,
    Color? success,
    Color? warning,
    Color? scrollbar,
    Color? scrollbarHover,
    Color? scrollbarActive,
    Color? track,
    Color? grid,
    Color? disabledFill,
    Color? disabledText,
    Color? okBg,
    Color? ok,
    Color? warnBg,
    Color? warn,
    Color? badBg,
    Color? bad,
    Color? infoBg,
    Color? neutralBg,
    Color? neutral,
    Color? chartRtt,
    Color? chartSecond,
  }) {
    return HbPalette(
      background: background ?? this.background,
      backgroundAlt: backgroundAlt ?? this.backgroundAlt,
      sidebar: sidebar ?? this.sidebar,
      header: header ?? this.header,
      panel: panel ?? this.panel,
      card: card ?? this.card,
      input: input ?? this.input,
      inputFocused: inputFocused ?? this.inputFocused,
      popover: popover ?? this.popover,
      popoverHeader: popoverHeader ?? this.popoverHeader,
      menu: menu ?? this.menu,
      menuHover: menuHover ?? this.menuHover,
      toast: toast ?? this.toast,
      surface: surface ?? this.surface,
      surfaceHover: surfaceHover ?? this.surfaceHover,
      hover: hover ?? this.hover,
      selected: selected ?? this.selected,
      muted: muted ?? this.muted,
      border: border ?? this.border,
      borderHover: borderHover ?? this.borderHover,
      inputBorderFocused: inputBorderFocused ?? this.inputBorderFocused,
      foreground: foreground ?? this.foreground,
      foregroundSubtle: foregroundSubtle ?? this.foregroundSubtle,
      foregroundSubtlest: foregroundSubtlest ?? this.foregroundSubtlest,
      foregroundInverse: foregroundInverse ?? this.foregroundInverse,
      tooltip: tooltip ?? this.tooltip,
      tooltipForeground: tooltipForeground ?? this.tooltipForeground,
      tag: tag ?? this.tag,
      accent: accent ?? this.accent,
      brand: brand ?? this.brand,
      brandButton: brandButton ?? this.brandButton,
      primary: primary ?? this.primary,
      primaryForeground: primaryForeground ?? this.primaryForeground,
      primaryHover: primaryHover ?? this.primaryHover,
      secondary: secondary ?? this.secondary,
      info: info ?? this.info,
      link: link ?? this.link,
      selection: selection ?? this.selection,
      destructive: destructive ?? this.destructive,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      scrollbar: scrollbar ?? this.scrollbar,
      scrollbarHover: scrollbarHover ?? this.scrollbarHover,
      scrollbarActive: scrollbarActive ?? this.scrollbarActive,
      track: track ?? this.track,
      grid: grid ?? this.grid,
      disabledFill: disabledFill ?? this.disabledFill,
      disabledText: disabledText ?? this.disabledText,
      okBg: okBg ?? this.okBg,
      ok: ok ?? this.ok,
      warnBg: warnBg ?? this.warnBg,
      warn: warn ?? this.warn,
      badBg: badBg ?? this.badBg,
      bad: bad ?? this.bad,
      infoBg: infoBg ?? this.infoBg,
      neutralBg: neutralBg ?? this.neutralBg,
      neutral: neutral ?? this.neutral,
      chartRtt: chartRtt ?? this.chartRtt,
      chartSecond: chartSecond ?? this.chartSecond,
    );
  }

  /// `lerp` 在明暗切换的 200ms 过渡里被 Flutter 调用；逐字段插值即可。
  @override
  HbPalette lerp(covariant HbPalette? other, double t) {
    if (other == null) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t)!;
    return HbPalette(
      background: mix(background, other.background),
      backgroundAlt: mix(backgroundAlt, other.backgroundAlt),
      sidebar: mix(sidebar, other.sidebar),
      header: mix(header, other.header),
      panel: mix(panel, other.panel),
      card: mix(card, other.card),
      input: mix(input, other.input),
      inputFocused: mix(inputFocused, other.inputFocused),
      popover: mix(popover, other.popover),
      popoverHeader: mix(popoverHeader, other.popoverHeader),
      menu: mix(menu, other.menu),
      menuHover: mix(menuHover, other.menuHover),
      toast: mix(toast, other.toast),
      surface: mix(surface, other.surface),
      surfaceHover: mix(surfaceHover, other.surfaceHover),
      hover: mix(hover, other.hover),
      selected: mix(selected, other.selected),
      muted: mix(muted, other.muted),
      border: mix(border, other.border),
      borderHover: mix(borderHover, other.borderHover),
      inputBorderFocused: mix(inputBorderFocused, other.inputBorderFocused),
      foreground: mix(foreground, other.foreground),
      foregroundSubtle: mix(foregroundSubtle, other.foregroundSubtle),
      foregroundSubtlest: mix(foregroundSubtlest, other.foregroundSubtlest),
      foregroundInverse: mix(foregroundInverse, other.foregroundInverse),
      tooltip: mix(tooltip, other.tooltip),
      tooltipForeground: mix(tooltipForeground, other.tooltipForeground),
      tag: mix(tag, other.tag),
      accent: mix(accent, other.accent),
      brand: mix(brand, other.brand),
      brandButton: mix(brandButton, other.brandButton),
      primary: mix(primary, other.primary),
      primaryForeground: mix(primaryForeground, other.primaryForeground),
      primaryHover: mix(primaryHover, other.primaryHover),
      secondary: mix(secondary, other.secondary),
      info: mix(info, other.info),
      link: mix(link, other.link),
      selection: mix(selection, other.selection),
      destructive: mix(destructive, other.destructive),
      success: mix(success, other.success),
      warning: mix(warning, other.warning),
      scrollbar: mix(scrollbar, other.scrollbar),
      scrollbarHover: mix(scrollbarHover, other.scrollbarHover),
      scrollbarActive: mix(scrollbarActive, other.scrollbarActive),
      track: mix(track, other.track),
      grid: mix(grid, other.grid),
      disabledFill: mix(disabledFill, other.disabledFill),
      disabledText: mix(disabledText, other.disabledText),
      okBg: mix(okBg, other.okBg),
      ok: mix(ok, other.ok),
      warnBg: mix(warnBg, other.warnBg),
      warn: mix(warn, other.warn),
      badBg: mix(badBg, other.badBg),
      bad: mix(bad, other.bad),
      infoBg: mix(infoBg, other.infoBg),
      neutralBg: mix(neutralBg, other.neutralBg),
      neutral: mix(neutral, other.neutral),
      chartRtt: mix(chartRtt, other.chartRtt),
      chartSecond: mix(chartSecond, other.chartSecond),
    );
  }
}

/// `context.palette`：任意组件里取当前主题的语义色。
extension HbPaletteContext on BuildContext {
  HbPalette get palette =>
      Theme.of(this).extension<HbPalette>() ?? HbPalette.light;
}
