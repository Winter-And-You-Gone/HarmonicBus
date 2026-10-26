import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../util/format.dart';
import '../widgets/hb_card.dart';
import 'settings_page.dart';

/// 角色选择首页：采集端 / 接收端两张大卡，卡片底部带实时状态行。
class HomePage extends StatelessWidget {
  const HomePage({super.key});

  static const routeName = '/';

  @override
  Widget build(BuildContext context) {
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    // 平台能力开关（第 5 期）：采集端/接收端在两平台全可用——Windows 走
    // WASAPI，安卓采集走 MediaProjection→JNI、接收混音走 Oboe。
    return Scaffold(
      appBar: AppBar(
        title: const Text('HarmonicBus'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            tooltip: s.settings,
            onPressed: () => Navigator.pushNamed(context, SettingsPage.routeName),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Padding(
            padding: const EdgeInsets.all(Dimens.lg),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  s.roleSelectTitle,
                  style: Theme.of(context).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: Dimens.lg),
                _RoleCard(
                  icon: Icons.graphic_eq,
                  title: s.roleCapture,
                  subtitle: s.roleCaptureDesc,
                  status: StreamBuilder<SenderSnapshot>(
                    stream: bridge.senderSnapshotStream,
                    initialData: SenderSnapshot.idle,
                    builder: (context, snap) => Text(
                      linkStateLabel(s, snap.data!.link),
                      style: _statusStyle(context),
                    ),
                  ),
                  onTap: () {
                    settings.lastRole = AppRole.capture;
                    Navigator.pushNamed(context, '/sender');
                  },
                ),
                const SizedBox(height: Dimens.md),
                _RoleCard(
                  icon: Icons.speaker,
                  title: s.roleReceive,
                  subtitle: s.roleReceiveDesc,
                  status: StreamBuilder<ReceiverSnapshot>(
                    stream: bridge.receiverSnapshotStream,
                    initialData: ReceiverSnapshot.idle,
                    builder: (context, snap) {
                      final rs = snap.data!;
                      final label = rs.running
                          ? s.runningSourcesFmt.replaceFirst('{n}', '${rs.sources.length}')
                          : s.statusNotRunning;
                      return Text(label, style: _statusStyle(context));
                    },
                  ),
                  onTap: () {
                    settings.lastRole = AppRole.receive;
                    Navigator.pushNamed(context, '/receiver');
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  TextStyle? _statusStyle(BuildContext context) => Theme.of(context)
      .textTheme
      .labelSmall
      ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);
}

class _RoleCard extends StatelessWidget {
  const _RoleCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.status,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Widget status;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return HbCard(
      onTap: onTap,
      padding: const EdgeInsets.all(Dimens.lg),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: scheme.primaryContainer,
              borderRadius: BorderRadius.circular(Dimens.radiusMd),
            ),
            child: Icon(icon, color: scheme.onPrimaryContainer),
          ),
          const SizedBox(width: Dimens.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: Dimens.sm),
          status,
          const SizedBox(width: Dimens.xs),
          Icon(Icons.chevron_right, color: scheme.onSurfaceVariant),
        ],
      ),
    );
  }
}
