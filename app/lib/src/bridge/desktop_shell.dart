import 'dart:async';

import 'package:flutter/material.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../l10n/strings.dart';
import '../settings/settings_controller.dart';
import 'api.dart';

/// 桌面宿主集成（Windows）：窗口选项、关窗驻留托盘、托盘菜单。
///
/// 托盘走 tray_manager 0.8 的 nativeapi 面（TrayIcon/Menu 直接操作）。
/// 菜单文案跟随 [SettingsController.locale]（启动前已从持久化设置载入），
/// 语言切换时重建菜单。
class DesktopHost with WindowListener {
  DesktopHost({required this.bridge, required this.settings});

  final HarmonicBusBridge bridge;
  final SettingsController settings;

  static const _windowTitle = 'HarmonicBus';
  static const _trayIconAsset = 'assets/tray_icon.ico';

  TrayIcon? _trayIcon;
  bool _started = false;

  /// 已写入原生菜单的语言；设备名等其它设置变化不需要重建菜单。
  String? _menuLocaleName;

  /// true 表示用户经托盘「退出」主动退出：onWindowClose 放行真关闭；
  /// 否则关窗 = 最小化到托盘。
  bool _quitting = false;

  /// 注册关窗拦截并初始化托盘。各步骤独立容错：宿主增强失败只记日志，
  /// 不阻塞 UI 启动。
  Future<void> start() async {
    if (_started) return;
    _started = true;
    windowManager.addListener(this);
    settings.addListener(_onSettingsChanged);
    try {
      await windowManager.setPreventClose(true);
    } on Object catch (error) {
      debugPrint('DesktopHost: setPreventClose failed: $error');
    }
    await _initTray();
  }

  Future<void> _initTray() async {
    try {
      final icon = TrayIcon.create();
      if (icon == null) {
        debugPrint('DesktopHost: tray icon unavailable');
        return;
      }
      // 图标加载失败不致命：托盘仍在（无图状态），退出走窗口路径。
      icon.icon = ImageAsset.fromAsset(_trayIconAsset);
      icon.setTooltip(_windowTitle);
      final menu = _buildMenu();
      if (menu != null) {
        icon.setContextMenu(menu);
        _menuLocaleName = settings.locale.name;
      }
      // Windows 默认不自动弹菜单：右键触发由这里显式指定。
      icon.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
      icon.addListener(_onTrayEvent);
      icon.setVisible(true);
      _trayIcon = icon;
    } on Object catch (error) {
      debugPrint('DesktopHost: tray init failed: $error');
    }
  }

  /// 语言切换后重建菜单标签；托盘尚未初始化时由 _initTray 用当前语言构建。
  void _onSettingsChanged() {
    final icon = _trayIcon;
    if (icon == null) return;
    if (_menuLocaleName == settings.locale.name) return;
    try {
      final menu = _buildMenu();
      if (menu != null) {
        icon.setContextMenu(menu);
        _menuLocaleName = settings.locale.name;
      }
    } on Object catch (error) {
      debugPrint('DesktopHost: tray menu refresh failed: $error');
    }
  }

  Menu? _buildMenu() {
    final labels = trayMenuLabels(settings.strings);
    final menu = Menu.create();
    final showItem = MenuItem.createWithLabelAndType(
      labels.show,
      MenuItemType.normal,
    );
    final quitItem = MenuItem.createWithLabelAndType(
      labels.quit,
      MenuItemType.normal,
    );
    if (menu == null || showItem == null || quitItem == null) return null;
    showItem.addListener((event) {
      if (event is MenuItemClickedEvent) unawaited(showMainWindow());
    });
    quitItem.addListener((event) {
      if (event is MenuItemClickedEvent) unawaited(quit());
    });
    menu.addItem(showItem);
    menu.addItem(quitItem);
    return menu;
  }

  /// Tray labels for a locale. Pure so the bilingual mapping is testable
  /// without native menu handles (widget tests cannot create a tray icon).
  @visibleForTesting
  static ({String show, String quit}) trayMenuLabels(Strings s) =>
      (show: s.trayShow, quit: s.trayQuit);

  void _onTrayEvent(TrayIconEvent event) {
    // 左键单击托盘 = 唤起主窗口。
    if (event is TrayIconClickedEvent) unawaited(showMainWindow());
  }

