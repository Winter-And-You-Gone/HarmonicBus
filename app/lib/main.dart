import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'src/bridge/api.dart';
import 'src/bridge/desktop_shell.dart';
import 'src/bridge/real_bridge.dart';
import 'src/pages/home_page.dart';
import 'src/pages/receiver_page.dart';
import 'src/pages/sender_page.dart';
import 'src/pages/settings_page.dart';
import 'src/settings/settings_controller.dart';
import 'src/theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // seam：真桥加载失败走 BridgeInitErrorApp（不白屏）。
  HarmonicBusBridge bridge;
  try {
    await RealBridge.load();
    bridge = RealBridge();
  } on Object catch (error) {
    runApp(BridgeInitErrorApp(error: error));
    return;
  }

  // 窗口 + 托盘宿主（desktop_shell）：仅 Windows 装配，安卓不加载——
  // Dart 条件导入区分不了 windows/android（两者都有 dart:io），故用平台判断；
  // 非 Windows 下不触碰 window_manager/tray_manager（安卓上二者无插件实现）。
  if (!kIsWeb && Platform.isWindows) {
    await initDesktopHost(bridge);
  }
  runApp(HarmonicBusApp(bridge: bridge));
}

/// 根组件：桥实例与设置控制器经 Provider 注入，页面只依赖抽象。
class HarmonicBusApp extends StatelessWidget {
  const HarmonicBusApp({super.key, required this.bridge});

  final HarmonicBusBridge bridge;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<HarmonicBusBridge>.value(value: bridge),
        ChangeNotifierProvider<SettingsController>(create: (_) => SettingsController()),
      ],
      child: MaterialApp(
        title: 'HarmonicBus',
        theme: AppTheme.light(),
        initialRoute: HomePage.routeName,
        routes: {
          HomePage.routeName: (_) => const HomePage(),
          ReceiverPage.routeName: (_) => const ReceiverPage(),
          SenderPage.routeName: (_) => const SenderPage(),
          SettingsPage.routeName: (_) => const SettingsPage(),
        },
      ),
    );
  }
}
