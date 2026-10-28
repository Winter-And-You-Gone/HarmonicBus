import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../util/format.dart';
import '../util/start_error.dart';
import '../widgets/db_slider.dart';
import '../widgets/hb_card.dart';
import '../widgets/level_bar.dart';
import '../widgets/metrics_chart.dart';
import '../widgets/mute_button.dart';
import '../widgets/status_badge.dart';

/// 接收端混音台：启停接收、每源电平/增益/静音与延迟·丢包·水位·欠载徽章。
class ReceiverPage extends StatelessWidget {
  const ReceiverPage({super.key});

  static const routeName = '/receiver';

  @override
  Widget build(BuildContext context) {
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    // 未启动时顶部“目标水位”跟随设置档位；启动后由快照携带会话实际目标。
    final initialSnapshot = ReceiverSnapshot(
      running: false,
      jitterTargetMs: settings.jitterTier.targetMs,
      sources: const [],
    );
    return Scaffold(
      appBar: AppBar(title: Text(s.mixerTitle)),
      body: StreamBuilder<ReceiverSnapshot>(
        stream: bridge.receiverSnapshotStream,
        initialData: initialSnapshot,
        builder: (context, snap) {
          final rs = snap.data!;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _BluetoothWarning(running: rs.running),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Dimens.lg,
                  Dimens.md,
                  Dimens.lg,
                  Dimens.md,
                ),
                child: _ReceiverHeader(snapshot: rs),
              ),
              Divider(
                height: 1,
                color: Theme.of(context).colorScheme.outlineVariant,
              ),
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
                        separatorBuilder: (_, _) =>
                            const SizedBox(height: Dimens.md),
                        itemBuilder: (_, i) => _SourceCard(
                          source: rs.sources[i],
                          targetMs: rs.jitterTargetMs,
                          maxGapMs: rs.maxArrivalGapMs,
                          avgGapMs: rs.avgArrivalGapMs,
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

class _ReceiverHeader extends StatefulWidget {
  const _ReceiverHeader({required this.snapshot});

  final ReceiverSnapshot snapshot;

  @override
  State<_ReceiverHeader> createState() => _ReceiverHeaderState();
}

class _ReceiverHeaderState extends State<_ReceiverHeader> {
  bool _busy = false;

  Future<void> _toggle({required bool running}) async {
    if (_busy) return;
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.read<SettingsController>();
    final s = settings.strings;
    setState(() => _busy = true);
    try {
      if (running) {
        await bridge.stopReceiver();
      } else {
        await bridge.startReceiver(
          deviceName: settings.effectiveDeviceName,
          jitterTier: settings.jitterTier,
          group: settings.effectiveGroupName,
          password: settings.groupPassword,
        );
      }
    } on Object catch (error) {
      // 引擎 start 失败时不会进入运行态；快照流保持/回到 stopped。
      if (!mounted) return;
      showBridgeError(context, s, error, receiver: true, stopping: running);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    final running = widget.snapshot.running;
    final quality = _worstLinkQuality(bridge, widget.snapshot.sources);
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: Dimens.sm,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  StatusBadge(
                    label: running ? s.statusRunning : s.statusStopped,
                    tone: running ? BadgeTone.ok : BadgeTone.neutral,
                  ),
                  if (running)
                    StatusBadge(
                      label: quality == null
                          ? s.linkQualityWaiting
                          : s.linkQualityFmt.replaceFirst(
                              '{q}',
                              _qualityLabel(s, quality),
                            ),
                      tone: _qualityTone(quality),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                s.bufferTargetFmt.replaceFirst(
                  '{ms}',
                  widget.snapshot.jitterTargetMs.toStringAsFixed(0),
                ),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              // 本接收端服务的群组：采集端必须属于同一群组才能入会。
              Text(
                '${s.group}: '
                '${settings.effectiveGroupName.isEmpty ? s.defaultGroup : settings.effectiveGroupName}'
                '${settings.groupPassword.isEmpty ? '' : ' · 🔒'}',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
        const SizedBox(width: Dimens.sm),
        FilledButton.icon(
          onPressed: _busy ? null : () => _toggle(running: running),
          icon: _busy
              ? SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Theme.of(context).colorScheme.onPrimary,
                  ),
                )
              : Icon(running ? Icons.stop : Icons.play_arrow),
          label: Text(running ? s.stopReceiver : s.startReceiver),
        ),
      ],
    );
  }

  /// 多源时取最差一档（保守展示），空源返回 null。
  LinkQuality? _worstLinkQuality(
    HarmonicBusBridge bridge,
    List<SourceSnapshot> sources,
  ) {
    LinkQuality? worst;
    for (final source in sources) {
      final quality = bridge.linkQuality(
        rttMs: source.rttMs,
        jitterMs: source.jitterMs,
        lossPct: source.lossPct,
      );
      if (worst == null || quality.index > worst.index) worst = quality;
    }
    return worst;
  }

  String _qualityLabel(Strings s, LinkQuality quality) => switch (quality) {
    LinkQuality.good => s.linkQualityGood,
    LinkQuality.fair => s.linkQualityFair,
    LinkQuality.poor => s.linkQualityPoor,
  };

  BadgeTone _qualityTone(LinkQuality? quality) => switch (quality) {
    null => BadgeTone.neutral,
    LinkQuality.good => BadgeTone.ok,
    LinkQuality.fair => BadgeTone.warn,
    LinkQuality.poor => BadgeTone.bad,
  };
}

/// 默认输出为蓝牙时的延迟提醒。开页检查一次，每次启停（设备可能切换）
/// 再检查一次；检测失败静默隐藏，绝不阻塞混音台。
class _BluetoothWarning extends StatefulWidget {
  const _BluetoothWarning({required this.running});

  final bool running;

  @override
  State<_BluetoothWarning> createState() => _BluetoothWarningState();
}

class _BluetoothWarningState extends State<_BluetoothWarning> {
  bool _visible = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(covariant _BluetoothWarning oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running != widget.running) _refresh();
  }

  Future<void> _refresh() async {
    final request = ++_request;
    final bridge = context.read<HarmonicBusBridge>();
    try {
      final bluetooth = await bridge.defaultOutputIsBluetooth();
      if (!mounted || request != _request) return;
      if (_visible != bluetooth) setState(() => _visible = bluetooth);
    } on Object catch (error) {
      debugPrint('ReceiverPage: defaultOutputIsBluetooth failed: $error');
      if (mounted && request == _request && _visible) {
        setState(() => _visible = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    final s = context.watch<SettingsController>().strings;
    return Container(
      width: double.infinity,
      color: HbTone.warn.withValues(alpha: 0.12),
      padding: const EdgeInsets.symmetric(
        horizontal: Dimens.lg,
        vertical: Dimens.sm,
      ),
      child: Row(
        children: [
          const Icon(Icons.bluetooth, size: 18, color: HbTone.warn),
          const SizedBox(width: Dimens.sm),
          Expanded(
            child: Text(
              s.bluetoothWarning,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: HbTone.warn),
            ),
          ),
        ],
      ),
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
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              hint,
              style: Theme.of(context).textTheme.bodySmall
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
  const _SourceCard({
    required this.source,
    required this.targetMs,
    required this.maxGapMs,
    required this.avgGapMs,
  });

  final SourceSnapshot source;
  final double targetMs;
  final double maxGapMs;
  final double avgGapMs;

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
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: Dimens.sm),
              StatusBadge(
                label: s.underrunsFmt.replaceFirst(
                  '{n}',
                  '${source.underruns}',
                ),
                tone: source.underruns > 0 ? BadgeTone.warn : BadgeTone.neutral,
              ),
              if (source.overruns > 0) ...[
                const SizedBox(width: Dimens.sm),
                StatusBadge(
                  label: s.overrunsFmt.replaceFirst(
                    '{n}',
                    '${source.overruns}',
                  ),
                  tone: BadgeTone.warn,
                ),
              ],
            ],
          ),
          const SizedBox(height: Dimens.sm),
          Wrap(
            spacing: Dimens.sm,
            runSpacing: 4,
            children: [_latencyBadge(s), _lossBadge(s), _bufferBadge(s)],
          ),
          const SizedBox(height: Dimens.sm),
          MetricsChart(
            streamId: source.streamId,
            targetMs: targetMs,
            maxGapMs: maxGapMs,
            avgGapMs: avgGapMs,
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
    final tone = ms <= 30
        ? BadgeTone.ok
        : ms <= 80
        ? BadgeTone.warn
        : BadgeTone.bad;
    return StatusBadge(label: '${s.latency} ${fmtMs(ms)}', tone: tone);
  }

  /// 与顶部链路徽章同口径：阈值取自 `hb_bridge::api::quality::link_quality`
  /// （loss 0.5 % / 2 % 分档），避免同一来源两个徽章结论相反。
  StatusBadge _lossBadge(Strings s) {
    final pct = source.lossPct;
    final tone = pct <= 0.5
        ? BadgeTone.ok
        : pct <= 2
        ? BadgeTone.warn
        : BadgeTone.bad;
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
    return StatusBadge(
      label: '${s.buffer} ${fmtMs(source.bufferedMs)}',
      tone: tone,
    );
  }
}
