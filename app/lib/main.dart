import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'src/bridge/api.dart';
import 'src/bridge/desktop_shell.dart';
import 'src/bridge/real_bridge.dart';
import 'src/l10n/strings.dart';
import 'src/pages/shell_page.dart';
import 'src/settings/settings_controller.dart';
import 'src/settings/settings_store.dart';
import 'src/theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // seam：真桥加载失败走 BridgeInitErrorApp（不白屏）。错误界面也需要
  // 语言——设置控制器依赖桥，故这里直接读持久化语言（失败则回退中文）。
  HarmonicBusBridge bridge;
  try {
    await RealBridge.load();
    bridge = RealBridge();
  } on Object catch (error) {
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
  }
  runApp(HarmonicBusApp(bridge: bridge, settings: settings));
}

/// 启动失败界面用的语言：直接读持久化设置（不依赖桥），超时/失败回退中文。
Future<AppLocale> _persistedLocale() async {
  try {
    final data = await const SettingsStore()
        .load()
        .timeout(const Duration(seconds: 2));
    return data.locale ?? AppLocale.zh;
  } on Object {
    return AppLocale.zh;
  }
}

/// 根组件：桥实例与设置控制器经 Provider 注入，页面只依赖抽象。
class HarmonicBusApp extends StatelessWidget {
  const HarmonicBusApp({super.key, required this.bridge, this.settings});

  final HarmonicBusBridge bridge;

  /// main 载入后的实例；测试可直接传入。为空时创建一个进程内默认控制器。
  final SettingsController? settings;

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
          ChangeNotifierProvider<SettingsController>.value(value: providedSettings),
      ],
      child: MaterialApp(
        title: 'HarmonicBus',
        theme: AppTheme.light(),
        // 单壳导航：不再用命名路由/初始路由；三个页面由 ShellPage 统一
        // 承载（首次进入后保活）。初始 section 读持久化 lastRole，null = 接收端。
        home: const ShellPage(),
      ),
    );
  }
}
