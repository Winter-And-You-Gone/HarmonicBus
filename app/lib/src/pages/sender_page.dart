import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../util/format.dart';
import '../util/start_error.dart';
import '../widgets/hb_card.dart';
import '../widgets/level_bar.dart';
import '../widgets/status_badge.dart';

/// 采集端发送页：目标主机选择、连接状态、RTT / 已发包 / 电平。
class SenderPage extends StatefulWidget {
  const SenderPage({super.key});

  static const routeName = '/sender';

  @override
  State<SenderPage> createState() => _SenderPageState();
}

class _SenderPageState extends State<SenderPage> {
  // v1 无 mDNS 发现桥（第 6 期排期）：只有手动输入一条目标主机路径。
  static const _manual = -1;

  int _selected = _manual;
  final _manualCtrl = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _manualCtrl.dispose();
    super.dispose();
  }

  String? get _chosenHost {
    if (_selected == _manual) {
      final text = _manualCtrl.text.trim();
      return text.isEmpty ? null : text;
    }
    return null;
  }

  Future<void> _toggle({required bool running}) async {
    if (_busy) return;
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.read<SettingsController>();
    final s = settings.strings;
    final host = _chosenHost;
    if (!running && host == null) return;
    setState(() => _busy = true);
    try {
      if (running) {
        await bridge.stopSender();
      } else {
        await bridge.startSender(
          host: host!,
          deviceName: settings.effectiveDeviceName,
        );
      }
    } on Object catch (error) {
      if (!mounted) return;
      showBridgeError(context, s, error, receiver: false, stopping: running);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(s.senderTitle)),
      body: StreamBuilder<SenderSnapshot>(
        stream: bridge.senderSnapshotStream,
        initialData: SenderSnapshot.idle,
        builder: (context, snap) {
          final ss = snap.data!;
          final running = ss.running;
          // 运行中永远可按（走停止分支）；未运行时须已选定目标主机。
          final canPress = !_busy && (running || _chosenHost != null);
          return ListView(
            padding: const EdgeInsets.all(Dimens.lg),
            children: [
              Row(
                children: [
                  StatusBadge(label: linkStateLabel(s, ss.link), tone: _linkTone(ss.link)),
                  const Spacer(),
                  FilledButton.icon(
                    onPressed: canPress ? () => _toggle(running: running) : null,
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
                    label: Text(running ? s.stopSending : s.startSending),
                  ),
                ],
              ),
              const SizedBox(height: Dimens.lg),
              HbCard(
                padding: const EdgeInsets.symmetric(
                  horizontal: Dimens.lg,
                  vertical: Dimens.md,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.targetHost,
                      style: Theme.of(context)
                          .textTheme
                          .labelLarge
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: Dimens.xs),
                    Padding(
                      padding: const EdgeInsets.only(bottom: Dimens.sm),
                      child: Text(
                        s.noDiscoveredHosts,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                      ),
                    ),
                    _HostTile(
                      title: s.hostManual,
                      selected: _selected == _manual,
                      enabled: !running,
                      onTap: () => setState(() => _selected = _manual),
                    ),
                    if (_selected == _manual)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(Dimens.xl, 0, 0, Dimens.sm),
                        child: SizedBox(
                          width: 280,
                          child: TextField(
                            controller: _manualCtrl,
                            enabled: !running,
                            keyboardType: TextInputType.url,
                            decoration: InputDecoration(hintText: s.hostManualHint),
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: Dimens.lg),
              HbCard(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _StatTile(
                      label: s.rtt,
                      value: running && ss.link == SenderLinkState.connected ? fmtMs(ss.rttMs) : '—',
                    ),
                    _StatTile(
                      label: s.packetsSent,
                      value: running ? '${ss.sentPackets}' : '—',
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.level,
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                          ),
                          const SizedBox(height: 6),
                          LevelBar(dbfs: ss.levelDbfs),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: Dimens.sm),
              Text(
                s.senderFootnote,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          );
        },
      ),
    );
  }

  BadgeTone _linkTone(SenderLinkState state) => switch (state) {
        SenderLinkState.connected => BadgeTone.ok,
        SenderLinkState.connecting => BadgeTone.info,
        SenderLinkState.reconnecting => BadgeTone.warn,
        SenderLinkState.idle => BadgeTone.neutral,
      };
}

class _HostTile extends StatelessWidget {
  const _HostTile({
    required this.title,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final String title;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      enabled: enabled,
      onTap: enabled ? onTap : null,
      leading: Icon(
        selected ? Icons.check_circle : Icons.radio_button_unchecked,
        color: selected ? scheme.primary : scheme.onSurfaceVariant,
        size: 20,
      ),
      title: Text(title, style: Theme.of(context).textTheme.bodyMedium),
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
          ),
        ],
      ),
    );
  }
}
