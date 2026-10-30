import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/receiver_page.dart';
import 'package:harmonic_bus/src/pages/sender_page.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

/// 群组功能（docs/protocol.md §1「群组」）：设置持久化、运行页（采集端/
/// 接收端）编辑、采集页群组展示与口令输入框随设置同步。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('群组名与口令跨控制器恢复', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final first = SettingsController(bridge: bridge);
    addTearDown(first.dispose);
    await first.load();
    expect(first.groupName, '');
    expect(first.effectiveGroupName, '');
    expect(first.groupPassword, '');

    first.groupName = '客厅';
    first.groupPassword = 'hunter2';
    await first.flush();

    final second = SettingsController(bridge: bridge);
    addTearDown(second.dispose);
    await second.load();
    expect(second.groupName, '客厅');
    expect(second.effectiveGroupName, '客厅');
    expect(second.groupPassword, 'hunter2');
  });

  testWidgets('群组名首尾空白被裁掉后交给桥', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final controller = SettingsController(bridge: bridge);
    addTearDown(controller.dispose);
    await controller.load();
    controller.groupName = '  书房  ';
    expect(controller.effectiveGroupName, '书房');
    // 空群组名 = 默认群组。
    controller.groupName = '   ';
    expect(controller.effectiveGroupName, '');
  });

  testWidgets('采集页：编辑群组名与口令并落盘', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(groupNameFieldKey), '客厅');
    await tester.enterText(find.byKey(groupPasswordFieldKey), 'hunter2');
    await tester.pump();
    await settings.flush();

    expect(settings.groupName, '客厅');
    expect(settings.groupPassword, 'hunter2');

    final restored = SettingsController(bridge: bridge);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.groupName, '客厅');
    expect(restored.groupPassword, 'hunter2');
  });

  testWidgets('接收页：编辑群组名与口令并落盘，群组徽章同步', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();
    expect(find.text('群组: 默认群组'), findsOneWidget);

    await tester.enterText(find.byKey(receiverGroupNameFieldKey), '卧室');
    await tester.enterText(find.byKey(receiverGroupPasswordFieldKey), 'pw');
    await tester.pump();
    expect(settings.groupName, '卧室');
    expect(settings.groupPassword, 'pw');
    // 只读徽章与服务群组一致，且带口令锁标记（只显示一次，不重复）。
    expect(find.text('群组: 卧室 · 🔒'), findsOneWidget);
    expect(find.textContaining('群组: 卧室'), findsOneWidget);

    await settings.flush();
    final restored = SettingsController(bridge: bridge);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.groupName, '卧室');
    expect(restored.groupPassword, 'pw');
  });

  testWidgets('采集页群组名输入框：hint 为「留空 = 默认群组」，外部改动同步', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    settings.groupName = '客厅';
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();

    // hint 只在空值时可读（InputDecorator 始终保留 hint 组件，故查 decoration）。
    final field = tester.widget<TextField>(find.byKey(groupNameFieldKey));
    // 标签是框外独立一行（ZCode 风格），不再是 InputDecoration.labelText。
    expect(field.decoration?.labelText, isNull);
    expect(find.text('群组名称'), findsOneWidget);
    expect(field.decoration?.hintText, '留空 = 默认群组');
    // 已有群组值时输入框回填。
    expect(field.controller?.text, '客厅');

    settings.groupName = '';
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(groupNameFieldKey)).controller?.text,
      '',
    );
  });

  testWidgets('采集页口令框与设置同步', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(groupPasswordFieldKey), 's3cret');
    await tester.pump();
    expect(settings.groupPassword, 's3cret');

    // 接收端页改写后（同一持久化值），采集页的口令框跟随。
    settings.groupPassword = 'other';
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byKey(groupPasswordFieldKey));
    expect(field.controller?.text, 'other');
  });

  /// 群组切换必须重新浏览：不同群组的接收端列表完全不同，沿用旧列表会让
  /// 用户把声音发到“看不见的”群组接收端。
  testWidgets('切换群组触发重新浏览', (tester) async {
    final bridge = _RecordingBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    expect(bridge.discoveryGroups, ['']);

    settings.groupName = '客厅';
    await tester.pumpAndSettle();
    expect(bridge.discoveryGroups, ['', '客厅']);

    // 同名再次通知不重复浏览。
    settings.jitterTier = JitterTier.wired;
    await tester.pumpAndSettle();
    expect(bridge.discoveryGroups, ['', '客厅']);
  });
}

/// 记录 `startDiscovery` 的群组参数；其余行为沿用 MockBridge。
class _RecordingBridge extends MockBridge {
  final discoveryGroups = <String>[];

  @override
  Future<void> startDiscovery({required String group}) {
    discoveryGroups.add(group);
    return super.startDiscovery(group: group);
  }
}
