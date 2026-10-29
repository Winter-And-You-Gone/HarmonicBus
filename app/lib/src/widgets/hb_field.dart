import 'package:flutter/material.dart';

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
class HbTextField extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final metrics = HbMetrics.of(context);
    return TextField(
      key: fieldKey,
      controller: controller,
      enabled: enabled,
      obscureText: obscureText,
      keyboardType: keyboardType,
      onChanged: onChanged,
      autofocus: autofocus,
      textAlignVertical: TextAlignVertical.center,
      style: metrics.fieldTextStyle,
      decoration: InputDecoration(labelText: label, hintText: hint),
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
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: tone,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
