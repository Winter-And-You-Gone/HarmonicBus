import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../theme/palette.dart';
import '../theme/generated/tokens.g.dart';
import 'receiver_page.dart';
import 'sender_page.dart';
import 'settings_page.dart';

/// 侧栏导航项（测试与无文字遮挡定位用）。
const navCaptureKey = Key('nav.capture');
const navReceiveKey = Key('nav.receive');
const navSettingsKey = Key('nav.settings');

/// 外壳侧栏容器（窄屏宽度断言用）。
const shellSidebarKey = Key('shell.sidebar');

/// 手机端底部导航容器。
const shellBottomNavKey = Key('shell.bottomNav');

/// 内容区顶部当前页标题。
const shellContentTitleKey = Key('shell.contentTitle');

/// 自绘标题栏（窗口拖动 / 双击最大化区域）。
const shellTitleBarKey = Key('shell.titleBar');

/// 自绘窗口按钮。
const shellMinimizeKey = Key('shell.minimize');
const shellMaximizeKey = Key('shell.maximize');
const shellCloseKey = Key('shell.close');

/// 三个常驻页面。顺序即 [IndexedStack] 的子项顺序。
enum AppSection { capture, receive, settings }

/// 单壳导航：左侧固定栏 + 右侧内容区，顶部是整窗宽度的自绘标题栏。
///
/// 页面首次被选中时才构建，之后常驻 [IndexedStack] 不再 dispose：采集端的
/// 发现列表/输入框与诊断日志、接收端的混音台状态都原样保留。页面各自的
/// 会话启停逻辑不变——切页不触发任何 start/stop。延迟构建是为了不改变
/// 启动行为：未打开过的采集端不应在应用启动时就开始 mDNS 浏览。
///
/// 初始选中项取自持久化的 `lastRole`（null = 接收端）；用户切换导航时写回
/// `lastRole`，保持"记住上次角色"的既有行为。设置页不是角色，不写 lastRole。
class ShellPage extends StatefulWidget {
  const ShellPage({super.key, this.layout});

  /// 强制导航形态（仅测试用）。null = 按平台自动判断：Windows 用侧栏，
  /// 其余（Android/iOS）用底部导航。
  final ShellLayout? layout;

  /// 导航尺寸全部来自令牌（`ui-contract/tokens.json` 的 `control` / `nav`），
  /// 与鸿蒙端共用同一份数字。
  static const double sidebarWidth = TokControl.sidebarWidth;
  static const double sidebarCollapsedWidth = TokControl.sidebarCollapsedWidth;

  /// 手机底部导航条高度（不含系统手势条安全区）。
  static const double bottomNavHeight = TokControl.bottomNavHeight;

  /// 窗口窄于该值时侧栏只留图标（安卓手机/窄窗）。
  static const double collapseBreakpoint = 720;

  @override
  State<ShellPage> createState() => _ShellPageState();
}

/// 导航形态：桌面侧栏 / 手机底部导航。
enum ShellLayout { sidebar, bottomNav }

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
    final c = context.palette;
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    final bridge = context.read<HarmonicBusBridge>();
    final layout =
        widget.layout ??
        (!kIsWeb && Platform.isWindows
            ? ShellLayout.sidebar
            : ShellLayout.bottomNav);
    return Scaffold(
      backgroundColor: c.background,
      body: switch (layout) {
        ShellLayout.sidebar => _WindowFrame(child: _desktopBody(s, bridge)),
        ShellLayout.bottomNav => _mobileBody(s, bridge),
      },
    );
  }

  /// 桌面：顶部标题栏 + 左侧栏 + 内容区。
  Widget _desktopBody(Strings s, HarmonicBusBridge bridge) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 整窗宽度的白条：左边品牌与页面标题，右边是自绘窗口按钮。
        _TitleBar(title: _titleFor(_section, s), showWindowControls: true),
        Expanded(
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
                  // 侧栏与内容区靠底色差分层，不用垂直分隔线。
                  Expanded(child: _pages()),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  /// 手机：顶部标题栏 + 内容区 + 底部导航栏（拇指可达，不挤占内容宽度）。
  ///
  /// 底部安全区交给 [_BottomNav] 自己吃（它的白底要一直铺到屏幕底部）；
  /// 外层若先吃掉，导航条下方会露出一条页面底色的灰带。
  Widget _mobileBody(Strings s, HarmonicBusBridge bridge) {
    return SafeArea(
      bottom: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _TitleBar(title: _titleFor(_section, s), showWindowControls: false),
          Expanded(child: _pages()),
          _BottomNav(
            section: _section,
            onSelect: _select,
            bridge: bridge,
            s: s,
          ),
        ],
      ),
    );
  }

  /// 三个页面常驻 [IndexedStack]，切页不重建、不触发会话启停。
  Widget _pages() {
    return IndexedStack(
      index: _section.index,
      children: [
        _built.contains(AppSection.capture)
            ? const SenderPage()
            : const SizedBox.shrink(),
        _built.contains(AppSection.receive)
            ? ReceiverPage(
                autoStart:
                    (_settings.autoReceiveOnLaunch ||
                        receiverAutoStartDefault) &&
                    !isFlutterTestRun,
              )
            : const SizedBox.shrink(),
        _built.contains(AppSection.settings)
            ? const SettingsPage()
            : const SizedBox.shrink(),
      ],
    );
  }
}

