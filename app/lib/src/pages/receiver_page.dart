import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../util/format.dart';
import '../widgets/db_slider.dart';
import '../widgets/hb_card.dart';
import '../widgets/level_bar.dart';
import '../widgets/mute_button.dart';
import '../widgets/status_badge.dart';

/// 接收端混音台：启停接收、每源电平/增益/静音与延迟·丢包·水位·欠载徽章。
class ReceiverPage extends StatelessWidget {
  const ReceiverPage({super.key});

  static const routeName = '/receiver';

  @override
  Widget build(BuildContext context) {
    final bridge = context.read<HarmonicBusBridge>();
    return Scaffold(
      appBar: AppBar(title: Text(context.watch<SettingsController>().strings.mixerTitle)),
      body: StreamBuilder<ReceiverSnapshot>(
        stream: bridge.receiverSnapshotStream,
        initialData: ReceiverSnapshot.idle,
        builder: (context, snap) {
          final rs = snap.data!;
          final s = context.watch<SettingsController>().strings;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(Dimens.lg, Dimens.md, Dimens.lg, Dimens.md),
                child: _ReceiverHeader(snapshot: rs),
              ),
              Divider(height: 1, color: Theme.of(context).colorScheme.outlineVariant),
              Expanded(
                child: !rs.running
                    ? _EmptyState(
                        icon: Icons.speaker_outlined,
                        title: s.idleNoReceiver,
                        hint: s.idleNoReceiverHint,
                      )
                    : rs.sources.isEmpty
                        ? _EmptyState(
                            icon: Icons.graphic_eq_outlined,
                            title: s.waitingSources,
                            hint: s.waitingSourcesHint,
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.all(Dimens.lg),
                            itemCount: rs.sources.length,
                            separatorBuilder: (_, _) => const SizedBox(height: Dimens.md),
                            itemBuilder: (_, i) => _SourceCard(
                              source: rs.sources[i],
                              targetMs: rs.jitterTargetMs,
                            ),
                          ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _ReceiverHeader extends StatelessWidget {
  const _ReceiverHeader({required this.snapshot});

  final ReceiverSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    final running = snapshot.running;
    return Row(
      children: [
        StatusBadge(
          label: running ? s.statusRunning : s.statusStopped,
          tone: running ? BadgeTone.ok : BadgeTone.neutral,
        ),
        const SizedBox(width: Dimens.sm),
        Expanded(
          child: Text(
            s.bufferTargetFmt.replaceFirst('{ms}', snapshot.jitterTargetMs.toStringAsFixed(0)),
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: Dimens.sm),
        FilledButton.icon(
          onPressed: () {
            if (running) {
              bridge.stopReceiver();
            } else {
              bridge.startReceiver(
                deviceName: settings.deviceName,
                jitterTier: settings.jitterTier,
              );
            }
          },
          icon: Icon(running ? Icons.stop : Icons.play_arrow),
          label: Text(running ? s.stopReceiver : s.startReceiver),
        ),
      ],
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.icon,
    required this.title,
    required this.hint,
  });

  final IconData icon;
  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Dimens.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: scheme.onSurfaceVariant),
            const SizedBox(height: Dimens.md),
            Text(
              title,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              hint,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({required this.source, required this.targetMs});

  final SourceSnapshot source;
  final double targetMs;

  @override
  Widget build(BuildContext context) {
    final bridge = context.read<HarmonicBusBridge>();
    final s = context.watch<SettingsController>().strings;
    final scheme = Theme.of(context).colorScheme;
    return HbCard(
      padding: const EdgeInsets.all(Dimens.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  source.name,
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: Dimens.sm),
              StatusBadge(
                label: s.underrunsFmt.replaceFirst('{n}', '${source.underruns}'),
                tone: source.underruns > 0 ? BadgeTone.warn : BadgeTone.neutral,
              ),
            ],
          ),
          const SizedBox(height: Dimens.sm),
          Wrap(
            spacing: Dimens.sm,
            runSpacing: 4,
            children: [
              _latencyBadge(s),
              _lossBadge(s),
              _bufferBadge(s),
            ],
          ),
          const SizedBox(height: Dimens.sm),
          LevelBar(dbfs: source.levelDbfs),
          const SizedBox(height: Dimens.sm),
          Row(
            children: [
              MuteButton(
                muted: source.muted,
                tooltip: source.muted ? s.unmute : s.mute,
                onChanged: (m) => bridge.setSourceMute(source.streamId, m),
              ),
              const SizedBox(width: Dimens.xs),
              Expanded(
                child: DbSlider(
                  value: source.gainDb,
                  onChanged: (db) => bridge.setSourceGain(source.streamId, db),
                ),
              ),
              const SizedBox(width: Dimens.xs),
              SizedBox(
                width: 64,
                child: Text(
                  fmtDb(source.gainDb),
                  textAlign: TextAlign.right,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: scheme.onSurface,
                      ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 展示启发：RTT 只是端到端延迟的一环，阈值远小于端到端目标
  /// （wired ≤50ms / wifi ≤90ms，见 docs/latency-budget.md）。
  StatusBadge _latencyBadge(Strings s) {
    final ms = source.rttMs;
    final tone = ms <= 30 ? BadgeTone.ok : ms <= 80 ? BadgeTone.warn : BadgeTone.bad;
    return StatusBadge(label: '${s.latency} ${fmtMs(ms)}', tone: tone);
  }

  StatusBadge _lossBadge(Strings s) {
    final pct = source.lossPct;
    final tone = pct < 0.5 ? BadgeTone.ok : pct < 3 ? BadgeTone.warn : BadgeTone.bad;
    return StatusBadge(label: '${s.loss} ${fmtPct(pct)}', tone: tone);
  }

  /// 水位徽章：偏离抖动目标水位越远越差。
  StatusBadge _bufferBadge(Strings s) {
    final deviation = (source.bufferedMs - targetMs).abs();
    final tone = deviation <= targetMs * 0.5
        ? BadgeTone.ok
        : deviation <= targetMs
            ? BadgeTone.warn
            : BadgeTone.bad;
    return StatusBadge(label: '${s.buffer} ${fmtMs(source.bufferedMs)}', tone: tone);
  }
}
