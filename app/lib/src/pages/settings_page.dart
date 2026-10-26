import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';

/// 设置页：设备名、抖动档、语言（zh/en）、开机自启（占位禁用）。
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  static const routeName = '/settings';

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    final variantColor = Theme.of(context).colorScheme.onSurfaceVariant;
    return Scaffold(
      appBar: AppBar(title: Text(s.settings)),
      body: ListView(
        padding: const EdgeInsets.all(Dimens.lg),
        children: [
          TextFormField(
            initialValue: settings.deviceName,
            decoration: InputDecoration(labelText: s.deviceName, hintText: s.deviceNameHint),
            onChanged: (v) => settings.deviceName = v,
          ),
          const SizedBox(height: Dimens.xl),
          _SectionLabel(s.jitterPreset),
          const SizedBox(height: Dimens.sm),
          SegmentedButton<JitterTier>(
            segments: [
              ButtonSegment(
                value: JitterTier.wired,
                label: Text('${s.wired} · 15 ms'),
              ),
              ButtonSegment(
                value: JitterTier.wifi,
                label: Text('${s.wifi} · 40 ms'),
              ),
            ],
            selected: {settings.jitterTier},
            onSelectionChanged: (selection) => settings.jitterTier = selection.first,
          ),
          const SizedBox(height: 6),
          Text(
            s.presetHint,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: variantColor),
          ),
          const SizedBox(height: Dimens.xl),
          _SectionLabel(s.language),
          const SizedBox(height: Dimens.sm),
          SegmentedButton<AppLocale>(
            segments: const [
              ButtonSegment(value: AppLocale.zh, label: Text('中文')),
              ButtonSegment(value: AppLocale.en, label: Text('English')),
            ],
            selected: {settings.locale},
            onSelectionChanged: (selection) => settings.locale = selection.first,
          ),
          const SizedBox(height: Dimens.xl),
          // 占位：开机自启随第 5 期托盘常驻一起实现。
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(s.autoStart),
            subtitle: Text(s.autoStartHint),
            value: false,
            onChanged: null,
          ),
          const SizedBox(height: Dimens.xl),
          Text(
            s.autoSaveHint,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: variantColor),
          ),
          const SizedBox(height: Dimens.sm),
          Text(
            s.versionFooter,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: variantColor),
          ),
        ],
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: Theme.of(context)
          .textTheme
          .labelLarge
          ?.copyWith(fontWeight: FontWeight.w600),
    );
  }
}