/// 非最大化时的整窗圆角 + 1px 描边；最大化时撤掉圆角。
///
/// 原生窗口没有系统边框（window_manager `setAsFrameless`），窗口区域为全高；
/// 圆角由 Win32 侧的窗口 region 按 DPI 裁切（见 `windows/runner/win32_window.cpp`），
/// 这里画同一半径的 1px 描边，并在四条边上补 [DragToResizeArea]（frameless
/// 之后系统不再提供可拖拽的边框）。
class _WindowFrame extends StatefulWidget {
  const _WindowFrame({required this.child});

  final Widget child;

  @override
  State<_WindowFrame> createState() => _WindowFrameState();
}

class _WindowFrameState extends State<_WindowFrame> with WindowListener {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    _syncMaximized();
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  /// 原生窗口状态查询；插件不可用（单测/异常环境）时静默保持默认值。
  Future<void> _syncMaximized() async {
    try {
      final maximized = await windowManager.isMaximized();
      if (!mounted || maximized == _maximized) return;
      setState(() => _maximized = maximized);
    } on Object {
      // 无原生窗口时保持非最大化外观。
    }
  }

  @override
  void onWindowMaximize() {
    if (mounted) setState(() => _maximized = true);
  }

  @override
  void onWindowUnmaximize() {
    if (mounted) setState(() => _maximized = false);
  }

  @override
  void onWindowRestore() {
    _syncMaximized();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final radius = _maximized ? 0.0 : Dimens.radiusXl;
    final frame = DecoratedBox(
      decoration: BoxDecoration(
        color: c.background,
        borderRadius: BorderRadius.circular(radius),
        border: _maximized ? null : Border.all(color: c.border, width: 1),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: widget.child,
      ),
    );
    return DragToResizeArea(
      resizeEdgeSize: 5,
      enableResizeEdges: _maximized ? const [] : null,
      child: frame,
    );
  }
}

/// 顶部标题栏：品牌 + 页面标题 + 窗口按钮。空白处拖动窗口、双击最大化/还原。
///
/// 非 Windows（安卓）没有窗口按钮，也没有拖动/最大化手势。
class _TitleBar extends StatelessWidget {
  const _TitleBar({required this.title, required this.showWindowControls});

  final String title;
  final bool showWindowControls;

  Future<void> _toggleMaximize() async {
    try {
      if (await windowManager.isMaximized()) {
        await windowManager.unmaximize();
      } else {
        await windowManager.maximize();
      }
    } on Object {
      // 无原生窗口时忽略（单测环境）。
    }
  }

