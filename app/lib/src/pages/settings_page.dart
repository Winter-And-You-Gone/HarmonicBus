import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../bridge/metrics_log.dart';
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
            decoration: InputDecoration(
              labelText: s.deviceName,
              hintText: s.deviceNameHint,
            ),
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
              ButtonSegment(
                value: JitterTier.stable,
                label: Text('${s.stable} · 85 ms'),
              ),
            ],
            selected: {settings.jitterTier},
            onSelectionChanged: (selection) =>
                settings.jitterTier = selection.first,
          ),
          const SizedBox(height: 6),
          Text(
            s.presetHint,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: variantColor),
          ),
          const SizedBox(height: Dimens.xl),
          _SectionLabel(s.group),
          const SizedBox(height: Dimens.sm),
          TextFormField(
            initialValue: settings.groupName,
            decoration: InputDecoration(
              labelText: s.group,
              hintText: s.defaultGroup,
              prefixIcon: const Icon(Icons.groups_outlined, size: 20),
            ),
            onChanged: (v) => settings.groupName = v,
          ),
          const SizedBox(height: Dimens.sm),
          TextFormField(
            initialValue: settings.groupPassword,
            obscureText: true,
            decoration: InputDecoration(
              labelText: s.groupPassword,
              hintText: s.groupPasswordHint,
              prefixIcon: const Icon(Icons.lock_outline, size: 20),
            ),
            onChanged: (v) => settings.groupPassword = v,
          ),
          const SizedBox(height: 6),
          Text(
            s.groupHint,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: variantColor),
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
            onSelectionChanged: (selection) =>
                settings.locale = selection.first,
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
          const _DiagnosticsCard(),
          if (Platform.isWindows)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () async {
                  final dir = MetricsRecorder.logDirectory();
                  if (dir == null) return;
                  await dir.create(recursive: true);
                  await Process.run('explorer', [dir.path]);
                },
                icon: const Icon(Icons.folder_open, size: 18),
                label: Text(s.openLogs),
              ),
            ),
          const SizedBox(height: Dimens.xl),
          Text(
            s.autoSaveHint,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: variantColor),
          ),
          const SizedBox(height: Dimens.sm),
          Text(
            s.versionFooter,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: variantColor),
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
      style: Theme.of(context).textTheme.labelLarge
          ?.copyWith(fontWeight: FontWeight.w600),
    );
  }
}

/// 开发/排障诊断面板：本机网卡、会话状态、发现通道健康度（Android 还含
/// 采集授权/通知权限/多播锁）。可刷新、可一键复制，方便用户把现场发回来。
class _DiagnosticsCard extends StatefulWidget {
  const _DiagnosticsCard();

  @override
  State<_DiagnosticsCard> createState() => _DiagnosticsCardState();
}

class _DiagnosticsCardState extends State<_DiagnosticsCard> {
  late Future<String> _future;

  @override
  void initState() {
    super.initState();
    _future = context.read<HarmonicBusBridge>().diagnostics();
  }

  void _refresh() {
    setState(() => _future = context.read<HarmonicBusBridge>().diagnostics());
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    final s = context.read<SettingsController>().strings;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(s.diagnosticsCopied)));
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(Dimens.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    s.diagnostics,
                    style: Theme.of(context).textTheme.labelLarge
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                IconButton(
                  onPressed: _refresh,
                  tooltip: s.diagnosticsRefresh,
                  icon: const Icon(Icons.refresh, size: 20),
                ),
              ],
            ),
            Text(
              s.diagnosticsHint,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: Dimens.sm),
            FutureBuilder<String>(
              future: _future,
              builder: (context, snap) {
                if (!snap.hasData) {
                  return const Padding(
                    padding: EdgeInsets.symmetric(vertical: Dimens.md),
                    child: Center(
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  );
                }
                final text = snap.data!;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(Dimens.sm),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: SelectableText(
                        text,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                          height: 1.35,
                        ),
                      ),
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: () => _copy(text),
                        icon: const Icon(Icons.copy_all_outlined, size: 18),
                        label: Text(s.diagnosticsCopy),
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
