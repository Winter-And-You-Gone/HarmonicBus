import 'package:flutter/material.dart';

import 'hb_select.dart';

/// 下拉框的一项。
///
/// 保留这个类型是为了页面侧 API 稳定：页面只认识"值和文字"，不该关心
/// 触发器与弹层是自绘还是 Material。
class HbDropdownItem<T> {
  const HbDropdownItem({required this.value, required this.label});

  final T value;
  final String label;
}

/// 全应用唯一的下拉框（ZCode `select` 的像素级复刻）。
///
/// 实现全部在 [HbSelect]：自绘触发器（不用 `InputDecorator`）、
/// `OverlayEntry` + `CompositedTransformFollower` 弹层、自绘选项与细勾。
/// 这里只做"业务类型 → 选项列表"的翻译，不再承担任何视觉逻辑。
///
/// 尺寸、颜色、圆角全部来自 `ui-contract/tokens.json` 的 `select.*`；
/// 页面上不要再出现 `DropdownButton` / `DropdownMenu` / `PopupMenuButton`。
class HbDropdown<T> extends StatelessWidget {
  const HbDropdown({
    super.key,
    this.fieldKey,
    required this.label,
    required this.items,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  /// 挂在触发器上（可点击那层），测试用它定位与点击。
  final Key? fieldKey;

  final String label;
  final List<HbDropdownItem<T>> items;
  final T? value;
  final ValueChanged<T> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return HbSelect<T>(
      fieldKey: fieldKey,
      label: label,
      enabled: enabled,
      value: value,
      onChanged: onChanged,
      options: [
        for (final item in items)
          HbSelectOption<T>(value: item.value, label: item.label),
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
