import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import 'receiver_page.dart';
import 'sender_page.dart';
import 'settings_page.dart';

/// 侧栏导航项（测试与无文字遮挡定位用）。
const navCaptureKey = Key('nav.capture');
const navReceiveKey = Key('nav.receive');
const navSettingsKey = Key('nav.settings');

/// 外壳侧栏容器（窄屏宽度断言用）。
const shellSidebarKey = Key('shell.sidebar');

/// 内容区顶部当前页标题。
const shellContentTitleKey = Key('shell.contentTitle');

/// 三个常驻页面。顺序即 [IndexedStack] 的子项顺序。
enum AppSection { capture, receive, settings }

/// 单壳导航：左侧固定栏 + 右侧内容区。
///
/// 页面首次被选中时才构建，之后常驻 [IndexedStack] 不再 dispose：采集端的
/// 发现列表/输入框与诊断日志、接收端的混音台状态都原样保留。页面各自的
/// 会话启停逻辑不变——切页不触发任何 start/stop。延迟构建是为了不改变
/// 启动行为：未打开过的采集端不应在应用启动时就开始 mDNS 浏览。
///
/// 初始选中项取自持久化的 `lastRole`（null = 接收端）；用户切换导航时写回
/// `lastRole`，保持"记住上次角色"的既有行为。设置页不是角色，不写 lastRole。
class ShellPage extends StatefulWidget {
  const ShellPage({super.key});

  static const double sidebarWidth = 220;
  static const double sidebarCollapsedWidth = 72;

  /// 窗口窄于该值时侧栏只留图标（安卓手机/窄窗）。
  static const double collapseBreakpoint = 720;

  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  late final SettingsController _settings;
  late AppSection _section;
  late final Set<AppSection> _built;

  @override
  void initState() {
    super.initState();
    _settings = context.read<SettingsController>();
    // main 在首帧前 await settings.load()，这里读到的是持久化结果。
    _section = switch (_settings.lastRole) {
      AppRole.capture => AppSection.capture,
      AppRole.receive || null => AppSection.receive,
    };
    _built = {_section};
  }

  void _select(AppSection section) {
    if (section == _section) return;
    setState(() {
      _section = section;
      _built.add(section);
    });
    if (section == AppSection.capture) _settings.lastRole = AppRole.capture;
    if (section == AppSection.receive) _settings.lastRole = AppRole.receive;
  }

