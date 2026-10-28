import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/sender_page.dart';
import 'package:harmonic_bus/src/widgets/diagnostics_log_card.dart';
import 'package:harmonic_bus/src/widgets/level_bar.dart';
import 'package:harmonic_bus/src/widgets/metrics_chart.dart';
import 'package:harmonic_bus/src/widgets/mute_button.dart';
import 'package:harmonic_bus/src/widgets/status_badge.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 页面级走查：首页 → 接收端/采集端/设置，均由 MockBridge 驱动。
/// 时间推进全部走 tester.pump 的虚拟时钟（MockBridge 1Hz 定时器）。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<(HarmonicBusApp, MockBridge)> pumpApp(
    WidgetTester tester, {
    MockBridge? bridge,
  }) async {
    final b = bridge ?? MockBridge();
    addTearDown(b.dispose);
    final app = HarmonicBusApp(bridge: b);
    await tester.pumpWidget(app);
    return (app, b);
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
    expect(find.byType(MetricsChart), findsNWidgets(2));

    // 测试体结束前停机：flutter_test 会检查 pending timer。
    await tester.tap(find.text('停止接收'));
    await tester.pump();
  });

  testWidgets('采集端：自动发现 → 选中 → 开始发送 → 已连接与统计', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.text('采集端'));
    await tester.pump(); // 导航开始
    await tester.pump(const Duration(milliseconds: 500)); // 转场结束（<1s）
    await tester.pump(); // 移除离场路由
    expect(find.text('采集端 · 发送'), findsOneWidget);
    expect(find.text('未连接'), findsOneWidget);
    expect(find.text('自动发现'), findsOneWidget);
    // MockBridge 先推空列表：搜索中。
    expect(find.text('正在搜索接收端…'), findsOneWidget);

    await tester.pump(const Duration(seconds: 1)); // 发现 Timer 到期
    expect(find.text('客厅接收端'), findsOneWidget);
    expect(find.text('书房接收端'), findsOneWidget);
    expect(find.text('192.168.1.20:46000'), findsOneWidget);

    // 首次发现自动选中第一项：开始按钮已可用。
    final autoButton = tester.widget<FilledButton>(
      find.ancestor(of: find.text('开始发送'), matching: find.byType(FilledButton)),
    );
    expect(autoButton.onPressed, isNotNull);

    await tester.tap(find.text('客厅接收端'));
    await tester.pump();
    expect(find.byKey(manualHostFieldKey), findsNothing); // 手动输入框不显示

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

  testWidgets('采集端：手动输入 IP 仍可用并开始发送', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.text('采集端'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1)); // 发现列表就绪
    expect(find.text('客厅接收端'), findsOneWidget);

    // 手动输入永远保留在发现列表之后。
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    expect(find.byKey(manualHostFieldKey), findsOneWidget);
    await tester.enterText(find.byKey(manualHostFieldKey), '192.168.1.20');
    await tester.pump();
    await tester.tap(find.text('开始发送'));
    await tester.pump(); // connecting
    expect(find.text('连接中'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.text('已连接'), findsOneWidget);

    await tester.tap(find.text('停止发送'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text('未连接'), findsOneWidget);
  });

  testWidgets('采集端：手动 IP 为空时开始按钮禁用（且不被自动选中覆盖）', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.text('采集端'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1)); // 自动选中第一项
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    final button = tester.widget<FilledButton>(
      find.ancestor(of: find.text('开始发送'), matching: find.byType(FilledButton)),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('采集端：底部显示内存诊断日志卡片', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.text('采集端'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.scrollUntilVisible(
      find.byType(DiagnosticsLogCard),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.byType(DiagnosticsLogCard), findsOneWidget);
    expect(find.text('诊断日志（仅内存）'), findsOneWidget);
  });

  testWidgets('采集端：自动发现不可用时提示，手动输入仍可开始', (tester) async {
    final bridge = MockBridge(
      discoveryStartError: Exception('mdns daemon unavailable'),
    );
    await pumpApp(tester, bridge: bridge);
    await tester.tap(find.text('采集端'));
    await tester.pumpAndSettle();
    expect(find.text('自动发现不可用，请手动输入接收端 IP'), findsOneWidget);
    expect(find.text('重新搜索'), findsOneWidget);
    expect(find.text('正在搜索接收端…'), findsNothing);

    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(find.byKey(manualHostFieldKey), '192.168.1.20');
    await tester.pump();
    await tester.tap(find.text('开始发送'));
    await tester.pump();
    expect(find.text('连接中'), findsOneWidget);

    await tester.tap(find.text('停止发送'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text('未连接'), findsOneWidget);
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

  testWidgets('设置页：诊断信息可滚动查看并可复制', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('诊断信息'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.byType(SelectableText), findsOneWidget);
    expect(find.text('复制'), findsOneWidget);
  });
}