  Future<void> _startDrag() async {
    try {
      await windowManager.startDragging();
    } on Object {
      // 无原生窗口时忽略（单测环境）。
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final dragArea = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanStart: showWindowControls ? (_) => _startDrag() : null,
      onDoubleTap: showWindowControls ? _toggleMaximize : null,
      child: Padding(
        padding: const EdgeInsets.only(left: Dimens.md),
        child: Row(
          children: [
            const _BrandMark(),
            const SizedBox(width: Dimens.sm),
            Text(
              'HarmonicBus',
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                // 品牌字 12.5px 不在字号阶梯上，归到最近的 labelMedium 档。
                fontSize: TokText.labelMedium,
                fontWeight: FontWeight.w400,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(width: Dimens.md),
            Container(width: 1, height: 14, color: c.border),
            const SizedBox(width: Dimens.md),
            Expanded(
              child: Text(
                title,
                key: shellContentTitleKey,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontSize: TokText.titleMedium,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: Dimens.sm),
          ],
        ),
      ),
    );
    return Container(
      key: shellTitleBarKey,
      height: Dimens.titleBarHeight,
      decoration: BoxDecoration(
        color: c.header,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Row(
        children: [
          Expanded(child: dragArea),
          if (showWindowControls) ...[
            _WindowButton(
              buttonKey: shellMinimizeKey,
              glyph: _WindowGlyph.minimize,
              onTap: windowManager.minimize,
            ),
            _WindowButton(
              buttonKey: shellMaximizeKey,
              glyph: _WindowGlyph.maximize,
              onTap: _toggleMaximize,
            ),
            _WindowButton(
              buttonKey: shellCloseKey,
              glyph: _WindowGlyph.close,
              onTap: windowManager.close,
              danger: true,
            ),
          ],
        ],
      ),
    );
  }
}

enum _WindowGlyph { minimize, maximize, close }

/// 自绘窗口按钮：46×38，悬停浅灰；关闭悬停红底白图标。
///
/// 图标用 1px 线条自绘（Material 图标在 12px 尺寸偏粗且圆角太软），贴近
/// Windows 原生窗口按钮的观感。
class _WindowButton extends StatefulWidget {
  const _WindowButton({
    required this.buttonKey,
    required this.glyph,
    required this.onTap,
    this.danger = false,
  });

  final Key buttonKey;
  final _WindowGlyph glyph;
  final Future<void> Function() onTap;
  final bool danger;

  @override
  State<_WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<_WindowButton> {
  bool _hovered = false;

  Future<void> _run() async {
    try {
      await widget.onTap();
    } on Object {
      // 无原生窗口时忽略（单测环境）。
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final dangerHover = widget.danger && _hovered;
    final color = dangerHover ? c.onBrand : c.textSecondary;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        key: widget.buttonKey,
        behavior: HitTestBehavior.opaque,
        onTap: _run,
        child: Container(
          width: 46,
          height: Dimens.titleBarHeight,
          color: dangerHover
              ? c.destructive
              : _hovered
              ? c.hover
              : Colors.transparent,
          alignment: Alignment.center,
          child: CustomPaint(
            size: const Size(12, 12),
            painter: _GlyphPainter(glyph: widget.glyph, color: color),
          ),
        ),
      ),
    );
  }
}

class _GlyphPainter extends CustomPainter {
  const _GlyphPainter({required this.glyph, required this.color});

  final _WindowGlyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1
      ..strokeCap = StrokeCap.square
      ..style = PaintingStyle.stroke;
    final w = size.width;
    final h = size.height;
    switch (glyph) {
      case _WindowGlyph.minimize:
        canvas.drawLine(Offset(1, h / 2), Offset(w - 1, h / 2), paint);
      case _WindowGlyph.maximize:
        canvas.drawRect(Rect.fromLTWH(1, 1, w - 2.5, h - 2.5), paint);
      case _WindowGlyph.close:
        canvas
          ..drawLine(const Offset(1, 1), Offset(w - 1, h - 1), paint)
          ..drawLine(Offset(w - 1, 1), Offset(1, h - 1), paint);
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter old) =>
      old.glyph != glyph || old.color != color;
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
    final c = context.palette;
    // 列表左右内距按实拍：左 9、右 24（ZCode 那一侧固定留了滚动条槽位，
    // 所以右边看着更宽；照抄这个几何，导航块的宽度才和参考图一致）。
    return ColoredBox(
      color: c.sidebar,
      child: Padding(
        padding: EdgeInsets.only(
          left: collapsed ? 0 : TokNav.listPadLeft,
          right: collapsed ? 0 : TokNav.listPadRight,
        ),
        child: Column(
          crossAxisAlignment: collapsed
              ? CrossAxisAlignment.center
              : CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: Dimens.sm),
            _NavItem(
              itemKey: navCaptureKey,
              icon: Icons.graphic_eq_outlined,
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
              icon: Icons.speaker_outlined,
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
                        style: Theme.of(context).textTheme.labelSmall
                            ?.copyWith(color: c.textTertiary),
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
              padding: EdgeInsets.fromLTRB(
                collapsed ? 0 : Dimens.md,
                Dimens.sm,
                collapsed ? 0 : Dimens.md,
                Dimens.md,
              ),
              child: collapsed
                  ? Tooltip(
                      message: s.versionFooter,
                      child: Icon(
                        Icons.info_outline,
                        size: 14,
                        color: c.textTertiary,
                      ),
                    )
                  : Text(
                      s.versionFooter,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        fontSize: TokText.labelSmall,
                        color: c.textTertiary,
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 手机端底部导航：三项等宽，图标在上文字在下。
///
/// 手机竖屏宽度不足以同时放侧栏和内容（侧栏会挤掉一半混音台），拇指也够
/// 不到屏幕顶部，所以手机上用底部导航。选中项用 [c.accent] 底色块 +
/// [c.foreground] 文字（与桌面侧栏同一套令牌），运行状态绿点叠在图标
/// 右上角。
class _BottomNav extends StatelessWidget {
  const _BottomNav({
    required this.section,
    required this.onSelect,
    required this.bridge,
    required this.s,
  });

  final AppSection section;
  final ValueChanged<AppSection> onSelect;
  final HarmonicBusBridge bridge;
  final Strings s;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return Container(
      key: shellBottomNavKey,
      decoration: BoxDecoration(
        color: c.header,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: ShellPage.bottomNavHeight,
          child: Row(
            children: [
              _BottomNavItem(
                itemKey: navCaptureKey,
                icon: Icons.graphic_eq_outlined,
                label: s.roleCapture,
                selected: section == AppSection.capture,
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
              _BottomNavItem(
                itemKey: navReceiveKey,
                icon: Icons.speaker_outlined,
                label: s.roleReceive,
                selected: section == AppSection.receive,
                onTap: () => onSelect(AppSection.receive),
                status: StreamBuilder<ReceiverSnapshot>(
                  stream: bridge.receiverSnapshotStream,
                  initialData: ReceiverSnapshot.idle,
                  builder: (context, snap) => snap.data!.running
                      ? const _Dot()
                      : const SizedBox.shrink(),
                ),
              ),
              _BottomNavItem(
                itemKey: navSettingsKey,
                icon: Icons.settings_outlined,
                label: s.settings,
                selected: section == AppSection.settings,
                onTap: () => onSelect(AppSection.settings),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BottomNavItem extends StatelessWidget {
  const _BottomNavItem({
    required this.itemKey,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.status,
  });

  final Key itemKey;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  /// 运行状态圆点（可选），叠在图标右上角。
  final Widget? status;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final foreground = selected ? c.foreground : c.textSecondary;
    final iconWidget = Icon(icon, size: 20, color: foreground);
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Dimens.xs,
          vertical: Dimens.xs,
        ),
        child: Material(
          color: selected ? c.selected : Colors.transparent,
          borderRadius: BorderRadius.circular(Dimens.radiusLg),
          child: InkWell(
            key: itemKey,
            borderRadius: BorderRadius.circular(Dimens.radiusLg),
            onTap: onTap,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                status == null
                    ? iconWidget
                    : Stack(
                        clipBehavior: Clip.none,
                        children: [
                          iconWidget,
                          Positioned(top: -2, right: -4, child: status!),
                        ],
                      ),
                const SizedBox(height: 3),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    fontSize: TokText.labelSmall,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
                    color: foreground,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 品牌图标：黑底白波形的小方块（ZCode 图标块观感，不用彩色）。
class _BrandMark extends StatelessWidget {
  const _BrandMark();

  @override
  Widget build(BuildContext context) {
    // 用软件图标同源的图（黑底霓虹波浪），而不是再画一个图标字体。
    //
    // 之前是黑底圆角方块 + 白色 graphic_eq 图标，与 logo.png 完全不是
    // 一回事；用户反馈“软件图标已经换了，软件内的还没换”。
    // logo 本身就是黑底，所以不需要再垫一层背景色。
    return ClipRRect(
      borderRadius: BorderRadius.circular(Dimens.radiusSm),
      child: Image.asset(
        'assets/brand_mark.png',
        width: 18,
        height: 18,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.medium,
      ),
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
    final c = context.palette;
    final foreground = selected ? c.foreground : c.textSecondary;
    // 规格来自 ZCode 设置页侧栏实拍（2x 截图量得，见 tokens.json 的 nav 段）：
    // 图标 14、图标与文字间距 9、文字 14、项高 32、行距 36、圆角 12、
    // 项内左距 11。浅色主题下选中底是黑 5% 平涂（selected = #0D0D0D0D），
    // 不再是早期暗色稿的 #2B2B2B/#414141 叠色。
    final iconWidget = Icon(icon, size: TokNav.iconSize, color: foreground);
    return Tooltip(
      message: label,
      waitDuration: const Duration(milliseconds: 500),
      child: Padding(
        padding: EdgeInsets.only(
          left: collapsed ? TokNav.itemGap : 0,
          right: collapsed ? TokNav.itemGap : 0,
          bottom: TokNav.itemGap,
        ),
        child: Material(
          color: selected ? c.selected : Colors.transparent,
          borderRadius: BorderRadius.circular(TokNav.radius),
          child: InkWell(
            key: itemKey,
            borderRadius: BorderRadius.circular(TokNav.radius),
            hoverColor: c.hover,
            onTap: onTap,
            child: SizedBox(
              height: TokNav.itemHeight,
              child: Row(
                mainAxisAlignment: collapsed
                    ? MainAxisAlignment.center
                    : MainAxisAlignment.start,
                children: [
                  if (!collapsed) ...[
                    const SizedBox(width: TokNav.itemPadLeft),
                    iconWidget,
                    const SizedBox(width: TokNav.iconGap),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: TokNav.labelFont,
                          fontWeight: AppTheme.weightRegular,
                          color: foreground,
                          height: 1.2,
                        ),
                      ),
                    ),
                    ?status,
                    const SizedBox(width: Dimens.sm),
                  ] else if (status != null)
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        iconWidget,
                        Positioned(top: -2, right: -2, child: status!),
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
    final c = context.palette;
    return Container(
      width: 6,
      height: 6,
      decoration: BoxDecoration(color: c.ok, shape: BoxShape.circle),
    );
  }
}
