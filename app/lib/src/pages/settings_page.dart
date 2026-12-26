import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../diagnostics/app_logs.dart';
import '../l10n/strings.dart';
import '../settings/settings_controller.dart';
import '../settings/settings_store.dart';
import '../theme/app_theme.dart';
import '../theme/palette.dart';
import '../widgets/hb_dropdown.dart';
import '../widgets/hb_field.dart';
import '../widgets/hb_settings_row.dart';
import '../widgets/hb_switch.dart';

/// 设置页：界面设置、通用（设备名/自动接收/开机自启）、诊断与日志。
///
/// 统一采用 ZCode 卡片 + 行式布局 + 紧凑 HbSwitch / HbDropdown / OutlinedButton，
/// 右侧控件宽度对齐，兼容浅色/暗色双主题。
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  static const routeName = '/settings';

  Future<void> _copyDiagnostics(BuildContext context, Strings s) async {
    final bridge = context.read<HarmonicBusBridge>();
    try {
      final report = await bridge.diagnostics();
      await Clipboard.setData(ClipboardData(text: report));
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(s.diagnosticsCopied),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
    } on Object catch (error) {
      debugPrint('SettingsPage: copy diagnostics failed: $error');
    }
  }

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
        Dimens.xl,
      ),
      children: [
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
        const SizedBox(height: Dimens.xl),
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
              title: s.autoReceiveOnLaunch,
              description: s.autoReceiveOnLaunchDesc,
              compactControl: true,
              control: HbSwitch(
                key: const Key('settings.autoReceiveOnLaunch'),
                value: settings.autoReceiveOnLaunch,
                semanticLabel: s.autoReceiveOnLaunch,
                onChanged: (v) => settings.autoReceiveOnLaunch = v,
              ),
            ),
            HbSettingsRow(
              title: s.autoStart,
              description: s.autoStartHint,
              compactControl: true,
              control: HbSwitch(
                key: const Key('settings.autoStart'),
                value: false,
                semanticLabel: s.autoStart,
                onChanged: null,
              ),
            ),
          ],
        ),
        const SizedBox(height: Dimens.xl),
        HbSettingsGroup(
          title: s.diagnosticsTitle,
          description: s.diagnosticsDesc,
          children: [
            if (Platform.isWindows)
              HbSettingsRow(
                isFirst: true,
                title: s.logsTitle,
                description: s.logsDesc,
                control: OutlinedButton.icon(
                  onPressed: () async {
                    final dir = AppLogs.directory();
                    if (dir == null) return;
                    await dir.create(recursive: true);
                    await Process.run('explorer', [dir.path]);
                  },
                  icon: const Icon(Icons.folder_open_outlined, size: 15),
                  label: Text(s.openLogs),
                ),
              ),
            HbSettingsRow(
              isFirst: !Platform.isWindows,
              title: s.copyDiagnostics,
              description: s.diagnosticsDesc,
              control: OutlinedButton.icon(
                key: const Key('settings.copyDiagnostics'),
                onPressed: () => _copyDiagnostics(context, s),
                icon: const Icon(Icons.content_copy_outlined, size: 15),
                label: Text(s.copyDiagnostics),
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

/// 语言选择：ZCode 设置行里的下拉框。
/// 选项文字用各自语言显示（中文 / English），不受界面语言影响。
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

/// 设备名（软件级设置，与采集端页双向同步）。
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
    return HbTextField(
      controller: _ctrl,
      hint: s.deviceNameHint,
      onChanged: (v) => context.read<SettingsController>().deviceName = v,
    );
  }
}
