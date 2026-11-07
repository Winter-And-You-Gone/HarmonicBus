import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import 'src/bridge/api.dart';
import 'src/bridge/desktop_shell.dart';
import 'src/bridge/real_bridge.dart';
import 'src/diagnostics/app_logs.dart';
import 'src/l10n/strings.dart';
import 'src/pages/shell_page.dart';
import 'src/settings/settings_controller.dart';
import 'src/settings/settings_store.dart';
import 'src/theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 日志目录先就位：Android 需要问原生要 files 目录（Dart 侧拿不到权威路径）。
  // 失败静默——写日志永远不能影响启动。
  await AppLogs.init();

  // 启动即写一行日志：日志落盘到软件自己的目录（Windows 安装目录、Android
  // 应用私有 files/logs），只保留最近一天；没有这行的话，用户只有在采集端
  // 真正发送时才会看到文件出现。
  AppLogs.add(
    'app start version=${Strings.of(AppLocale.zh).versionFooter} '
    'exe=${Platform.resolvedExecutable} '
    'logs=${AppLogs.currentFilePath()} '
    'fallbackDir=${AppLogs.usingFallbackDirectory}',
  );

  // seam：真桥加载失败走 BridgeInitErrorApp（不白屏）。错误界面也需要
  // 语言——设置控制器依赖桥，故这里直接读持久化语言（失败则回退中文）。
  HarmonicBusBridge bridge;
  try {
    await RealBridge.load();
    bridge = RealBridge();
  } on Object catch (error) {
    AppLogs.add('bridge init failed: $error');
    runApp(BridgeInitErrorApp(error: error, locale: await _persistedLocale()));
    return;
  }

  // 设置在任何 UI/托盘出现前载入（设备名/档位/语言/上次角色）。
  final settings = SettingsController(bridge: bridge);
  await settings.load();

  // 窗口 + 托盘宿主（desktop_shell）：仅 Windows 装配，安卓不加载——
  // Dart 条件导入区分不了 windows/android（两者都有 dart:io），故用平台判断；
  // 非 Windows 下不触碰 window_manager/tray_manager（安卓上二者无插件实现）。
  if (!kIsWeb && Platform.isWindows) {
    await initDesktopHost(bridge, settings: settings);
    await _configureWindowChrome();
  }
  runApp(HarmonicBusApp(bridge: bridge, settings: settings));
}

/// 自绘标题栏对应的窗口项（ZCode 观感）：去掉系统边框与系统按钮，整窗交给
/// Flutter 画（标题条 + 三个窗口按钮见 ShellPage）。
///
/// 必须在首帧前调用：Flutter runner 在首帧回调里才 Show 窗口，此时改窗口
/// 样式不会闪一下系统标题栏。失败只记日志——退化成普通窗口也不影响功能。
Future<void> _configureWindowChrome() async {
  try {
    // 插件用 ensureInitialized 记录的 HWND 定位主窗口；重复调用是幂等的。
    await windowManager.ensureInitialized();
    await windowManager.setAsFrameless();
    await windowManager.setResizable(true);
    await windowManager.setMinimizable(true);
    await windowManager.setMaximizable(true);
    // frameless 下 DWM 默认不给投影；显式打开让窗口边缘不糊在桌面上。
    await windowManager.setHasShadow(true);
  } on Object catch (error) {
    debugPrint('main: window chrome setup failed: $error');
  }
}

/// 启动失败界面用的语言：直接读持久化设置（不依赖桥），超时/失败回退中文。
Future<AppLocale> _persistedLocale() async {
  try {
    final data = await const SettingsStore().load().timeout(
      const Duration(seconds: 2),
    );
    return data.locale ?? AppLocale.zh;
  } on Object {
    return AppLocale.zh;
  }
}

/// 根组件：桥实例与设置控制器经 Provider 注入，页面只依赖抽象。
class HarmonicBusApp extends StatelessWidget {
  const HarmonicBusApp({
    super.key,
    required this.bridge,
    this.settings,
    this.layout,
  });

  final HarmonicBusBridge bridge;

  /// main 载入后的实例；测试可直接传入。为空时创建一个进程内默认控制器。
  final SettingsController? settings;

  /// 强制导航形态（仅测试用；null = 按平台自动判断）。
  final ShellLayout? layout;

  @override
  Widget build(BuildContext context) {
    final providedSettings = settings;
    return MultiProvider(
      providers: [
        Provider<HarmonicBusBridge>.value(value: bridge),
        if (providedSettings == null)
          ChangeNotifierProvider<SettingsController>(
            create: (_) => SettingsController(bridge: bridge),
          )
        else
          ChangeNotifierProvider<SettingsController>.value(
            value: providedSettings,
          ),
      ],
      // 主题模式是用户设置（跟随系统 / 浅色 / 暗色）：读懂 SettingsController，
      // 用 MaterialApp.themeMode 切换。两套 ThemeData 都预先构造好，切换只换
      // ThemeData，不重建任何页面状态（页面保活不受影响）。
      child: Consumer<SettingsController>(
        builder: (context, settings, _) => MaterialApp(
          title: 'HarmonicBus',
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: switch (settings.themeMode) {
            AppThemeMode.system => ThemeMode.system,
            AppThemeMode.light => ThemeMode.light,
            AppThemeMode.dark => ThemeMode.dark,
          },
          // 单壳导航：不再用命名路由/初始路由；三个页面由 ShellPage 统一
          // 承载（首次进入后保活）。初始 section 读持久化 lastRole，null = 接收端。
          home: ShellPage(layout: layout),
        ),
      ),
    );
  }
}
