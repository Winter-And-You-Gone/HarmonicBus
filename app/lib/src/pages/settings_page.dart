import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../diagnostics/app_logs.dart';
import '../l10n/strings.dart';
import '../settings/settings_controller.dart';
import '../settings/settings_store.dart';
import '../theme/app_theme.dart';
import '../theme/palette.dart';
import '../widgets/hb_dropdown.dart';
import '../widgets/hb_field.dart';
import '../widgets/hb_settings_row.dart';

/// 设置页：设备名、界面语言、外观、开机自启（占位）、日志、诊断。
///
/// 版式照 ZCode 设置页：**一张卡片里一行一项**，左侧标题 + 描述、右侧控件
/// （ZCode `SettingsRow`，右列固定 192px）。只放软件级设置；群组/缓冲档位等
/// 运行参数在接收端/采集端页面就地编辑。
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  static const routeName = '/settings';

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    // 外壳（ShellPage）提供 Scaffold 与页面标题，这里只渲染内容。
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        Dimens.lg,
        Dimens.lg,
        Dimens.lg,
        Dimens.lg,
      ),
      children: [
        // 分组标题/描述在卡片外（ZCode 观感）：界面设置 = 语言 + 外观。
        HbSettingsGroup(
          title: s.interfaceGroup,
          description: s.interfaceGroupDesc,
          children: [
            HbSettingsRow(
              isFirst: true,
              title: s.language,
              description: s.languageDesc,
              control: const _LanguageDropdown(),
            ),
            HbSettingsRow(
              title: s.theme,
              description: s.themeDesc,
              control: const _ThemeDropdown(),
            ),
          ],
        ),
        const SizedBox(height: Dimens.xxl),
        HbSettingsGroup(
          title: s.generalGroup,
          description: s.generalGroupDesc,
          children: [
            HbSettingsRow(
              isFirst: true,
              title: s.deviceName,
              description: s.deviceNameDesc,
              control: const _DeviceNameField(),
            ),
            HbSettingsRow(
              title: s.autoStart,
              description: s.autoStartHint,
              control: Switch(value: false, onChanged: null),
            ),
            if (Platform.isWindows)
              HbSettingsRow(
                title: s.logsTitle,
                description: s.logsDesc,
                control: TextButton(
                  onPressed: () async {
                    // 日志统一写在软件安装目录的 logs\（AppLogs 负责，
                    // 装到不可写目录时才退到 LOCALAPPDATA）。
                    final dir = AppLogs.directory();
                    if (dir == null) return;
                    await dir.create(recursive: true);
                    await Process.run('explorer', [dir.path]);
                  },
                  child: Text(s.openLogs),
                ),
              ),
          ],
        ),
        const SizedBox(height: Dimens.xl),
        Text(
          s.autoSaveHint,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: c.textTertiary),
        ),
        const SizedBox(height: Dimens.xs),
        Text(
          s.versionFooter,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: c.textTertiary),
        ),
      ],
    );
  }
}

/// 语言选择：ZCode 设置行里的下拉框（不是分段按钮）。
///
/// 选项文字用**各自语言**显示（中文 / English）——这是唯一不受「界面语言」
/// 影响的文案，否则用户切到看不懂的语言就再也找不回来。
class _LanguageDropdown extends StatelessWidget {
  const _LanguageDropdown();

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    return HbDropdown<AppLocale>(
      fieldKey: const Key('settings.language'),
      label: '',
      value: settings.locale,
      onChanged: (value) => settings.locale = value,
      items: [
        HbDropdownItem(value: AppLocale.zh, label: s.languageZh),
        HbDropdownItem(value: AppLocale.en, label: s.languageEn),
      ],
    );
  }
}

/// 外观选择：跟随系统 / 浅色 / 深色。
class _ThemeDropdown extends StatelessWidget {
  const _ThemeDropdown();

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    return HbDropdown<AppThemeMode>(
      fieldKey: const Key('settings.theme'),
      label: '',
      value: settings.themeMode,
      onChanged: (value) => settings.themeMode = value,
      items: [
        HbDropdownItem(value: AppThemeMode.system, label: s.themeSystem),
        HbDropdownItem(value: AppThemeMode.light, label: s.themeLight),
        HbDropdownItem(value: AppThemeMode.dark, label: s.themeDark),
      ],
    );
  }
}

/// 设备名（软件级设置）。用 controller 而不是 `initialValue`：采集端页也有
/// 同一个值的输入框，Controller 通知过来时要能把文字换掉；`initialValue`
/// 只在首次构建生效，会留下陈旧文字。
class _DeviceNameField extends StatefulWidget {
  const _DeviceNameField();

  @override
  State<_DeviceNameField> createState() => _DeviceNameFieldState();
}

class _DeviceNameFieldState extends State<_DeviceNameField> {
  final _ctrl = TextEditingController();
  SettingsController? _settings;

  @override
  void initState() {
    super.initState();
    _settings = context.read<SettingsController>();
    _ctrl.text = _settings!.deviceName;
    _settings!.addListener(_syncFromSettings);
  }

  @override
  void dispose() {
    _settings?.removeListener(_syncFromSettings);
    _ctrl.dispose();
    super.dispose();
  }

  void _syncFromSettings() {
    final name = _settings?.deviceName;
    if (name != null && name != _ctrl.text) _ctrl.text = name;
  }

  @override
  Widget build(BuildContext context) {
    final s = context.watch<SettingsController>().strings;
    // 行式布局里标签由左侧标题承担，输入框本身不再带 label。
    return HbTextField(
      controller: _ctrl,
      hint: s.deviceNameHint,
      onChanged: (v) => context.read<SettingsController>().deviceName = v,
    );
  }
}
