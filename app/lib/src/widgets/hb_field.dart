import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/metrics.dart';

/// 全应用唯一的文本输入控件。
///
/// 存在的意义不是包装 [TextField]，而是**保证所有输入框是同一个样子**：
/// 外观（高度、内边距、字号、描边、浮动标签）全部来自主题令牌
/// `ui-contract/tokens.json` → `InputDecorationTheme` + [HbMetrics]，
/// 页面只声明业务语义（标签、提示、回调）。
///
/// 触摸平台（Android）高度 44、字号 15；桌面 32 / 13。之前写死在页面里的
/// `InputDecoration(...)` 各写各的，就是"安卓输入框太小"和"同组件不同样式"
/// 的来源。
///
/// ZCode 的输入框在**聚焦时底色会从纯白变成 `neutral-50`（#fafafa）**，边框
/// 同时加深——这是它"输入框一眼就能看出被激活"的关键，Material 的
/// `InputDecoration` 没有这个状态位，所以这里自己跟焦点换 fillColor。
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
    final field = TextField(
      key: widget.fieldKey,
      controller: widget.controller,
      focusNode: _focus,
      enabled: widget.enabled,
      obscureText: widget.obscureText,
      keyboardType: widget.keyboardType,
      onChanged: widget.onChanged,
      autofocus: widget.autofocus,
      textAlignVertical: TextAlignVertical.center,
      style: metrics.fieldTextStyle,
      decoration: InputDecoration(
        // 标签放在框外上方（ZCode 的字段标签就是独立一行），不用 Material
        // 的浮动标签——那会把字压进 1px 描边的缺口里，中文一多就和边框重叠。
        hintText: widget.hint,
        fillColor: _focused ? AppColor.inputFocused : AppColor.input,
      ),
    );
    final label = widget.label;
    if (label == null || label.isEmpty) return field;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 4),
          child: Text(
            label,
            style: TextStyle(
              fontSize: metrics.fieldLabelFont,
              color: AppColor.textSecondary,
              height: 1.2,
            ),
          ),
        ),
        field,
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
