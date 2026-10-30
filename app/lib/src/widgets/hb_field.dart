import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/metrics.dart';
import '../theme/palette.dart';
import 'hb_control.dart';

/// 全应用唯一的文本输入控件（ZCode `input size=lg` 的复刻）。
///
/// 为什么不再用 `InputDecorator` / `InputDecorationTheme`：
///
/// * 它的高度不是"设成 32"，而是由 `isDense` + `contentPadding` +
///   `constraints.minHeight` 三者**算**出来的，改一个另两个跟着动；
/// * 它没有 hover 状态位（ZCode 的 `hover:border-input-border-hover` 无法表达），
///   悬停时输入框没有任何反馈；
/// * 浮动标签会把中文压进 1px 描边的缺口里（v1.5.2 踩过）。
///
/// 现在和 [HbSelect] 共用同一套外框（[hbControlDecoration] +
/// [hbControlBorderColor]）：高度写死 32、内边距 12、圆角 8、描边 1px，
/// 悬停/聚焦只加深描边、底色始终纯白（zai-light 的 `input-focused` == `input`）。
class HbTextField extends StatefulWidget {
  const HbTextField({
    super.key,
    this.fieldKey,
    this.controller,
    this.label,
    this.hint,
    this.enabled = true,
    this.obscureText = false,
    this.keyboardType,
    this.onChanged,
    this.autofocus = false,
  });

  /// 挂在**内层** [TextField] 上：测试既要用它定位，也要用它读 `.controller`.
  final Key? fieldKey;

  final TextEditingController? controller;
  final String? label;
  final String? hint;
  final bool enabled;
  final bool obscureText;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onChanged;
  final bool autofocus;

  @override
  State<HbTextField> createState() => _HbTextFieldState();
}

class _HbTextFieldState extends State<HbTextField> {
  final FocusNode _focus = FocusNode();
  bool _hovered = false;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocusChange);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChange);
    _focus.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    if (_focused != _focus.hasFocus) {
      setState(() => _focused = _focus.hasFocus);
    }
  }

  @override
  Widget build(BuildContext context) {
    final metrics = HbMetrics.of(context);
    final c = context.palette;
    final border = hbControlBorderColor(
      palette: c,
      enabled: widget.enabled,
      hovered: _hovered,
      active: _focused,
    );

    final field = MouseRegion(
      cursor: widget.enabled
          ? SystemMouseCursors.text
          : SystemMouseCursors.basic,
      onEnter: (_) {
        if (widget.enabled) setState(() => _hovered = true);
      },
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        // ZCode 的输入框是 `transition-colors`，描边颜色渐变而不是硬切。
        duration: const Duration(milliseconds: 100),
        curve: Curves.easeOut,
        height: metrics.fieldHeight,
        alignment: Alignment.centerLeft,
        // 下内边距比上多 4px：居中后文字整体上移 2px，抵消中文基线偏上
        // （见 HbMetrics.fieldOpticalBottomOffset 的说明）。
        padding: EdgeInsets.only(
          left: metrics.fieldPadX,
          right: metrics.fieldPadX,
          bottom: metrics.fieldOpticalBottomOffset,
        ),
        decoration: hbControlDecoration(palette: c, borderColor: border),
        // 桌面平台的 MaterialScrollBehavior 会给**每一个**可滚动区域自动套
        // Scrollbar —— 包括单行 TextField 内部那个横向 Scrollable。文本不长时
        // 它照样画一条占满宽的浅灰 thumb，看起来就是输入框中间横着一条灰线。
        // 单行输入框永远不需要滚动条。
        child: ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: TextField(
            key: widget.fieldKey,
            controller: widget.controller,
            focusNode: _focus,
            enabled: widget.enabled,
            obscureText: widget.obscureText,
            keyboardType: widget.keyboardType,
            onChanged: widget.onChanged,
            autofocus: widget.autofocus,
            style: metrics.fieldTextStyle(context),
            cursorColor: c.foreground,
            cursorWidth: 1,
            // 不要设 textAlignVertical: center —— 在 isCollapsed 下它会把
            // 文字压到框底（v1.6.1"文字不居中"的真凶）。默认对齐即可。
            // 边框/底色/内边距全部由外层 Container 负责：这里必须是"零装饰"的
            // 裸输入。注意六个状态边框都要显式置空——`border` 只是兜底，
            // 主题里的 `InputDecorationTheme.enabledBorder`（OutlineInputBorder
            // 圆角 8）优先级更高，会把内嵌圆角矩形再画一遍（表现为输入框里
            // 多出一条浅灰线 + 一圈内框）。
            decoration: InputDecoration(
              isCollapsed: true,
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              disabledBorder: InputBorder.none,
              errorBorder: InputBorder.none,
              focusedErrorBorder: InputBorder.none,
              contentPadding: EdgeInsets.zero,
              hintText: (widget.hint?.isEmpty ?? true) ? null : widget.hint,
              hintStyle: TextStyle(
                fontSize: metrics.fieldHintFont,
                fontWeight: AppTheme.weightRegular,
                height: 1.2,
                color: c.textTertiary,
              ),
            ),
          ),
        ),
      ),
    );

    // ZCode 的禁用态是整体 opacity-50，不是换一套颜色。
    final usable = widget.enabled
        ? field
        : Opacity(opacity: TokSwitch.disabledOpacity, child: field);

    final label = widget.label;
    if (label == null || label.isEmpty) return usable;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 4),
          child: Text(label, style: metrics.fieldLabelStyle(context)),
        ),
        usable,
      ],
    );
  }
}

/// 页内提示条（采集到静音 / 连接问题 / 平台不支持 …）。
///
/// 以前每个页面各自拼 `Container + 描边 + Icon + Text`，字号与内边距各不相同；
/// 现在只有这一份实现，尺寸取自 `tokens.json` 的 `notice`。
class HbNotice extends StatelessWidget {
  const HbNotice({
    super.key,
    required this.message,
    required this.tone,
    this.icon,
  });

  final String message;
  final Color tone;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: TokNotice.padX,
        vertical: TokNotice.padY,
      ),
      decoration: BoxDecoration(
        color: tone.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(TokNotice.radius),
        border: Border.all(color: tone.withValues(alpha: 0.25)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (icon != null) ...[
            Icon(icon, size: TokNotice.iconSize, color: tone),
            const SizedBox(width: TokNotice.iconGap),
          ],
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: tone),
            ),
          ),
        ],
      ),
    );
  }
}
