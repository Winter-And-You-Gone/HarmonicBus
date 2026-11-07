import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/desktop_shell.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/receiver_page.dart';
import 'package:harmonic_bus/src/pages/sender_page.dart';
import 'package:harmonic_bus/src/l10n/strings.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

/// 启动错误反馈、蓝牙黄条、链路质量徽章、托盘双语文案。
void main() {
  // 本文件大部分用例走默认 SettingsController（不 load）；超长群组名用例
  // 需要 load 才能预置群组，故统一装内存后端，避免卡在真实平台通道上。
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> pumpApp(WidgetTester tester, MockBridge bridge) async {
    useDesktopSurface(tester);
    addTearDown(bridge.dispose);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge));
  }

  testWidgets('接收端启动失败：端口占用映射为人话并保持停止态', (tester) async {
    final bridge = MockBridge(
      receiverStartError: Exception(
        'bind control TCP 0.0.0.0:46000: Address already in use (os error 10048)',
      ),
    );
    await pumpApp(tester, bridge);
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();

    await tester.tap(find.text('启动接收'));
    await tester.pumpAndSettle();

    expect(find.text('控制端口 46000 已被占用，请关闭占用该端口的程序后重试。'), findsOneWidget);
    // 未运行时不再显示「接收端未运行」空态卡片（2026-11-08 用户要求）。
    expect(find.text('接收端未运行'), findsNothing);
    expect(find.text('启动接收'), findsOneWidget);
    expect(find.text('停止接收'), findsNothing);

    // 「详情」展示底层错误；关闭后 SnackBar 已隐藏，无挂起计时器。
    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.text('错误详情'), findsOneWidget);
    expect(find.textContaining('Address already in use'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
  });

  testWidgets('接收端启动失败：输出设备缺失映射', (tester) async {
    final bridge = MockBridge(
      receiverStartError: Exception(
        'open default output: audio device unavailable: default render device: no device',
      ),
    );
    await pumpApp(tester, bridge);
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('启动接收'));
    await tester.pumpAndSettle();

    expect(find.text('未找到可用的音频输出设备，请检查系统默认播放设备后重试。'), findsOneWidget);
    // 未运行时不再显示「接收端未运行」空态卡片（2026-11-08 用户要求）。
    expect(find.text('接收端未运行'), findsNothing);
    // 让 SnackBar 自动收起，避免残留计时器。
    await tester.pump(const Duration(seconds: 7));
    await tester.pumpAndSettle();
  });

  testWidgets('采集端启动失败：地址错误映射并保持未连接', (tester) async {
    final bridge = MockBridge(
      senderStartError: Exception('peer address bad-host did not resolve'),
    );
    await pumpApp(tester, bridge);
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(find.byKey(manualHostFieldKey), 'bad host');
    await tester.pump();
    await tester.ensureVisible(find.text('开始发送'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始发送'));
    await tester.pumpAndSettle();

    expect(
      find.text('无法解析目标主机地址，请检查 IP 是否正确（例如 192.168.1.20）。'),
      findsOneWidget,
    );
    expect(find.text('未连接'), findsOneWidget);
    expect(find.text('开始发送'), findsOneWidget);
    await tester.pump(const Duration(seconds: 7));
    await tester.pumpAndSettle();
  });

  testWidgets('接收端：蓝牙默认输出显示黄条', (tester) async {
    final bridge = MockBridge(bluetoothOutput: true);
    await pumpApp(tester, bridge);
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();

    expect(find.textContaining('当前默认输出是蓝牙设备'), findsOneWidget);
    expect(find.byIcon(Icons.bluetooth_outlined), findsOneWidget);
  });

  testWidgets('接收端：启动后顶部显示链路质量徽章（最差源聚合）', (tester) async {
    final bridge = MockBridge(linkQualityOverride: LinkQuality.poor);
    await pumpApp(tester, bridge);
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();
    expect(find.text('链路 —'), findsNothing); // 未运行不显示质量徽章

    await tester.tap(find.text('启动接收'));
    await tester.pump();
    expect(find.text('链路 差'), findsOneWidget);

    await tester.tap(find.text('停止接收'));
    await tester.pump();
    expect(find.text('链路 差'), findsNothing);
  });

  testWidgets('窄屏（360dp）接收端头部不溢出', (tester) async {
    final bridge = MockBridge(linkQualityOverride: LinkQuality.poor);
    await pumpApp(tester, bridge);
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pump();

    await tester.tap(find.text('启动接收'));
    await tester.pump();
    // 溢出会以 FlutterError 让本测试失败；徽章与按钮都应仍在。
    expect(find.text('链路 差'), findsOneWidget);
    expect(find.text('停止接收'), findsOneWidget);
    await tester.tap(find.text('停止接收'));
    await tester.pump();
  });

  testWidgets('窄屏（360dp）+ 超长群组名：运行设置区不溢出', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    settings.groupName = '非常长的群组名称用来验证窄屏折行与省略号是否正常工作';
    settings.groupPassword = 'pw';
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navReceiveKey));
    // 有界泵帧（不用 pumpAndSettle）：悬停/滚动动画在窄屏下可能持续，
    // 这里只需要完成一帧布局，溢出会以 FlutterError 直接让测试失败。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.byKey(receiverJitterSelectorKey), findsOneWidget);
    expect(find.byKey(receiverGroupNameFieldKey), findsOneWidget);
    expect(find.byKey(receiverGroupPasswordFieldKey), findsOneWidget);
    // 运行设置区与源列表同处一个滚动面：设置区滚走后源列表仍可达。
    expect(find.byType(CustomScrollView), findsOneWidget);
  });

  testWidgets('原生桥加载失败界面：中英文文案与构建命令', (tester) async {
    final error = Exception('Library not found: hb_bridge.dll');

    await tester.pumpWidget(
      BridgeInitErrorApp(error: error, locale: AppLocale.en),
    );
    expect(find.text(Strings.en.initErrorTitle), findsOneWidget);
    expect(find.text(Strings.en.initErrorHint), findsOneWidget);
    expect(find.text(Strings.en.errorDetailsTitle), findsOneWidget);
    expect(find.text('cargo build --release -p hb_bridge'), findsOneWidget);
    expect(find.textContaining('Library not found'), findsOneWidget);

    await tester.pumpWidget(
      BridgeInitErrorApp(error: error, locale: AppLocale.zh),
    );
    expect(find.text('HarmonicBus 启动失败'), findsOneWidget);
    expect(find.text(Strings.zh.initErrorHint), findsOneWidget);
    expect(find.text('错误详情'), findsOneWidget);
  });

  test('托盘菜单文案随语言：zh/en 各自取 strings，且无硬编码中文残留', () {
    final zh = DesktopHost.trayMenuLabels(Strings.zh);
    final en = DesktopHost.trayMenuLabels(Strings.en);
    expect(zh.show, '显示主窗口');
    expect(zh.quit, '退出');
    expect(en.show, 'Show main window');
    expect(en.quit, 'Quit');
    expect(zh.show, isNot(en.show));
    expect(zh.quit, isNot(en.quit));

    // 回归：托盘文案曾硬编码在 desktop_shell.dart 常量里，切断与设置的联动。
    final source = File('lib/src/bridge/desktop_shell.dart').readAsStringSync();
    expect(source, contains('trayMenuLabels'));
    expect(source, isNot(contains("_showLabel")));
    expect(source, isNot(contains("'显示主窗口'")));
    expect(source, isNot(contains("'退出'")));
  });

  test('文案审计：界面层不含硬编码中文（全部经 strings.dart）', () {
    // 只扫 pages/widgets/util：bridge 的 mock 数据、注释与 gen/ 不在审计范围。
    final offenders = <String>[];
    for (final dir in ['lib/src/pages', 'lib/src/widgets', 'lib/src/util']) {
      for (final entity in Directory(dir).listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          final trimmed = line.trimLeft();
          // 跳过注释行。
          if (trimmed.startsWith('//') || trimmed.startsWith('///')) continue;
          // 剥掉行尾注释后再找中文字符串字面量。
          final code = line.split('//').first;
          final matches = RegExp(r"'[^']*[\u4e00-\u9fff][^']*'")
              .allMatches(code);
          for (final m in matches) {
            offenders.add('${entity.path}:${i + 1}: ${m.group(0)}');
          }
        }
      }
    }
    // 语言选择器自身必须用各自语言显示（'中文' / 'English'），属例外白名单。
    offenders.removeWhere(
      (o) => o.contains('settings_page.dart') && o.contains("'中文'"),
    );
    expect(offenders, isEmpty, reason: '这些中文文案应移入 strings.dart 双语表');
  });
}
