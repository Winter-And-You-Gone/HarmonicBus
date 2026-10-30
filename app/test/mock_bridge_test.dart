import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';

/// MockBridge 逻辑测试：生命周期、命令回显、确定性与发送端状态机。
/// 借 testWidgets 的 FakeAsync 虚拟时钟推进 1Hz 定时器，不真等 1s。
void main() {
  testWidgets('接收端生命周期：立即快照 → 3s 后双源 → 停止归零', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final events = <ReceiverSnapshot>[];
    final sub = bridge.receiverSnapshotStream.listen(events.add);
    addTearDown(sub.cancel);

    await bridge.startReceiver(deviceName: '测试机', jitterTier: JitterTier.wifi);
    await tester.pump(); // 冲刷立即快照
    expect(events, isNotEmpty);
    expect(events.first.running, isTrue);
    expect(events.first.jitterTargetMs, 40);
    expect(events.first.sources.length, 1);
    expect(events.first.sources.first.streamId, 1);
    expect(events.first.sources.first.name, '客厅 PC');
    expect(events.first.sources.first.gainDb, 0.0);

    await tester.pump(const Duration(seconds: 3));
    expect(events.last.sources.length, 2);
    expect(events.last.sources[1].streamId, 2);

    await bridge.stopReceiver();
    await tester.pump();
    expect(events.last.running, isFalse);
    expect(events.last.sources, isEmpty);
  });

  testWidgets('命令回显：gain 钳位、mute 后电平归底', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final events = <ReceiverSnapshot>[];
    final sub = bridge.receiverSnapshotStream.listen(events.add);
    addTearDown(sub.cancel);

    await bridge.startReceiver(deviceName: '测试机', jitterTier: JitterTier.wired);
    await tester.pump();
    expect(events.first.jitterTargetMs, 15);

    await bridge.setSourceGain(1, -12.0);
    await tester.pump();
    expect(events.last.sources.first.gainDb, -12.0);

    // 超上限 → 钳到 +12
    await bridge.setSourceGain(1, 30.0);
    await tester.pump();
    expect(events.last.sources.first.gainDb, maxGainDb);

    await bridge.setSourceMute(1, true);
    await tester.pump();
    final muted = events.last.sources.first;
    expect(muted.muted, isTrue);
    expect(muted.levelDbfs, minGainDb);

    // flutter_test 在测试体结束时检查 pending timer（早于 addTearDown），须显式停机。
    await bridge.stopReceiver();
    await tester.pump();
  });

  testWidgets('发送端生命周期：connecting → connected → sentPackets 单调增长', (
    tester,
  ) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final events = <SenderSnapshot>[];
    final sub = bridge.senderSnapshotStream.listen(events.add);
    addTearDown(sub.cancel);

    await bridge.startSender(host: '192.168.1.20', deviceName: '测试机');
    await tester.pump();
    expect(events.last.link, SenderLinkState.connecting);
    expect(events.last.sentPackets, 0);

    await tester.pump(const Duration(seconds: 2));
    expect(events.last.link, SenderLinkState.connected);
    expect(events.last.host, '192.168.1.20');
    final after2s = events.last.sentPackets;
    expect(after2s, greaterThan(0));

    await tester.pump(const Duration(seconds: 1));
    // 第 3 个 tick 可能落进 1-tick 的重连窗口，此时不计数，故只断言不减。
    expect(
      events.last.link,
      anyOf(SenderLinkState.connected, SenderLinkState.reconnecting),
    );
    expect(events.last.sentPackets, greaterThanOrEqualTo(after2s));

    await bridge.stopSender();
    await tester.pump();
    expect(events.last.running, isFalse);
    expect(events.last.link, SenderLinkState.idle);
  });

  testWidgets('确定性：两个实例同一 tick 序列产生相同模拟值', (tester) async {
    final a = MockBridge();
    final b = MockBridge();
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    final ea = <ReceiverSnapshot>[];
    final eb = <ReceiverSnapshot>[];
    final sa = a.receiverSnapshotStream.listen(ea.add);
    final sb = b.receiverSnapshotStream.listen(eb.add);
    addTearDown(sa.cancel);
    addTearDown(sb.cancel);

    await a.startReceiver(deviceName: 'x', jitterTier: JitterTier.wifi);
    await b.startReceiver(deviceName: 'x', jitterTier: JitterTier.wifi);
    await tester.pump(const Duration(seconds: 6));

    expect(ea.length, eb.length);
    for (var i = 0; i < ea.length; i++) {
      final ra = ea[i];
      final rb = eb[i];
      expect(ra.sources.length, rb.sources.length, reason: 'tick $i 源数不一致');
      for (var j = 0; j < ra.sources.length; j++) {
        expect(
          ra.sources[j].levelDbfs,
          rb.sources[j].levelDbfs,
          reason: 'tick $i 源 $j 电平不一致',
        );
        expect(
          ra.sources[j].rttMs,
          rb.sources[j].rttMs,
          reason: 'tick $i 源 $j RTT 不一致',
        );
        expect(
          ra.sources[j].lossPct,
          rb.sources[j].lossPct,
          reason: 'tick $i 源 $j 丢包不一致',
        );
        expect(
          ra.sources[j].bufferedMs,
          rb.sources[j].bufferedMs,
          reason: 'tick $i 源 $j 水位不一致',
        );
        expect(
          ra.sources[j].underruns,
          rb.sources[j].underruns,
          reason: 'tick $i 源 $j underruns 不一致',
        );
      }
    }

    await a.stopReceiver();
    await b.stopReceiver();
    await tester.pump();
  });

  testWidgets('发现生命周期：start 先推空列表，1s 后推全量，stop 清空', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final events = <List<DiscoveredHost>>[];
    final sub = bridge.discoveredHostsStream.listen(events.add);
    addTearDown(sub.cancel);

    await bridge.startDiscovery(group: '');
    await tester.pump(); // 冲刷立即推送的空列表
    expect(events, isNotEmpty);
    expect(events.last, isEmpty);

    await tester.pump(const Duration(seconds: 1));
    expect(events.last.length, 2);
    expect(events.last[0].instance, 'living-room');
    expect(events.last[0].name, '客厅接收端');
    expect(events.last[0].host, '192.168.1.20');
    expect(events.last[0].address, '192.168.1.20:46000');
    expect(events.last[1].instance, 'study');
    expect(events.last[1].name, '书房接收端');
    expect(events.last[1].address, '192.168.1.21:46000');

    await bridge.stopDiscovery();
    await tester.pump();
    expect(events.last, isEmpty);
  });

  testWidgets('发现：重复 start 取消旧 Timer，只推一次列表', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final events = <List<DiscoveredHost>>[];
    final sub = bridge.discoveredHostsStream.listen(events.add);
    addTearDown(sub.cancel);

    await bridge.startDiscovery(group: '');
    await tester.pump(const Duration(milliseconds: 500));
    await bridge.startDiscovery(group: ''); // 旧 Timer 取消，重新计时
    await tester.pump();
    expect(events.last, isEmpty);

    // 若旧 Timer 未取消，t=1s 处会推一次列表。
    await tester.pump(const Duration(milliseconds: 600));
    expect(events.where((list) => list.isNotEmpty), isEmpty);

    // 新 Timer 在 t=1.5s 到期。
    await tester.pump(const Duration(milliseconds: 400));
    expect(events.last.length, 2);

    await bridge.stopDiscovery();
    await tester.pump();
  });

  testWidgets('发现：dispose 取消 Timer，不留 pending timer', (tester) async {
    final bridge = MockBridge();
    final events = <List<DiscoveredHost>>[];
    final sub = bridge.discoveredHostsStream.listen(events.add);
    addTearDown(sub.cancel);

    await bridge.startDiscovery(group: '');
    await tester.pump();
    expect(events.last, isEmpty);

    // 显式 dispose（早于 addTearDown 的 pending timer 检查）：若 Timer 未
    // 取消，本测试会在结束时报 pending timer。
    bridge.dispose();
    await tester.pump();
  });

  test('发现：discoveryStartError 原样抛给调用方', () async {
    final error = Exception('mdns daemon unavailable');
    final bridge = MockBridge(discoveryStartError: error);
    addTearDown(bridge.dispose);
    await expectLater(bridge.startDiscovery(group: ''), throwsA(same(error)));
  });
}