  Future<void> showMainWindow() async {
    await windowManager.show();
    await windowManager.focus();
  }

  /// 优雅退出：先停收发会话（bye 帧经 50ms flush 落地），再落盘设置、
  /// 拆托盘与窗口。
  ///
  /// 卡顿来源（现场：托盘「退出」卡住几秒）：
  ///  1. 停止流程本身要发 bye + 等 50ms flush + 拆线程（毫秒级，可接受）；
  ///  2. mDNS 注销/关停原先各等 1–2 秒（已改为 200/100ms 上限）；
  ///  3. 每一步都串行 await，任一环节卡住就把整个退出拖住。
  /// 这里给每一步单独设上限，并在最后 `exit(0)` 兜底——窗口先关掉，
  /// 用户感知是"立即退出"，清理在后台完成。
  Future<void> quit() async {
    if (_quitting) return;
    _quitting = true;
    settings.removeListener(_onSettingsChanged);
    try {
      await windowManager.setPreventClose(false);
    } on Object catch (error) {
      debugPrint('DesktopHost: unset preventClose failed: $error');
    }

    // 用户先看到窗口消失：后续清理即使超时也不影响观感。
    try {
      await windowManager.hide().timeout(const Duration(milliseconds: 300));
    } on Object catch (_) {}

    /// 单步超时：超时只记日志，继续下一步（退出路径不能因单点卡住而挂住）。
    Future<void> step(String name, Future<void> Function() action) async {
      try {
        await action().timeout(const Duration(milliseconds: 800));
      } on Object catch (error) {
        debugPrint('DesktopHost: $name on quit failed: $error');
      }
    }

    await step('stopReceiver', bridge.stopReceiver);
    await step('stopSender', bridge.stopSender);
    await step('settings.flush', settings.flush);
    bridge.dispose();
    try {
      _trayIcon?.dispose();
    } on Object catch (error) {
      debugPrint('DesktopHost: tray dispose failed: $error');
    }
    await step('windowManager.destroy', windowManager.destroy);
  }

  @override
  void onWindowClose() {
    if (_quitting) return;
    // 关窗 = 驻留托盘；会话继续收发，真正退出只走托盘「退出」。
    unawaited(windowManager.hide());
  }
}

/// 桌面宿主引导：窗口选项 + ready 回调里启动关窗拦截/托盘。
/// window_manager 不可用时降级为直接启动（无托盘/无关窗拦截）。
Future<void> initDesktopHost(
  HarmonicBusBridge bridge, {
  required SettingsController settings,
}) async {
  const windowOptions = WindowOptions(
    size: Size(1120, 780),
    minimumSize: Size(860, 600),
    center: true,
    title: 'HarmonicBus',
  );
  final host = DesktopHost(bridge: bridge, settings: settings);
  try {
    await windowManager.ensureInitialized();
    windowManager.waitUntilReadyToShow(windowOptions, host.start);
  } on Object catch (error) {
    debugPrint('DesktopHost: window manager unavailable: $error');
    await host.start();
  }
}

/// 桥初始化失败界面（不白屏）：说明缺什么、怎么修，并展示底层错误。
///
/// 文案按持久化的界面语言显示——此时 [SettingsController] 尚未创建，
/// 调用方（main）负责先读 `SettingsStore` 再构造本界面。
class BridgeInitErrorApp extends StatelessWidget {
  const BridgeInitErrorApp({
    super.key,
    required this.error,
    this.locale = AppLocale.zh,
  });

  final Object error;
  final AppLocale locale;

  @override
  Widget build(BuildContext context) {
    final s = Strings.of(locale);
    const detailStyle = TextStyle(fontSize: 12, fontFamily: 'monospace');
    final scheme = Theme.of(context).colorScheme;
    return MaterialApp(
      title: 'HarmonicBus',
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Card(
              margin: const EdgeInsets.all(24),
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.error_outline, color: scheme.error),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            s.initErrorTitle,
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(s.initErrorLead),
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const SelectableText(
                        'cargo build --release -p hb_bridge',
                        style: detailStyle,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(s.initErrorHint),
                    const SizedBox(height: 16),
                    Text(
                      s.errorDetailsTitle,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 8),
                    Flexible(
                      child: SingleChildScrollView(
                        child: SelectableText(
                          error.toString(),
                          style: detailStyle,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
