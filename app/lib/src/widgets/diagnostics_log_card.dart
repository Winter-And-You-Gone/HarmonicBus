import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../diagnostics/diagnostics_log.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';
import 'hb_card.dart';

/// 发送页底部的内存诊断日志卡片：每秒一行指标，现场直接截图或复制。
/// 不落盘；`dt` 明显大于 1.2s 时行尾带 `!!GAP`（系统冻结/限流的证据）。
class DiagnosticsLogCard extends StatelessWidget {
  const DiagnosticsLogCard({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final s = context.watch<SettingsController>().strings;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // 分组标题/描述在卡片外（与设置页、运行页一致），操作按钮跟标题走。
        Row(
          children: [
            Expanded(
              child: Text(
                s.diagnosticsLog,
                style: TextStyle(
                  fontSize: TokText.headlineMedium,
                  letterSpacing: AppTheme.trackingFor(TokText.headlineMedium),
                  fontWeight: AppTheme.weightStrong,
                  fontFamily: AppTheme.fontFamilyStrong,
                  color: c.foreground,
                  height: 1.2,
                ),
              ),
            ),
            IconButton(
              onPressed: () => DiagnosticsLog.instance.clear(),
              tooltip: s.logClear,
              icon: const Icon(Icons.delete_outline, size: 16),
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
              icon: const Icon(Icons.copy_all_outlined, size: 16),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            s.diagnosticsLogHint,
            style: TextStyle(
              fontSize: TokText.bodyMedium,
              letterSpacing: AppTheme.trackingFor(TokText.bodyMedium),
              height: 24 / TokText.bodyMedium,
              color: c.foregroundSubtle,
            ),
          ),
        ),
        const SizedBox(height: 16),
        HbCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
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
                      // 日志底比卡片再深一档：读代码块的层级。
                      color: c.background,
                      borderRadius: BorderRadius.circular(Dimens.radiusMd),
                      border: Border.all(color: c.border),
                    ),
                    child: SelectableText(
                      text.isEmpty ? s.logEmpty : text,
                      // 日志必须等宽：时间列/字段列对齐才能一眼看出间隔抖动。
                      style: AppTheme.monoTextStyle.copyWith(
                        fontSize: 11,
                        height: 1.4,
                        color: c.textSecondary,
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}
