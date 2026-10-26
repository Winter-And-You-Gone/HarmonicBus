import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/widgets/level_bar.dart';
import 'package:harmonic_bus/src/widgets/mute_button.dart';
import 'package:harmonic_bus/src/widgets/status_badge.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 页面级走查：首页 → 接收端/采集端/设置，均由 MockBridge 驱动。
/// 时间推进全部走 tester.pump 的虚拟时钟（MockBridge 1Hz 定时器）。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<(HarmonicBusApp, MockBridge)> pumpApp(WidgetTester tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final app = HarmonicBusApp(bridge: bridge);
    await tester.pumpWidget(app);
    return (app, bridge);
  }

  testWidgets('首页：两张角色卡 + 状态行，可进入接收端', (tester) async {
    await pumpApp(tester);
    expect(find.text('采集端'), findsOneWidget);
    expect(find.text('接收端'), findsOneWidget);
    expect(find.text('未运行'), findsOneWidget);
    expect(find.text('未连接'), findsOneWidget);

    await tester.tap(find.text('接收端'));
    await tester.pumpAndSettle();
    expect(find.text('接收端 · 混音台'), findsOneWidget);
    expect(find.text('启动接收'), findsOneWidget);
  });

  testWidgets('接收端：启动 → 单源 → 双源；徽章/滑条/电平条齐备', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.text('接收端'));
    await tester.pumpAndSettle();

    // 未运行空态
    expect(find.text('接收端未运行'), findsOneWidget);

    await tester.tap(find.text('启动接收'));
    await tester.pump(); // 立即快照：1 个源
    expect(find.text('已停止'), findsNothing);
    expect(find.text('客厅 PC'), findsOneWidget);
    expect(find.text('安卓平板'), findsNothing); // 第二源 3s 后接入
    expect(find.text('等待采集端接入…'), findsNothing);
    expect(find.byType(LevelBar), findsOneWidget);
    expect(find.byType(StatusBadge), findsWidgets);
    expect(find.text('停止接收'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.text('安卓平板'), findsOneWidget);
    expect(find.byType(LevelBar), findsNWidgets(2));
    expect(find.byType(MuteButton), findsNWidgets(2));

    // 测试体结束前停机：flutter_test 会检查 pending timer。
    await tester.tap(find.text('停止接收'));
    await tester.pump();
  });

  testWidgets('采集端：手动输入 IP → 开始发送 → 已连接与统计', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.text('采集端'));
    await tester.pumpAndSettle();
    expect(find.text('采集端 · 发送'), findsOneWidget);
    expect(find.text('未连接'), findsOneWidget);
    // 空态引导文案可见（mDNS 未接线，第 6 期排期）。
    expect(find.text('自动发现接收端将在后续版本提供，请先手动输入接收端 IP'), findsOneWidget);

    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(
      find.byType(TextField),
      '192.168.1.20',
    );
    await tester.pump();
    await tester.tap(find.text('开始发送'));
    await tester.pump(); // connecting
    expect(find.text('连接中'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.text('已连接'), findsOneWidget);
    expect(find.text('RTT'), findsOneWidget);
    expect(find.text('已发包'), findsOneWidget);
    expect(find.textContaining(RegExp(r'^\d+$')), findsWidgets); // 已发包数值

    // 测试体结束前停机，并让电平条收敛停表。
    await tester.tap(find.text('停止发送'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text('未连接'), findsOneWidget);
  });

  testWidgets('采集端：手动 IP 为空时开始按钮禁用', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.text('采集端'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    final button = tester.widget<FilledButton>(
      find.ancestor(of: find.text('开始发送'), matching: find.byType(FilledButton)),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('设置页：开机自启禁用占位；语言切换即时生效', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();

    expect(find.text('设备名'), findsOneWidget);
    expect(find.text('有线 · 15 ms'), findsOneWidget);
    final sw = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
    expect(sw.onChanged, isNull); // 占位：disabled
    expect(sw.value, isFalse);

    await tester.tap(find.text('English'));
    await tester.pump();
    expect(find.text('Launch at startup'), findsOneWidget);
    expect(find.text('Wired · 15 ms'), findsOneWidget);
    expect(find.text('设置'), findsNothing);
  });
}
