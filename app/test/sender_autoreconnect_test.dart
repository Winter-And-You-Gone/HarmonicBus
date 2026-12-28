import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/sender_page.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('发现列表为空且未点选手动输入时，不高亮手动单选框且不显示空输入框', (tester) async {
    useDesktopSurface(tester);
    final bridge = _ReconnectBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    bridge.emitHosts(const []);
    await tester.pump();
    await tester.pump();

    expect(find.byKey(manualHostFieldKey), findsNothing);
    final manualRow = find.ancestor(
      of: find.text('手动输入'),
      matching: find.byType(Row),
    );
    expect(
      find.descendant(
        of: manualRow.first,
        matching: find.byIcon(Icons.radio_button_checked),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: manualRow.first,
        matching: find.byIcon(Icons.radio_button_unchecked),
      ),
      findsOneWidget,
    );

    // 用户显式点选「手动输入」后才显示选中态与输入框。
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(manualHostFieldKey), findsOneWidget);
    expect(
      find.descendant(
        of: manualRow.first,
        matching: find.byIcon(Icons.radio_button_checked),
      ),
      findsOneWidget,
    );
  });

  testWidgets('断线重连中发现同名接收端换了 IP，自动切换并重连', (tester) async {
    useDesktopSurface(tester);
    final bridge = _ReconnectBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    const oldHost = DiscoveredHost(
      name: 'Living Room',
      host: '192.168.1.10',
      address: '192.168.1.10:46000',
      instance: 'living-1',
    );
    bridge.emitHosts([oldHost]);
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('开始发送'));
    await tester.pump();
    expect(bridge.startedHosts, ['192.168.1.10:46000']);

    bridge.emitSender(
      const SenderSnapshot(
        running: true,
        link: SenderLinkState.reconnecting,
        host: '192.168.1.10:46000',
        streamId: 1,
        rttMs: 0,
        sentPackets: 42,
        levelDbfs: -120,
      ),
    );
    await tester.pump();
    await tester.pump();

    const newHost = DiscoveredHost(
      name: 'Living Room',
      host: '192.168.1.20',
      address: '192.168.1.20:46000',
      instance: 'living-2',
    );
    bridge.emitHosts([newHost]);
    await tester.pump();
    await tester.pump();

    expect(bridge.stopCount, 1);
    expect(bridge.startedHosts, ['192.168.1.10:46000', '192.168.1.20:46000']);
  });

  testWidgets('用户主动停止发送后，发现新接收端不会误抢连', (tester) async {
    useDesktopSurface(tester);
    final bridge = _ReconnectBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    bridge.emitHosts(const [
      DiscoveredHost(
        name: 'Living Room',
        host: '192.168.1.10',
        address: '192.168.1.10:46000',
        instance: 'living-1',
      ),
    ]);
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('开始发送'));
    await tester.pump();
    bridge.emitSender(
      const SenderSnapshot(
        running: true,
        link: SenderLinkState.reconnecting,
        host: '192.168.1.10:46000',
        streamId: 1,
        rttMs: 0,
        sentPackets: 10,
        levelDbfs: -120,
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('停止发送'));
    await tester.pump();
    bridge.emitSender(SenderSnapshot.idle);
    await tester.pump();

    bridge.emitHosts(const [
      DiscoveredHost(
        name: 'Living Room',
        host: '192.168.1.30',
        address: '192.168.1.30:46000',
        instance: 'living-3',
      ),
    ]);
    await tester.pump();
    await tester.pump();

    expect(bridge.startedHosts, ['192.168.1.10:46000']);
  });

  testWidgets('用户显式手动输入 IP 发送后，重连中发现其他设备不抢连', (tester) async {
    useDesktopSurface(tester);
    final bridge = _ReconnectBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(find.byKey(manualHostFieldKey), '192.168.1.50');
    await tester.pump();
    await tester.tap(find.text('开始发送'));
    await tester.pump();
    expect(bridge.startedHosts, ['192.168.1.50']);

    bridge.emitSender(
      const SenderSnapshot(
        running: true,
        link: SenderLinkState.reconnecting,
        host: '192.168.1.50:46000',
        streamId: 1,
        rttMs: 0,
        sentPackets: 5,
        levelDbfs: -120,
      ),
    );
    await tester.pump();
    await tester.pump();

    bridge.emitHosts(const [
      DiscoveredHost(
        name: 'Living Room',
        host: '192.168.1.20',
        address: '192.168.1.20:46000',
        instance: 'living-2',
      ),
    ]);
    await tester.pump();
    await tester.pump();

    expect(bridge.startedHosts, ['192.168.1.50']);
    expect(bridge.stopCount, 0);
  });
}

class _ReconnectBridge extends MockBridge {
  final _hosts = StreamController<List<DiscoveredHost>>.broadcast();
  final _tx = StreamController<SenderSnapshot>.broadcast();
  final List<String> startedHosts = [];
  int stopCount = 0;

  @override
  Stream<List<DiscoveredHost>> get discoveredHostsStream => _hosts.stream;

  @override
  Stream<SenderSnapshot> get senderSnapshotStream => _tx.stream;

  @override
  void emitHosts(List<DiscoveredHost> hosts) => _hosts.add(hosts);

  void emitSender(SenderSnapshot snapshot) => _tx.add(snapshot);

  @override
  Future<void> startSender({
    required String host,
    required String deviceName,
    String group = '',
    String password = '',
    String? captureDevice,
  }) async {
    startedHosts.add(host);
    _tx.add(
      SenderSnapshot(
        running: true,
        link: SenderLinkState.connecting,
        host: host,
        streamId: 0,
        rttMs: 0,
        sentPackets: 0,
        levelDbfs: -120,
      ),
    );
  }

  @override
  Future<void> stopSender() async {
    stopCount++;
    _tx.add(SenderSnapshot.idle);
  }

  @override
  void dispose() {
    unawaited(_hosts.close());
    unawaited(_tx.close());
    super.dispose();
  }
}
