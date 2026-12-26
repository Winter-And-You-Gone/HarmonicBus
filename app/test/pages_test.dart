import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/receiver_page.dart';
import 'package:harmonic_bus/src/pages/sender_page.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/l10n/strings.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:harmonic_bus/src/widgets/hb_switch.dart';
import 'package:harmonic_bus/src/widgets/level_bar.dart';
import 'package:harmonic_bus/src/widgets/metrics_chart.dart';
import 'package:harmonic_bus/src/widgets/mute_button.dart';
import 'package:harmonic_bus/src/widgets/status_badge.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

/// 页面级走查：左侧栏切换 接收端/采集端/设置，均由 MockBridge 驱动。
/// 时间推进全部走 tester.pump 的虚拟时钟（MockBridge 1Hz 定时器）。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<(HarmonicBusApp, MockBridge)> pumpApp(
    WidgetTester tester, {
    MockBridge? bridge,
    double height = 780,
  }) async {
    // 真实桌面窗口 1120x780；默认 800x600 会让采集端页下半部分落在视口外
    // （列表本就可滚动，测试 tap 不会自动滚）。
    useDesktopSurface(tester, height: height);
    final b = bridge ?? MockBridge();
    addTearDown(b.dispose);
    final app = HarmonicBusApp(bridge: b);
    await tester.pumpWidget(app);
    return (app, b);
  }

  testWidgets('外壳：三项侧栏导航 + 默认选中接收端，可切到采集端', (tester) async {
    await pumpApp(tester);
    expect(find.byKey(navCaptureKey), findsOneWidget);
    expect(find.byKey(navReceiveKey), findsOneWidget);
    expect(find.byKey(navSettingsKey), findsOneWidget);
    expect(find.text('HarmonicBus'), findsOneWidget);
    // lastRole 为 null：默认落在接收端。
    expect(
      tester.widget<Text>(find.byKey(shellContentTitleKey)).data,
      '接收端 · 混音台',
    );
    expect(find.text('启动接收'), findsOneWidget);

    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(shellContentTitleKey)).data,
      '采集端 · 发送',
    );
    // 「自动发现」小标题已移除（2026-11-07 用户要求）。
    expect(find.text('自动发现'), findsNothing);
    // 导航靠侧栏，不再有 AppBar 返回箭头。
    expect(find.byType(BackButton), findsNothing);
  });

  testWidgets('接收端：启动 → 单源 → 双源；徽章/滑条/电平条齐备', (tester) async {
    // 状态卡 + 运行设置卡 + 两路源都在场，780 高会把第二路源推出懒构建视口。
    await pumpApp(tester, height: 1200);
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();

    // 未运行时不再显示空态卡片（2026-11-08 用户要求）。
    expect(find.text('接收端未运行'), findsNothing);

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
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pump(); // 侧栏切换是同步 setState，无路由转场
    expect(find.text('采集端 · 发送'), findsOneWidget);
    expect(find.text('未连接'), findsOneWidget);
    // 「自动发现」小标题已移除（2026-11-07 用户要求）。
    expect(find.text('自动发现'), findsNothing);
    // 群组说明「只有同群组的设备…」也已移除。
    expect(find.textContaining('只有同群组'), findsNothing);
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

    await tester.ensureVisible(find.text('开始发送'));
    await tester.pumpAndSettle();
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
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1)); // 发现列表就绪
    expect(find.text('客厅接收端'), findsOneWidget);

    // 手动输入永远保留在发现列表之后。
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    expect(find.byKey(manualHostFieldKey), findsOneWidget);

    // 用户要求：IP 输入框要和「手动输入」**同一行**，
    // 不能另起一行。用两者的竖直中心判断——分行时会差出
    // 一个输入框的高度（至少 32px）。
    final labelCenter = tester.getCenter(find.text('手动输入'));
    final fieldCenter = tester.getCenter(find.byKey(manualHostFieldKey));
    expect(
      (labelCenter.dy - fieldCenter.dy).abs(),
      lessThan(6),
      reason: '「手动输入」和 IP 输入框应在同一行',
    );
    // 且输入框在文字右侧（不是在下方）。
    expect(fieldCenter.dx, greaterThan(labelCenter.dx));

    await tester.enterText(find.byKey(manualHostFieldKey), '192.168.1.20');
    await tester.pump();
    await tester.ensureVisible(find.text('开始发送'));
    await tester.pumpAndSettle();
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
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1)); // 自动选中第一项
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    final button = tester.widget<FilledButton>(
      find.ancestor(of: find.text('开始发送'), matching: find.byType(FilledButton)),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('采集端：桌面端不再显示内存诊断日志卡片（改为落盘）', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    // 诊断日志卡片已移除（2026-11-07）：日志改为写文件
    // （AppLogs，各平台自己的目录，只保留最近 24 小时），界面不再展示。
    expect(find.text('诊断日志（仅内存）'), findsNothing);
    expect(find.text('Diagnostics log (memory only)'), findsNothing);
  });

  testWidgets('采集端：自动发现不可用时提示，手动输入仍可开始', (tester) async {
    final bridge = MockBridge(
      discoveryStartError: Exception('mdns daemon unavailable'),
    );
    await pumpApp(tester, bridge: bridge);
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    expect(find.text('自动发现不可用，请手动输入接收端 IP'), findsOneWidget);
    expect(find.text('重新搜索'), findsOneWidget);
    expect(find.text('正在搜索接收端…'), findsNothing);

    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(find.byKey(manualHostFieldKey), '192.168.1.20');
    await tester.pump();
    await tester.ensureVisible(find.text('开始发送'));
    await tester.pumpAndSettle();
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
    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();

    expect(find.text('设备名'), findsOneWidget);
    // 设置页只保留软件本身设置：群组/缓冲档位在运行页，且不再有「已移到…」
    // 之类的解释性提示（用户反馈这类文案只会增加噪音）。
    expect(find.text('群组'), findsNothing);
    expect(find.text('Group'), findsNothing);
    expect(find.text('有线 · 15 ms'), findsNothing);
    expect(find.textContaining('已移到'), findsNothing);
    // 行式布局里开机自启使用紧凑 HbSwitch（禁用占位）。
    final sw = tester.widget<HbSwitch>(
      find.byKey(const Key('settings.autoStart')),
    );
    expect(sw.onChanged, isNull); // 占位：disabled
    expect(sw.value, isFalse);

    // 语言改成 ZCode 行式布局里的下拉框：先展开再点选项。
    await tester.tap(find.byKey(const Key('settings.language')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('English').last);
    await tester.pumpAndSettle();
    expect(find.text('Launch at startup'), findsOneWidget);
    expect(find.textContaining('moved to'), findsNothing);
    expect(find.text('设置'), findsNothing);
  });

  testWidgets('运行页：接收端顶部显示三档抖动与群组输入框', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();

    expect(find.byKey(receiverJitterSelectorKey), findsOneWidget);
    expect(find.byKey(receiverGroupNameFieldKey), findsOneWidget);
    expect(find.byKey(receiverGroupPasswordFieldKey), findsOneWidget);
    // 默认自适应档：起点目标 20ms（与 Rust AUTO_START_MS 一致）。
    expect(find.text('缓冲延迟 20 ms'), findsOneWidget);
    expect(find.text('群组: 默认群组'), findsOneWidget);
  });

  testWidgets('运行页：接收端可切抖动档位并持久化', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();
    expect(settings.jitterTier, JitterTier.auto);

    // 两行布局：上行档位名、下行延迟值（四档并排时单行串放不下，会被截断）。
    expect(find.text('有线'), findsOneWidget);
    expect(find.text('15 ms'), findsOneWidget);
    expect(find.text('40 ms'), findsOneWidget);
    expect(find.text('85 ms'), findsOneWidget);
    // 旧单行串不应再出现。
    expect(find.text('有线 · 15'), findsNothing);

    await tester.tap(find.text('有线'));
    await tester.pump();
    expect(settings.jitterTier, JitterTier.wired);
    // 未启动：缓冲延迟跟随档位。
    expect(find.text('缓冲延迟 15 ms'), findsOneWidget);

    await tester.tap(find.text('稳定'));
    await tester.pump();
    expect(settings.jitterTier, JitterTier.stable);
    expect(find.text('缓冲延迟 85 ms'), findsOneWidget);

    await tester.tap(find.text('Wi-Fi'));
    await tester.pump();
    expect(settings.jitterTier, JitterTier.wifi);
    expect(find.text('缓冲延迟 40 ms'), findsOneWidget);

    await settings.flush();
    final restored = SettingsController(bridge: bridge);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.jitterTier, JitterTier.wifi);
  });

  testWidgets('运行页：运行中禁用抖动档与群组输入，停止后恢复', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();

    await tester.tap(find.text('启动接收'));
    await tester.pump();

    // 运行态默认折叠运行设置；展开后检查控件禁用与一键重连入口。
    expect(find.byKey(receiverJitterSelectorKey), findsNothing);
    expect(find.byKey(receiverApplyReconnectKey), findsOneWidget);
    await tester.ensureVisible(find.byKey(receiverRuntimeFoldKey));
    await tester.tap(find.byKey(receiverRuntimeFoldKey));
    await tester.pumpAndSettle();

    final selector = tester.widget<SegmentedButton<JitterTier>>(
      find.byKey(receiverJitterSelectorKey),
    );
    expect(selector.onSelectionChanged, isNull);
    final groupField = tester.widget<TextField>(
      find.byKey(receiverGroupNameFieldKey),
    );
    expect(groupField.enabled, isFalse);
    final passwordField = tester.widget<TextField>(
      find.byKey(receiverGroupPasswordFieldKey),
    );
    expect(passwordField.enabled, isFalse);

    await tester.ensureVisible(find.text('停止接收'));
    await tester.tap(find.text('停止接收'));
    await tester.pump();
    final resumed = tester.widget<SegmentedButton<JitterTier>>(
      find.byKey(receiverJitterSelectorKey),
    );
    expect(resumed.onSelectionChanged, isNotNull);
    expect(
      tester.widget<TextField>(find.byKey(receiverGroupNameFieldKey)).enabled,
      isTrue,
    );
  });

  testWidgets('运行页：采集端改群组名即时持久化并触发重新浏览', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final bridge = _DiscoveryRecordingBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    expect(bridge.discoveryGroups, ['']);

    await tester.enterText(find.byKey(groupNameFieldKey), '客厅');
    await tester.pumpAndSettle();
    expect(settings.groupName, '客厅');
    expect(bridge.discoveryGroups, ['', '客厅']);

    // 口令框与群组名框同卡；运行中禁用。
    await tester.enterText(find.byKey(groupPasswordFieldKey), 's3cret');
    await tester.pump();
    expect(settings.groupPassword, 's3cret');

    await settings.flush();
    final restored = SettingsController(bridge: bridge);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.groupName, '客厅');
    expect(restored.groupPassword, 's3cret');
  });

  testWidgets('运行页：采集端运行中禁用群组输入', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(find.byKey(manualHostFieldKey), '192.168.1.20');
    await tester.pump();
    await tester.ensureVisible(find.text('开始发送'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始发送'));
    await tester.pump();

    // 运行态默认收起运行设置；展开后检查群组输入框已禁用。
    expect(find.byKey(groupNameFieldKey), findsNothing);
    await tester.ensureVisible(find.byKey(senderRuntimeFoldKey));
    await tester.tap(find.byKey(senderRuntimeFoldKey));
    await tester.pumpAndSettle();

    expect(
      tester.widget<TextField>(find.byKey(groupNameFieldKey)).enabled,
      isFalse,
    );
    expect(
      tester.widget<TextField>(find.byKey(groupPasswordFieldKey)).enabled,
      isFalse,
    );

    await tester.ensureVisible(find.text('停止发送'));
    await tester.tap(find.text('停止发送'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byKey(groupNameFieldKey)).enabled,
      isTrue,
    );
    expect(
      tester.widget<TextField>(find.byKey(groupPasswordFieldKey)).enabled,
      isTrue,
    );
  });

  testWidgets('设置页：诊断信息卡片已移除', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();

    // 2026-11-08 用户要求去掉设置页的「诊断信息」卡片；日志改为写文件。
    expect(find.text('诊断信息'), findsNothing);
    expect(find.text('刷新'), findsNothing);
  });

  test('运行页新文案 zh/en 齐备且互不相同', () {
    const zh = Strings.zh;
    const en = Strings.en;
    expect(zh.runtimeSettings, '运行设置');
    expect(en.runtimeSettings, 'Runtime settings');
    expect(zh.groupNameLabel, '群组名称');
    expect(en.groupNameLabel, 'Group name');
    expect(zh.groupNameHint, '留空 = 默认群组');
    expect(en.groupNameHint, 'Empty = default group');
    expect(zh.jitterLockedHintFmt, contains('{ms}'));
    expect(en.jitterLockedHintFmt, contains('{ms}'));
    // 设备相关文案（本机卡片 + 采集/播放设备下拉框）。
    expect(zh.deviceSection, '本机');
    expect(en.deviceSection, 'This device');
    expect(zh.defaultDevice, '默认设备');
    expect(en.defaultDevice, 'Default device');
    expect(zh.inputDevice, '采集设备');
    expect(en.inputDevice, 'Capture device');
    expect(zh.outputDevice, '播放设备');
    expect(en.outputDevice, 'Output device');
    // 文案不得提及具体平台：洿蒙端也复用同一条，
    // 写“安卓端”会在洿蒙上显示错误平台名。
    expect(zh.deviceUnsupported, contains('系统屏幕采集'));
    expect(zh.deviceUnsupported, isNot(contains('安卓')));
    expect(en.deviceUnsupported, contains('screen capture'));
    expect(en.deviceUnsupported, isNot(contains('Android')));

    // 成对键不得互相回退（防漏译）。
    expect(zh.runtimeSettings, isNot(en.runtimeSettings));
    expect(zh.groupNameLabel, isNot(en.groupNameLabel));
    expect(zh.groupNameHint, isNot(en.groupNameHint));
    expect(zh.jitterLockedHintFmt, isNot(en.jitterLockedHintFmt));
    expect(zh.deviceSection, isNot(en.deviceSection));
    expect(zh.defaultDevice, isNot(en.defaultDevice));
    expect(zh.inputDevice, isNot(en.inputDevice));
    expect(zh.outputDevice, isNot(en.outputDevice));
    expect(zh.deviceUnsupported, isNot(en.deviceUnsupported));
  });
  testWidgets('发现列表短暂抖动不清空选中（群组模式广播漏应答）', (tester) async {
    final bridge = MockBridge();
    await pumpApp(tester, bridge: bridge);
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1)); // 首次列表就绪
    expect(find.text('客厅接收端'), findsOneWidget);

    // 用户显式选中一台。
    await tester.tap(find.text('客厅接收端'));
    await tester.pump();
    final buttonBefore = tester.widget<FilledButton>(
      find.ancestor(of: find.text('开始发送'), matching: find.byType(FilledButton)),
    );
    expect(buttonBefore.onPressed, isNotNull, reason: '选中后应可发送');

    // 模拟群组模式下的广播抖动：列表短暂为空、再短暂缺项，反复几轮。
    for (var i = 0; i < 3; i++) {
      bridge.emitHosts(const []);
      await tester.pump(const Duration(milliseconds: 500));
      bridge.emitHosts(MockBridge.defaultDiscoveredHosts);
      await tester.pump(const Duration(milliseconds: 500));
    }
    // 选中与可发送状态必须存活（旧实现每秒被清回手动输入）。
    final buttonAfter = tester.widget<FilledButton>(
      find.ancestor(of: find.text('开始发送'), matching: find.byType(FilledButton)),
    );
    expect(buttonAfter.onPressed, isNotNull, reason: '发现列表抖动不应清掉已选目标，否则按钮无法点击');
  });
}

/// 记录 `startDiscovery` 的群组参数；其余行为沿用 MockBridge。
class _DiscoveryRecordingBridge extends MockBridge {
  final discoveryGroups = <String>[];

  @override
  Future<void> startDiscovery({required String group}) {
    discoveryGroups.add(group);
    return super.startDiscovery(group: group);
  }
}
