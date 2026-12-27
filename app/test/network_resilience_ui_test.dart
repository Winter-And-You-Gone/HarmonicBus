import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:harmonic_bus/src/widgets/level_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

/// 回归（2026-12-27 现场）：
/// 1. 接收端 TCP 监听失效/重建中时，不得继续显示绿色「运行中」，必须展示降级状态与原因；
/// 2. 发送端刚点开始连接、sent=0 且 levelDbfs=0.0 时，不得把电平条画成满格 0 dBFS；
/// 3. 发送端 ConnectionRefused 文案如实展示在错误提示条中。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('接收端监听异常时不显示绿色运行中，改为异常徽章并展示错误原因', (tester) async {
    useDesktopSurface(tester);
    final bridge = _ControllableBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.pumpAndSettle();

    // 正常监听就绪 → 显示「运行中」，无监听异常提示。
    bridge.emitReceiver(
      const ReceiverSnapshot(
        running: true,
        listenerReady: true,
        jitterTargetMs: 40,
        sources: [],
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text('监听异常'), findsNothing);
    expect(find.byKey(const Key('receiver.listenerNotice')), findsNothing);

    // 监听失效/重建中 → 不再显示「运行中」，改显示「监听异常」和具体原因。
    bridge.emitReceiver(
      const ReceiverSnapshot(
        running: true,
        listenerReady: false,
        listenerError: '控制端口监听异常（EINVAL），正在自动恢复',
        jitterTargetMs: 40,
        sources: [],
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('运行中'), findsNothing);
    expect(find.text('监听异常'), findsOneWidget);
    expect(find.byKey(const Key('receiver.listenerNotice')), findsOneWidget);
    expect(find.text('控制端口监听异常（EINVAL），正在自动恢复'), findsOneWidget);
  });

  testWidgets('发送端连接中/未发包时即使 levelDbfs=0.0 也不画满格，且如实显示连接被拒绝', (tester) async {
    useDesktopSurface(tester);
    final bridge = _ControllableBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();

    // 模拟未连接且 sentPackets=0，哪怕快照带了异常的 0.0 dBFS，UI 也必须兜底静音。
    bridge.emitSender(
      const SenderSnapshot(
        running: true,
        link: SenderLinkState.connecting,
        host: '192.168.5.17:46000',
        streamId: 0,
        rttMs: 0,
        sentPackets: 0,
        levelDbfs: 0.0,
        lastError: '连接被拒绝：目标设备在线，但接收端未启动或端口未监听',
      ),
    );
    await tester.pump();
    await tester.pump();

    final barState = tester.state<LevelBarState>(find.byType(LevelBar));
    expect(barState.fraction, 0.0);
    expect(find.text('0 dBFS'), findsNothing);
    expect(find.textContaining('连接被拒绝：目标设备在线，但接收端未启动或端口未监听'), findsOneWidget);

    // 已连接且发包后，正常渲染真实电平。
    bridge.emitSender(
      const SenderSnapshot(
        running: true,
        link: SenderLinkState.connected,
        host: '192.168.5.17:46000',
        streamId: 1,
        rttMs: 4.2,
        sentPackets: 200,
        levelDbfs: -24.0,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('-24 dBFS'), findsOneWidget);
    expect(barState.fraction, greaterThan(0.5));
  });
}

class _ControllableBridge extends MockBridge {
  final _rx = StreamController<ReceiverSnapshot>.broadcast();
  final _tx = StreamController<SenderSnapshot>.broadcast();

  @override
  Stream<ReceiverSnapshot> get receiverSnapshotStream => _rx.stream;

  @override
  Stream<SenderSnapshot> get senderSnapshotStream => _tx.stream;

  void emitReceiver(ReceiverSnapshot snapshot) => _rx.add(snapshot);

  void emitSender(SenderSnapshot snapshot) => _tx.add(snapshot);

  @override
  void dispose() {
    unawaited(_rx.close());
    unawaited(_tx.close());
    super.dispose();
  }
}
