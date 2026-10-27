import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../diagnostics/diagnostics_log.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';

/// 发送页底部的内存诊断日志卡片：每秒一行指标，现场直接截图或复制。
/// 不落盘；`dt` 明显大于 1.2s 时行尾带 `!!GAP`（系统冻结/限流的证据）。
class DiagnosticsLogCard extends StatelessWidget {
  const DiagnosticsLogCard({super.key});

  @override
  Widget build(BuildContext context) {
    final s = context.watch<SettingsController>().strings;
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(Dimens.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.terminal, size: 18, color: scheme.onSurfaceVariant),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    s.diagnosticsLog,
                    style: Theme.of(context).textTheme.labelLarge
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                IconButton(
                  onPressed: () => DiagnosticsLog.instance.clear(),
                  tooltip: s.logClear,
                  icon: const Icon(Icons.delete_outline, size: 18),
                ),
                IconButton(
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: DiagnosticsLog.instance.tail(60)),
                    );
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text(s.logCopied)));
                  },
                  tooltip: s.logCopy,
                  icon: const Icon(Icons.copy_all_outlined, size: 18),
                ),
              ],
            ),
            Text(
              s.diagnosticsLogHint,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            StreamBuilder<List<String>>(
              stream: DiagnosticsLog.instance.stream,
              initialData: DiagnosticsLog.instance.lines,
              builder: (context, snap) {
                final lines = snap.data ?? const <String>[];
                final text = lines.length > 16
                    ? lines.sublist(lines.length - 16).join('\n')
                    : lines.join('\n');
                return Container(
                  padding: const EdgeInsets.all(Dimens.sm),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: SelectableText(
                    text.isEmpty ? s.logEmpty : text,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10,
                      height: 1.3,
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
