import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/metrics.dart';

/// 下拉框的一项。
class HbDropdownItem<T> {
  const HbDropdownItem({required this.value, required this.label});

  final T value;
  final String label;
}

/// 全应用唯一的下拉框（复刻 ZCode 的 select 外观）。
///
/// 视觉上与 [HbTextField] 完全同源：闭合态用同一份 `InputDecorationTheme`
/// 渲染（同高、同圆角、同浮动标签、同描边），所以"输入框和下拉框长得不一样"
/// 这种事不会再发生。展开面板取自主题的 `menuTheme` / `menuButtonTheme`：
/// 白底、1px 描边、radius 6、无阴影、项高 32（触摸 44）、悬停浅灰、
/// 选中项浅蓝底 + 勾。
///
/// 尺寸与字号全部来自 `ui-contract/tokens.json`（见 [HbMetrics]）。
class HbDropdown<T> extends StatefulWidget {
  const HbDropdown({
    super.key,
    this.fieldKey,
    required this.label,
    required this.items,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  /// 挂在**锚点**上（可点击那层），测试用它定位与点击。
  final Key? fieldKey;

  final String label;
  final List<HbDropdownItem<T>> items;
  final T? value;
  final ValueChanged<T> onChanged;
  final bool enabled;

  @override
  State<HbDropdown<T>> createState() => _HbDropdownState<T>();
}

class _HbDropdownState<T> extends State<HbDropdown<T>> {
  final MenuController _controller = MenuController();
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final metrics = HbMetrics.of(context);
    final current = widget.items.firstWhere(
      (item) => item.value == widget.value,
      orElse: () => widget.items.first,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 240.0;
        return MenuAnchor(
          controller: _controller,
          style: MenuStyle(
            minimumSize: WidgetStatePropertyAll(Size(width, 0)),
            maximumSize: WidgetStatePropertyAll(
              Size(width, metrics.selectMenuMaxHeight),
            ),
            // ZCode SelectContent = `shadow-md`：闭合态的输入框本身没有阴影，
            // 只有展开的面板有一层很轻的投影（v1.5.2 曾把两者一起清零）。
            elevation: const WidgetStatePropertyAll(6),
            shadowColor: WidgetStatePropertyAll(
              Colors.black.withValues(alpha: TokSelect.menuShadowAlpha),
            ),
            shape: WidgetStatePropertyAll(
              RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(TokSelect.menuRadius),
                side: const BorderSide(color: AppColor.border),
              ),
            ),
            padding: const WidgetStatePropertyAll(
              EdgeInsets.symmetric(vertical: TokSelect.menuPadY),
            ),
          ),
          onOpen: () => setState(() => _open = true),
          onClose: () => setState(() => _open = false),
          menuChildren: [
            SingleChildScrollView(
              // 不能用 PrimaryScrollController：菜单面板自己也挂了滚动视图，
              // 两个位置共用同一个 controller 会触发 Scrollbar 的断言。
              primary: false,
              // 面板宽度＝锚点宽度：ZCode 的下拉面板与输入框左右严格对齐，
              // MenuAnchor 默认会按内容自适应（长设备名撑宽），必须锁死。
              // 面板内边距 p-1 = 4px（ZCode SelectContent），选项不再额外内缩：
              // 之前 v1.5.2 用 itemInsetX 模拟的内缩，源头其实就是这层 padding。
              child: SizedBox(
                width: width,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: TokSelect.menuPadX,
                    vertical: TokSelect.menuPadY,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final item in widget.items)
                        // ZCode：选项之间 gap-0.5（2px），靠每项上下各 1px 实现。
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 1),
                          child: MenuItemButton(
                            // 选中项**没有**底色，只是右侧多一个勾；灰底只出现在
                            // 鼠标悬停那一行（--color-menu-hover = #f0f0f0）。
                            style: const ButtonStyle(),
                            trailingIcon: item.value == current.value
                                ? const Icon(
                                    Icons.check,
                                    size: TokSelect.checkSize,
                                    color: AppColor.textSecondary,
                                  )
                                : null,
                            onPressed: () {
                              _controller.close();
                              if (item.value != widget.value) {
                                widget.onChanged(item.value);
                              }
                            },
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                item.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
          // 透明的 Material 只是给 InkWell/InputDecorator 一个"已存在"的
          // Material 祖先。没有它时 Flutter 会隐式插一个带 elevation 的
          // Material，在闭合态下拉框下方画出一圈灰影（现场反馈的"阴影"）。
          builder: (context, controller, _) => Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: widget.fieldKey,
              borderRadius: BorderRadius.circular(Dimens.radiusMd),
              onTap: widget.enabled
                  ? () => _open ? controller.close() : controller.open()
                  : null,
              child: InputDecorator(
                isEmpty: false,
                decoration: InputDecoration(
                  // 标签外置（见 HbTextField）：不用浮动标签，避免中文压边框。
                  enabled: widget.enabled,
                  // ZCode：下拉展开时（aria-expanded=true）底色转 neutral-50，
                  // 与输入框聚焦同一套反馈，闭合态是纯白。
                  fillColor: _open ? AppColor.inputFocused : AppColor.input,
                  // 自绘 1px 折线箭头：Material 的 expand_more 是实心填充字形，
                  // 笔画随字号变粗且末端是圆的；ZCode 的箭头是细线、平齐端点。
                  suffixIcon: SizedBox(
                    width: metrics.selectChevronSize,
                    height: metrics.selectChevronSize,
                    child: CustomPaint(
                      painter: _ChevronPainter(
                        up: _open,
                        color: AppColor.textSecondary,
                      ),
                    ),
                  ),
                  suffixIconConstraints: BoxConstraints(
                    minWidth: metrics.selectChevronSize + Dimens.sm,
                  ),
                ),
                child: Text(
                  current.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: metrics.fieldTextStyle,
                ),
              ),
            ),
          ),
        ).withLabel(widget.label, metrics);
      },
    );
  }
}