  String _titleFor(AppSection section, Strings s) => switch (section) {
    AppSection.capture => s.senderTitle,
    AppSection.receive => s.mixerTitle,
    AppSection.settings => s.settings,
  };

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    final bridge = context.read<HarmonicBusBridge>();
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final collapsed =
                constraints.maxWidth < ShellPage.collapseBreakpoint;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  key: shellSidebarKey,
                  width: collapsed
                      ? ShellPage.sidebarCollapsedWidth
                      : ShellPage.sidebarWidth,
                  child: _Sidebar(
                    collapsed: collapsed,
                    section: _section,
                    onSelect: _select,
                    bridge: bridge,
                    s: s,
                  ),
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(
                          Dimens.lg,
                          Dimens.md,
                          Dimens.lg,
                          Dimens.md,
                        ),
                        child: Text(
                          _titleFor(_section, s),
                          key: shellContentTitleKey,
                          style: Theme.of(context).textTheme.titleMedium,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Divider(
                        height: 1,
                        color: Theme.of(context).colorScheme.outlineVariant,
                      ),
                      Expanded(
                        child: IndexedStack(
                          index: _section.index,
                          children: [
                            _built.contains(AppSection.capture)
                                ? const SenderPage()
                                : const SizedBox.shrink(),
                            _built.contains(AppSection.receive)
                                ? const ReceiverPage()
                                : const SizedBox.shrink(),
                            _built.contains(AppSection.settings)
                                ? const SettingsPage()
                                : const SizedBox.shrink(),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.collapsed,
    required this.section,
    required this.onSelect,
    required this.bridge,
    required this.s,
  });

  final bool collapsed;
  final AppSection section;
  final ValueChanged<AppSection> onSelect;
  final HarmonicBusBridge bridge;
  final Strings s;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ColoredBox(
      color: scheme.surfaceContainerLow,
      child: Column(
        crossAxisAlignment: collapsed
            ? CrossAxisAlignment.center
            : CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              collapsed ? 0 : Dimens.lg,
              Dimens.lg,
              collapsed ? 0 : Dimens.sm,
              Dimens.lg,
            ),
            child: collapsed
                ? const _BrandMark()
                : Row(
                    children: [
                      const _BrandMark(),
                      const SizedBox(width: Dimens.sm),
                      Expanded(
                        child: Text(
                          'HarmonicBus',
                          style: Theme.of(context).textTheme.titleMedium,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
          ),
          _NavItem(
            itemKey: navCaptureKey,
            icon: Icons.graphic_eq,
            label: s.roleCapture,
            selected: section == AppSection.capture,
            collapsed: collapsed,
            onTap: () => onSelect(AppSection.capture),
            status: StreamBuilder<SenderSnapshot>(
              stream: bridge.senderSnapshotStream,
              initialData: SenderSnapshot.idle,
              builder: (context, snap) =>
                  snap.data!.link == SenderLinkState.connected
                  ? const _Dot()
                  : const SizedBox.shrink(),
            ),
          ),
          _NavItem(
            itemKey: navReceiveKey,
            icon: Icons.speaker,
            label: s.roleReceive,
            selected: section == AppSection.receive,
            collapsed: collapsed,
            onTap: () => onSelect(AppSection.receive),
            status: StreamBuilder<ReceiverSnapshot>(
              stream: bridge.receiverSnapshotStream,
              initialData: ReceiverSnapshot.idle,
              builder: (context, snap) {
                final rs = snap.data!;
                if (!rs.running) return const SizedBox.shrink();
                // 折叠时只放得下圆点；展开时附带源数量。
                if (collapsed) return const _Dot();
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const _Dot(),
                    const SizedBox(width: 4),
                    Text(
                      '${rs.sources.length}',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          _NavItem(
            itemKey: navSettingsKey,
            icon: Icons.settings_outlined,
            label: s.settings,
            selected: section == AppSection.settings,
            collapsed: collapsed,
            onTap: () => onSelect(AppSection.settings),
          ),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.all(Dimens.md),
            child: collapsed
                ? Tooltip(
                    message: s.versionFooter,
                    child: Icon(
                      Icons.info_outline,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                  )
                : Text(
                    s.versionFooter,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
          ),
        ],
      ),
    );
  }
}

class _BrandMark extends StatelessWidget {
  const _BrandMark();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: 32,
      height: 32,
      decoration: BoxDecoration(
        color: scheme.primaryContainer,
        borderRadius: BorderRadius.circular(Dimens.radiusMd),
      ),
      child: Icon(Icons.graphic_eq, size: 20, color: scheme.primary),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.itemKey,
    required this.icon,
    required this.label,
    required this.selected,
    required this.collapsed,
    required this.onTap,
    this.status,
  });

  final Key itemKey;
  final IconData icon;
  final String label;
  final bool selected;
  final bool collapsed;
  final VoidCallback onTap;

  /// 运行状态圆点（可选）；接收端运行中 / 采集端已连接时显示。
  final Widget? status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = selected ? scheme.primary : scheme.onSurfaceVariant;
    final iconWidget = Icon(icon, size: 20, color: foreground);
    return Tooltip(
      message: label,
      waitDuration: const Duration(milliseconds: 500),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: collapsed ? Dimens.md : Dimens.sm,
          vertical: 2,
        ),
        child: Material(
          color: selected ? scheme.primaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
          child: InkWell(
            key: itemKey,
            borderRadius: BorderRadius.circular(Dimens.radiusMd),
            onTap: onTap,
            child: SizedBox(
              height: 40,
              child: Row(
                mainAxisAlignment: collapsed
                    ? MainAxisAlignment.center
                    : MainAxisAlignment.start,
                children: [
                  if (!collapsed) ...[
                    const SizedBox(width: Dimens.md),
                    iconWidget,
                    const SizedBox(width: Dimens.md),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelLarge?.copyWith(
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: foreground,
                        ),
                      ),
                    ),
                    ?status,
                    const SizedBox(width: Dimens.md),
                  ] else if (status != null)
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        iconWidget,
                        Positioned(top: -3, right: -3, child: status!),
                      ],
                    )
                  else
                    iconWidget,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 运行状态小圆点（接收端运行中 / 采集端已连接）。
class _Dot extends StatelessWidget {
  const _Dot();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 7,
      height: 7,
      decoration: const BoxDecoration(color: HbTone.ok, shape: BoxShape.circle),
    );
  }
}
