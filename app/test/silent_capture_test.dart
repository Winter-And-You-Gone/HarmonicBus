import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/sender_page.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

/// 「采集到静音」提示：选错采集设备（虚拟声卡里没有声音）时，链路一切
/// 正常、电平恒为 -120 dBFS，用户只会看到"连上了但没声音"。这条提示是唯一
/// 的可见线索，必须只在**连续**静音达到阈值时才出现。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<(_SilentBridge, SettingsController)> pumpSender(
    WidgetTester tester,
  ) async {
    useDesktopSurface(tester);
    final bridge = _SilentBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    return (bridge, settings);
  }

  /// 一次发送快照 = 1 Hz 的一帧。
  SenderSnapshot runningFrame(double levelDbfs) => SenderSnapshot(
    running: true,
    link: SenderLinkState.connected,
    host: '192.168.1.9',
    streamId: 7,
    rttMs: 5,
    sentPackets: 400,
    levelDbfs: levelDbfs,
  );

  testWidgets('连续 5 秒数字静音才提示，声音恢复后提示消失', (tester) async {
    final (bridge, _) = await pumpSender(tester);

    // 静音帧不足阈值：不提示（用户只是暂停播放不该被警告）。
    Future<void> frame(double dbfs) async {
      bridge.emit(runningFrame(dbfs));
      // 两次 pump：StreamBuilder 在事件与帧之间可能合帧，真实环境是 1 Hz。
      await tester.pump();
      await tester.pump();
    }

    for (var i = 0; i < 4; i++) {
      await frame(-120);
      expect(find.byKey(silentCaptureHintKey), findsNothing);
    }

    // 第 5 帧达到阈值：提示出现。
    await frame(-120);
    expect(find.byKey(silentCaptureHintKey), findsOneWidget);

    // 有声音的一帧立刻撤掉提示。
    await frame(-18);
    expect(find.byKey(silentCaptureHintKey), findsNothing);
  });

  testWidgets('非数字静音的低电平不触发提示（-70 dBFS 仍算有声音）', (tester) async {
    final (bridge, _) = await pumpSender(tester);
    for (var i = 0; i < 8; i++) {
      bridge.emit(runningFrame(-70));
      await tester.pump();
      await tester.pump();
    }
    expect(find.byKey(silentCaptureHintKey), findsNothing);
  });

  testWidgets('停止后不提示（未运行没有采集可谈）', (tester) async {
    final (bridge, _) = await pumpSender(tester);
    for (var i = 0; i < 6; i++) {
      bridge.emit(runningFrame(-120));
      await tester.pump();
      await tester.pump();
    }
    expect(find.byKey(silentCaptureHintKey), findsOneWidget);

    bridge.emit(SenderSnapshot.idle);
    await tester.pump();
    await tester.pump();
    expect(find.byKey(silentCaptureHintKey), findsNothing);
  });
}

/// 可注入发送快照的假桥（只覆盖发送流，其余沿用 MockBridge）。
class _SilentBridge extends MockBridge {
  final _sender = StreamController<SenderSnapshot>.broadcast();

  @override
  Stream<SenderSnapshot> get senderSnapshotStream => _sender.stream;

  void emit(SenderSnapshot snapshot) => _sender.add(snapshot);

  @override
  void dispose() {
    unawaited(_sender.close());
    super.dispose();
  }
}