extension on Widget {
  /// 字段标签：框外上方一行（ZCode 的字段标签不在框内）。
  Widget withLabel(String label, HbMetrics metrics) {
    if (label.isEmpty) return this;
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
        this,
      ],
    );
  }
}

/// 音频设备下拉框（采集端「本机」卡 / 接收端「运行设置」共用）。
///
/// 首项恒为「默认设备」（值 null = 交给系统选）。持久化的设备名可能已被
/// 拔掉或改名，这时回落到默认项，而不是让下拉框显示一个不存在的幽灵值。
/// 两个页面的选中态修正逻辑必须只有一份，所以放在这里而不是各自页面里。
class AudioDeviceDropdown extends StatelessWidget {
  const AudioDeviceDropdown({
    super.key,
    this.fieldKey,
    required this.label,
    required this.defaultLabel,
    required this.devices,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  final Key? fieldKey;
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
    // 设备友好名理论上唯一，但重名/空串会让"选中哪一项"变得不确定，先清洗。
    final unique = <String>[];
    for (final device in devices) {
      final name = device.trim();
      if (name.isEmpty || unique.contains(name)) continue;
      unique.add(name);
    }
    final current = value != null && unique.contains(value) ? value : null;
    return HbDropdown<String?>(
      fieldKey: fieldKey,
      label: label,
      enabled: enabled,
      onChanged: onChanged,
      value: current,
      items: [
        HbDropdownItem<String?>(value: null, label: defaultLabel),
        for (final device in unique)
          HbDropdownItem<String?>(value: device, label: device),
      ],
    );
  }
}

/// ZCode 风格的下拉箭头：1px 折线，端点平齐。
class _ChevronPainter extends CustomPainter {
  const _ChevronPainter({required this.up, required this.color});

  final bool up;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1
      ..strokeCap = StrokeCap.butt
      ..strokeJoin = StrokeJoin.miter
      ..style = PaintingStyle.stroke;
    final w = size.width;
    final h = size.height;
    // 箭头占控件中间偏下一点：5x5 逻辑像素的 V，视觉重量与 ZCode 一致。
    final cx = w / 2;
    final cy = h / 2;
    const arm = 4.0;
    const rise = 2.5;
    final dy = up ? rise : -rise;
    canvas.drawPath(
      Path()
        ..moveTo(cx - arm, cy + dy)
        ..lineTo(cx, cy - dy)
        ..lineTo(cx + arm, cy + dy),
      paint,
    );
  }

  @override
  bool shouldRepaint(_ChevronPainter old) => old.up != up || old.color != color;
}
