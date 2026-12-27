import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/gen/api/discovery.dart' as gen;
import 'package:harmonic_bus/src/bridge/gen/api/types.dart' as gen;
import 'package:harmonic_bus/src/bridge/real_bridge.dart';

void main() {
  group('RealBridge 快照映射', () {
    test('mapSourceSnapshot：gen → UI 字段一一对应', () {
      const genSnapshot = gen.SourceSnapshot(
        streamId: 3,
        name: '客厅 PC',
        gainDb: -3.5,
        muted: true,
        levelDbfs: -18.25,
        bufferedMs: 41.5,
        jitterMs: 2.75,
        targetMs: 40,
        rttMs: 5.125,
        lossPct: 0.5,
        underruns: 7,
        overruns: 2,
        driftPpm: -12.5,
        host: '192.168.5.16',
      );
      final ui = RealBridge.mapSourceSnapshot(genSnapshot);
      expect(ui.streamId, 3);
      expect(ui.name, '客厅 PC');
      expect(ui.gainDb, -3.5);
      expect(ui.muted, true);
      expect(ui.levelDbfs, -18.25);
      expect(ui.bufferedMs, 41.5);
      expect(ui.jitterMs, 2.75);
      // 每源实时目标水位：水位徽章与图表参考线都靠它（自适应时逐源不同）。
      expect(ui.targetMs, 40);
      expect(ui.rttMs, 5.125);
      expect(ui.lossPct, 0.5);
      expect(ui.underruns, 7);
      expect(ui.overruns, 2);
      expect(ui.driftPpm, -12.5);
    });

    test('mapReceiverSnapshot：回填抖动目标水位，透传 running/listener/sources', () {
      const genSnapshot = gen.ReceiverSnapshot(
        running: true,
        listenerReady: false,
        listenerError: '控制端口监听异常（EINVAL），正在自动恢复',
        maxArrivalGapMs: 412.5,
        avgArrivalGapMs: 3.2,
        maxIngressMs: 0.8,
        sources: [
          gen.SourceSnapshot(
            streamId: 1,
            name: '客厅 PC',
            gainDb: 0,
            muted: false,
            levelDbfs: -16,
            bufferedMs: 40,
            jitterMs: 2,
            targetMs: 40,
            rttMs: 4,
            lossPct: 0,
            underruns: 0,
            overruns: 0,
            driftPpm: 0,
            host: '',
          ),
          gen.SourceSnapshot(
            streamId: 2,
            name: '安卓平板',
            gainDb: 0,
            muted: false,
            levelDbfs: -24,
            bufferedMs: 40,
            jitterMs: 2,
            targetMs: 40,
            rttMs: 6,
            lossPct: 0,
            underruns: 0,
            overruns: 0,
            driftPpm: 0,
            host: '',
          ),
        ],
      );
      final ui = RealBridge.mapReceiverSnapshot(
        genSnapshot,
        jitterTargetMs: 15,
      );
      expect(ui.running, true);
      expect(ui.listenerReady, false);
      expect(ui.listenerError, '控制端口监听异常（EINVAL），正在自动恢复');
      expect(ui.jitterTargetMs, 15);
      expect(ui.sources.map((s) => s.streamId), [1, 2]);
      expect(ui.maxArrivalGapMs, 412.5);
      expect(ui.avgArrivalGapMs, 3.2);
      // 宿主导入延迟必须透传：区分「网络断档」与「接收线程被卡住」。
      expect(ui.maxIngressMs, 0.8);
    });

    test('extractPlaybackHealthLine：提取接收端播放健康度行', () {
      const diag =
          'HarmonicBus v1.36.2\n'
          'receiver: running=true ctrl=192.168.5.22:46000\n'
          '  cb n=100 last=240f max=240f res_err=0 fill_iters=0\n'
          '  playback: restarts=2 rebuilding=false last_error=output stream error: Disconnected\n'
          'sender: idle\n';
      expect(
        RealBridge.extractPlaybackHealthLine(diag),
        'playback: restarts=2 rebuilding=false last_error=output stream error: Disconnected',
      );
      expect(RealBridge.extractPlaybackHealthLine('receiver: idle\n'), isNull);
    });

    test('extractReceiverBindSummary：提取接收端绑定地址与监听状态', () {
      const diag =
          'HarmonicBus v1.36.2\n'
          'receiver: running=true ctrl=0.0.0.0:46000 audio=0.0.0.0:46001 '
          'listener_ready=true listener_rebinds=0 listener_error=none jitter_target=40ms\n'
          'sender: idle\n';
      expect(
        RealBridge.extractReceiverBindSummary(diag),
        'ctrl=0.0.0.0:46000 audio=0.0.0.0:46001 listener_ready=true listener_rebinds=0',
      );
      expect(RealBridge.extractReceiverBindSummary('receiver: idle\n'), isNull);
    });

    test('resolveJitterTargetMs：auto 哨兵与越界值的本地展示值', () {
      // 负数是自适应哨兵（-1），本地展示换 hb_core AUTO_START_MS 对齐的
      // 起始提示值，绝不能让 clamp 把它变成 2ms 的"目标水位"。
      expect(RealBridge.resolveJitterTargetMs(JitterTier.auto.targetMs), 20.0);
      expect(RealBridge.resolveJitterTargetMs(-42), 20.0);
      // 正常值原样；越界值夹到 Rust 接受的范围。
      expect(RealBridge.resolveJitterTargetMs(40), 40.0);
      expect(RealBridge.resolveJitterTargetMs(2), 2.0);
      expect(RealBridge.resolveJitterTargetMs(300), 250.0);
    });

    test('encodeStartJitterMs：自动档编码记忆水位，固定档原样透传', () {
      expect(RealBridge.encodeStartJitterMs(JitterTier.auto), -1.0);
      expect(
        RealBridge.encodeStartJitterMs(JitterTier.auto, autoSeedMs: 20.0),
        -1.0,
      );
      expect(
        RealBridge.encodeStartJitterMs(JitterTier.auto, autoSeedMs: 125.0),
        -125.0,
      );
      expect(
        RealBridge.encodeStartJitterMs(JitterTier.auto, autoSeedMs: 300.0),
        -150.0,
      );
      // 固定档完全忽略 autoSeedMs。
      expect(
        RealBridge.encodeStartJitterMs(JitterTier.wired, autoSeedMs: 125.0),
        15.0,
      );
      expect(
        RealBridge.encodeStartJitterMs(JitterTier.wifi, autoSeedMs: 125.0),
        40.0,
      );
      expect(
        RealBridge.encodeStartJitterMs(JitterTier.stable, autoSeedMs: 125.0),
        85.0,
      );
    });

    test('mapSenderSnapshot：连接态 → connected，streamId 取会话 id', () {
      const genSnapshot = gen.SenderSnapshot(
        running: true,
        sessionId: 42,
        connected: true,
        rttMs: 3.5,
        sentPackets: 800,
        levelDbfs: -14,
      );
      final ui = RealBridge.mapSenderSnapshot(
        genSnapshot,
        host: '192.168.1.20',
      );
      expect(ui.running, true);
      expect(ui.link, SenderLinkState.connected);
      expect(ui.streamId, 42);
      expect(ui.host, '192.168.1.20');
      expect(ui.rttMs, 3.5);
      expect(ui.sentPackets, 800);
      expect(ui.levelDbfs, -14);
      expect(ui.lastError, isNull);
    });

    test('mapSenderSnapshot：透传最近一次连接错误', () {
      const genSnapshot = gen.SenderSnapshot(
        running: true,
        sessionId: 0,
        connected: false,
        rttMs: 0,
        sentPackets: 0,
        levelDbfs: -60,
        lastError: '连接失败：目标未响应',
      );
      final ui = RealBridge.mapSenderSnapshot(
        genSnapshot,
        host: '192.168.0.192',
      );
      expect(ui.link, SenderLinkState.connecting);
      expect(ui.lastError, '连接失败：目标未响应');
    });

    test('mapSenderSnapshot：断连但保留 session_id（宽限续连）→ reconnecting', () {
      const genSnapshot = gen.SenderSnapshot(
        running: true,
        sessionId: 42,
        connected: false,
        rttMs: 0,
        sentPackets: 800,
        levelDbfs: -60,
      );
      final ui = RealBridge.mapSenderSnapshot(genSnapshot, host: '');
      expect(ui.link, SenderLinkState.reconnecting);
      // 契约：未连接时 stream_id 归零（不展示旧 id）。
      expect(ui.streamId, 0);
    });

    test('mapSenderSnapshot：运行中未入会话 → connecting；停止 → idle', () {
      const connectingGen = gen.SenderSnapshot(
        running: true,
        sessionId: 0,
        connected: false,
        rttMs: 0,
        sentPackets: 0,
        levelDbfs: -60,
      );
      final connecting = RealBridge.mapSenderSnapshot(connectingGen, host: '');
      expect(connecting.link, SenderLinkState.connecting);
      expect(connecting.streamId, 0);

      const idleGen = gen.SenderSnapshot(
        running: false,
        sessionId: 0,
        connected: false,
        rttMs: 0,
        sentPackets: 0,
        levelDbfs: -60,
      );
      final idle = RealBridge.mapSenderSnapshot(idleGen, host: '');
      expect(idle.link, SenderLinkState.idle);
    });

    test('withCtrlPort：裸主机补 46000，已带端口原样透传', () {
      expect(RealBridge.withCtrlPort('192.168.1.20'), '192.168.1.20:46000');
      expect(RealBridge.withCtrlPort(' host-pc '), 'host-pc:46000');
      expect(
        RealBridge.withCtrlPort('192.168.1.20:46000'),
        '192.168.1.20:46000',
      );
      expect(
        RealBridge.withCtrlPort('192.168.1.20:47000'),
        '192.168.1.20:47000',
      );
    });

    test('mapDiscovered：gen 发现项 → UI 字段一一对应（含 stale）', () {
      const genDiscovered = gen.DiscoveredReceiver(
        instance: 'living-room',
        name: '客厅接收端',
        host: '192.168.1.20',
        port: 46000,
        address: '192.168.1.20:46000',
        stale: true,
      );
      final ui = RealBridge.mapDiscovered(genDiscovered);
      expect(ui.instance, 'living-room');
      expect(ui.name, '客厅接收端');
      expect(ui.host, '192.168.1.20');
      expect(ui.address, '192.168.1.20:46000');
      // 丢了几轮应答的设备仍出现在列表里，只是标记为可能已离线。
      expect(ui.stale, isTrue);
    });
  });

  group('托盘图标资产', () {
    final ico = File('assets/tray_icon.ico');
    final appIco = File('windows/runner/resources/app_icon.ico');

    test('存在且为合法 ICO（多尺寸，含 16x16 与 32x32 32bpp）', () {
      expect(ico.existsSync(), isTrue, reason: 'assets/tray_icon.ico 缺失');
      final bytes = ico.readAsBytesSync();
      expect(bytes.length, greaterThanOrEqualTo(22));
      // ICONDIR: reserved=0, type=1(icon)
      expect(bytes[0], 0);
      expect(bytes[1], 0);
      expect(bytes[2], 1);
      expect(bytes[3], 0);
      final count = bytes[4] | (bytes[5] << 8);
      expect(count, greaterThanOrEqualTo(2));

      /// 收集所有目录项：(宽, 高, 位深)。
      final entries = <(int, int, int)>[];
      for (var i = 0; i < count; i++) {
        final off = 6 + i * 16;
        final w = bytes[off] == 0 ? 256 : bytes[off];
        final h = bytes[off + 1] == 0 ? 256 : bytes[off + 1];
        final bits = bytes[off + 6] | (bytes[off + 7] << 8);
        entries.add((w, h, bits));
      }
      expect(
        entries.any((e) => e.$1 == 16 && e.$3 == 32),
        isTrue,
        reason: '需要 16x16 32bpp（任务栏小图标）',
      );
      expect(
        entries.any((e) => e.$1 == 32 && e.$3 == 32),
        isTrue,
        reason: '需要 32x32 32bpp（高 DPI 托盘）',
      );
    });

    test('托盘图标与软件图标一致（同一份 ICO，避免两套视觉）', () {
      expect(appIco.existsSync(), isTrue, reason: 'app_icon.ico 缺失');
      expect(
        ico.readAsBytesSync(),
        appIco.readAsBytesSync(),
        reason: '托盘图标应与软件图标完全相同（现场反馈两处图标不一致）',
      );
    });
  });
}
