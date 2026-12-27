import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/l10n/strings.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/pages/sender_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

/// 回环强制拦截（2026-11-01）：本机正在收某设备音频时，不得向它推流。
///
/// 这条约束是安全性的：系统采集采的是扬声器回环、没有回声消除，A↔B 互推会
/// 形成正反馈啸叫。用户裁定「手动打开也不行」，所以这里同时验证手动路径。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  /// 让采集端页处于"已经发现一台接收端、并且它正在向本机推流"的状态。
  Future<MockBridge> pumpWithLoop(
    WidgetTester tester, {
    required String peerHost,
  }) async {
    useDesktopSurface(tester, height: 1600);
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    // 接收端在跑，并且已经在收 peerHost 的音频 —— 这就是回环的一半。
    bridge.mockReceiverSources = [(1, '对端设备', peerHost)];
    await bridge.startReceiver(
      deviceName: 'Phone-A',
      jitterTier: JitterTier.wired,
    );

    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    return bridge;
  }

  /// 进入采集端页并手填目标地址（与实际用户路径一致）。
  Future<void> enterTarget(WidgetTester tester, String address) async {
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(find.byKey(manualHostFieldKey), address);
    await tester.pump();
    await tester.ensureVisible(find.text('开始发送'));
    await tester.pumpAndSettle();
  }

  /// 收尾：停掉会话并卸掉 widget 树。
  /// `startSender` 会开一个周期定时器，不停就会在用例结束时报
  /// "A Timer is still pending"。
  Future<void> teardownSessions(WidgetTester tester, MockBridge bridge) async {
    await bridge.stopSender();
    await bridge.stopReceiver();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  testWidgets('本机正在收某 IP 时，向该 IP 发送被拒绝且不建立连接', (tester) async {
    final bridge = await pumpWithLoop(tester, peerHost: '192.168.1.16');

    // 手填这个 IP 并尝试发送。
    await enterTarget(tester, '192.168.1.16:46000');
    await tester.tap(find.text('开始发送'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 关键断言：startSender 从未被调用（拦截发生在建立连接之前）。
    expect(bridge.lastSenderStart, isNull, reason: '回环必须被拦截，不能建立任何连接');
    // 并且给用户一个可理解的原因，而不是静默失败。
    final s = Strings.of(AppLocale.zh);
    expect(find.text(s.loopbackBlocked), findsOneWidget);

    await teardownSessions(tester, bridge);
  });

  testWidgets('目标 IP 不在本机接收源里时，发送照常放行', (tester) async {
    final bridge = await pumpWithLoop(tester, peerHost: '192.168.1.16');

    // 换一台没在给本机推流的设备：不该被拦。
    await enterTarget(tester, '192.168.1.99:46000');
    await tester.tap(find.text('开始发送'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(bridge.lastSenderStart, isNotNull, reason: '不同设备不受回环限制');
    expect(bridge.lastSenderStart!.host, '192.168.1.99:46000');

    await teardownSessions(tester, bridge);
  });

  testWidgets('源 IP 带端口形式时也能识别回环（防止格式差异漏拦）', (tester) async {
    // 本机接收源的 host 是纯 IP，而目标地址是 IP:port。
    // 守卫必须先剥掉端口再比，否则 "看得到却拦不住"。
    final bridge = await pumpWithLoop(tester, peerHost: '192.168.1.16');

    await enterTarget(tester, '192.168.1.16:46000');
    await tester.tap(find.text('开始发送'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(bridge.lastSenderStart, isNull, reason: '带端口的目标也必须被拦');

    await teardownSessions(tester, bridge);
  });

  testWidgets('接收端没在跑时不做回环拦截（没有源就没有回环）', (tester) async {
    useDesktopSurface(tester, height: 1600);
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    await enterTarget(tester, '192.168.1.16:46000');
    await tester.tap(find.text('开始发送'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(bridge.lastSenderStart, isNotNull);

    await teardownSessions(tester, bridge);
  });
}
