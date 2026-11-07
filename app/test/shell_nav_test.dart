import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/sender_page.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:harmonic_bus/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 单壳侧栏导航：初始 section（lastRole）、切页保活、窄屏折叠。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<(MockBridge, SettingsController)> pumpShell(
    WidgetTester tester, {
    Size surface = const Size(1120, 780),
    AppRole? lastRole,
    ShellLayout layout = ShellLayout.sidebar,
  }) async {
    tester.view.physicalSize = surface;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    if (lastRole != null) settings.lastRole = lastRole;
    await tester.pumpWidget(
      HarmonicBusApp(bridge: bridge, settings: settings, layout: layout),
    );
    return (bridge, settings);
  }

  String contentTitle(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(shellContentTitleKey)).data!;

  testWidgets('lastRole 为 null：启动默认选中接收端', (tester) async {
    final (_, settings) = await pumpShell(tester);
    expect(settings.lastRole, isNull);
    expect(contentTitle(tester), '接收端 · 混音台');
    expect(find.text('启动接收'), findsOneWidget);
    // 未打开过的页面尚未构建（不会在启动时就开始 mDNS 浏览）。
    expect(find.text('开始发送'), findsNothing);
    expect(find.text('设备名'), findsNothing);
  });

  testWidgets('lastRole=capture：启动选中采集端', (tester) async {
    final (_, settings) = await pumpShell(tester, lastRole: AppRole.capture);
    expect(settings.lastRole, AppRole.capture);
    expect(contentTitle(tester), '采集端 · 发送');
    // 「自动发现」小标题已移除（2026-11-07 用户要求）。
    expect(find.text('自动发现'), findsNothing);
  });

  testWidgets('切页保活：采集端手动输入与发现列表在切走再回来后仍在', (tester) async {
    await pumpShell(tester);
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();

    // 等 MockBridge 发现列表就绪，再手动输入一段文本。
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('客厅接收端'), findsOneWidget);
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(find.byKey(manualHostFieldKey), '192.168.1.99');
    await tester.pump();

    // 切到接收端，再切到设置，最后回到采集端。
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();
    expect(find.byKey(manualHostFieldKey), findsNothing);
    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();

    // 输入框内容与发现列表都还在（没有重建页面）。
    final field = tester.widget<TextField>(find.byKey(manualHostFieldKey));
    expect(field.controller?.text, '192.168.1.99');
    expect(find.text('客厅接收端'), findsOneWidget);
    expect(find.text('书房接收端'), findsOneWidget);
  });

  testWidgets('切页不触发会话启停：接收保持运行，切走再回来仍在跑', (tester) async {
    await pumpShell(tester);
    await tester.tap(find.text('启动接收'));
    await tester.pump();
    expect(find.text('停止接收'), findsOneWidget);

    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();
    // 设置页里没有接收端控件；再切回来仍是运行态。
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();
    expect(find.text('停止接收'), findsOneWidget);
    expect(find.text('客厅 PC'), findsOneWidget);

    await tester.tap(find.text('停止接收'));
    await tester.pump();
  });

  testWidgets('窄屏 600 宽：侧栏折叠为图标且不溢出、导航仍可点', (tester) async {
    await pumpShell(tester, surface: const Size(600, 800));
    expect(tester.takeException(), isNull);

    final sidebar = tester.getSize(find.byKey(shellSidebarKey));
    expect(sidebar.width, ShellPage.sidebarCollapsedWidth);
    // 折叠后隐藏文字（Tooltip 不是 Text，不会命中），图标仍在。
    expect(find.text('采集端'), findsNothing);
    expect(find.text('接收端'), findsNothing);

    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    expect(contentTitle(tester), '采集端 · 发送');
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();
    expect(contentTitle(tester), '设置');
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面宽度：侧栏 220 宽并显示文字', (tester) async {
    await pumpShell(tester, surface: const Size(1120, 780));
    expect(
      tester.getSize(find.byKey(shellSidebarKey)).width,
      ShellPage.sidebarWidth,
    );
    expect(find.text('采集端'), findsOneWidget);
    expect(find.text('接收端'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);
    expect(find.text('HarmonicBus'), findsOneWidget);
    // 侧栏底部版本号（设置页也有一份，因此至少一处）。
    expect(find.textContaining('HarmonicBus v'), findsWidgets);
  });

  testWidgets('自绘标题栏：38 高、整窗宽、含页面标题与三个窗口按钮', (tester) async {
    await pumpShell(tester);
    final bar = tester.getSize(find.byKey(shellTitleBarKey));
    expect(bar.height, Dimens.titleBarHeight);
    // 标题栏横跨整窗，侧栏在它下面。
    expect(bar.width, 1120);

    expect(contentTitle(tester), '接收端 · 混音台');
    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();
    expect(contentTitle(tester), '设置');

    // Windows 桌面才画窗口按钮。
    expect(find.byKey(shellMinimizeKey), findsOneWidget);
    expect(find.byKey(shellMaximizeKey), findsOneWidget);
    expect(find.byKey(shellCloseKey), findsOneWidget);
  });

  testWidgets('自绘标题栏：窗口按钮在无原生窗口时静默失败', (tester) async {
    await pumpShell(tester);
    // 单测环境没有真实窗口；插件调用失败必须被吞掉，否则用户点一下崩一次。
    await tester.tap(find.byKey(shellMinimizeKey));
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(shellMaximizeKey));
    await tester.pump();
    expect(tester.takeException(), isNull);

    // 关闭走 windowManager.close → onWindowClose → 隐藏驻留托盘；
    // 无窗口时只静默失败，不能把页面从树上拆掉。
    await tester.tap(find.byKey(shellCloseKey));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byKey(shellTitleBarKey), findsOneWidget);
  });

  group('手机端底部导航', () {
    // 竖屏手机视口（1080x2340 @440dpi ≈ 393x851 dp）。
    const phone = Size(393, 851);

    testWidgets('手机形态：底部导航替代侧栏，三项文字齐全且无窗口按钮', (tester) async {
      await pumpShell(tester, surface: phone, layout: ShellLayout.bottomNav);
      expect(tester.takeException(), isNull);

      expect(find.byKey(shellBottomNavKey), findsOneWidget);
      // 侧栏不再存在：手机宽度放不下侧栏 + 混音台。
      expect(find.byKey(shellSidebarKey), findsNothing);
      // 手机上不画窗口按钮（没有可最小化的窗口）。
      expect(find.byKey(shellMinimizeKey), findsNothing);
      expect(find.byKey(shellCloseKey), findsNothing);

      // 三项都在底部导航里（文字始终可见，不是折叠成图标）。
      final nav = find.byKey(shellBottomNavKey);
      for (final label in ['采集端', '接收端', '设置']) {
        expect(
          find.descendant(of: nav, matching: find.text(label)),
          findsOneWidget,
        );
      }
      // 容器含 1px 顶部分隔线。
      expect(
        tester.getSize(find.byKey(shellBottomNavKey)).height,
        ShellPage.bottomNavHeight + 1,
      );
    });

    testWidgets('手机形态：点底部三项可切页且不溢出', (tester) async {
      await pumpShell(tester, surface: phone, layout: ShellLayout.bottomNav);
      expect(contentTitle(tester), '接收端 · 混音台');

      await tester.tap(find.byKey(navCaptureKey));
      await tester.pumpAndSettle();
      expect(contentTitle(tester), '采集端 · 发送');
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(navSettingsKey));
      await tester.pumpAndSettle();
      expect(contentTitle(tester), '设置');
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(navReceiveKey));
      await tester.pumpAndSettle();
      expect(contentTitle(tester), '接收端 · 混音台');
      expect(tester.takeException(), isNull);
    });

    testWidgets('手机形态：切页保活与角色记忆仍生效', (tester) async {
      final (_, settings) = await pumpShell(
        tester,
        surface: phone,
        layout: ShellLayout.bottomNav,
      );
      await tester.tap(find.byKey(navCaptureKey));
      await tester.pumpAndSettle();
      expect(settings.lastRole, AppRole.capture);

      // 设置页不是角色，不写 lastRole。
      await tester.tap(find.byKey(navSettingsKey));
      await tester.pumpAndSettle();
      expect(settings.lastRole, AppRole.capture);
    });
  });
}
