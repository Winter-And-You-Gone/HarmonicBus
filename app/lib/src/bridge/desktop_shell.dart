import 'dart:async';

import 'package:flutter/material.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'api.dart';

/// 桌面宿主集成（Windows）：窗口选项、关窗驻留托盘、托盘菜单。
///
/// 托盘走 tray_manager 0.8 的 nativeapi 面（TrayIcon/Menu 直接操作）。
/// 界面文案中文为主（zh/en 预留：本层在 Provider 树之外，
/// 无 SettingsController，先以常量呈现，接入持久化设置时一并本地化）。
class DesktopHost with WindowListener {
  DesktopHost({required this.bridge});

  final HarmonicBusBridge bridge;

  static const _windowTitle = 'HarmonicBus';
  static const _trayIconAsset = 'assets/tray_icon.ico';
  static const _showLabel = '显示主窗口';
  static const _quitLabel = '退出';

  TrayIcon? _trayIcon;
  bool _started = false;

  /// true 表示用户经托盘「退出」主动退出：onWindowClose 放行真关闭；
  /// 否则关窗 = 最小化到托盘。
  bool _quitting = false;

  /// 注册关窗拦截并初始化托盘。各步骤独立容错：宿主增强失败只记日志，
  /// 不阻塞 UI 启动。
  Future<void> start() async {
    if (_started) return;
    _started = true;
    windowManager.addListener(this);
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
      if (menu != null) icon.setContextMenu(menu);
      // Windows 默认不自动弹菜单：右键触发由这里显式指定。
      icon.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
      icon.addListener(_onTrayEvent);
      icon.setVisible(true);
      _trayIcon = icon;
    } on Object catch (error) {
      debugPrint('DesktopHost: tray init failed: $error');
    }
  }

  Menu? _buildMenu() {
    final menu = Menu.create();
    final showItem = MenuItem.createWithLabelAndType(
      _showLabel,
      MenuItemType.normal,
    );
    final quitItem = MenuItem.createWithLabelAndType(_quitLabel, MenuItemType.normal);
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

  void _onTrayEvent(TrayIconEvent event) {
    // 左键单击托盘 = 唤起主窗口。
    if (event is TrayIconClickedEvent) unawaited(showMainWindow());
  }

  Future<void> showMainWindow() async {
    await windowManager.show();
    await windowManager.focus();
  }

  /// 优雅退出：先停收发会话（bye 帧经 50ms flush 落地），再拆托盘与窗口。
  Future<void> quit() async {
    if (_quitting) return;
    _quitting = true;
    try {
      await windowManager.setPreventClose(false);
    } on Object catch (error) {
      debugPrint('DesktopHost: unset preventClose failed: $error');
    }
    try {
      await bridge.stopReceiver();
    } on Object catch (error) {
      debugPrint('DesktopHost: stopReceiver on quit failed: $error');
    }
    try {
      await bridge.stopSender();
    } on Object catch (error) {
      debugPrint('DesktopHost: stopSender on quit failed: $error');
    }
    bridge.dispose();
    try {
      _trayIcon?.dispose();
    } on Object catch (error) {
      debugPrint('DesktopHost: tray dispose failed: $error');
    }
    await windowManager.destroy();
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
Future<void> initDesktopHost(HarmonicBusBridge bridge) async {
  const windowOptions = WindowOptions(
    size: Size(1120, 780),
    minimumSize: Size(860, 600),
    center: true,
    title: 'HarmonicBus',
  );
  final host = DesktopHost(bridge: bridge);
  try {
    await windowManager.ensureInitialized();
    windowManager.waitUntilReadyToShow(windowOptions, host.start);
  } on Object catch (error) {
    debugPrint('DesktopHost: window manager unavailable: $error');
    await host.start();
  }
}

/// 桥初始化失败界面（不白屏）：说明缺什么、怎么修，并展示底层错误。
class BridgeInitErrorApp extends StatelessWidget {
  const BridgeInitErrorApp({super.key, required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) {
    const detailStyle = TextStyle(fontSize: 12, fontFamily: 'monospace');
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
                        Icon(
                          Icons.error_outline,
                          color: Theme.of(context).colorScheme.error,
                        ),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Text(
                            'HarmonicBus 启动失败',
                            style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      '核心会话组件（hb_bridge.dll）未找到或无法加载。'
                      '请确认已按仓库根目录构建 Rust 动态库：\n\n'
                      '    cargo build --release -p hb_bridge\n\n'
                      '然后重新启动本程序。详见仓库 README。',
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      '错误详情：',
                      style: TextStyle(fontWeight: FontWeight.w600),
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
