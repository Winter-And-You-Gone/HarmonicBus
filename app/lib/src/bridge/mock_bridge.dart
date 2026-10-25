import 'dart:async';
import 'dart:math' as math;

import 'api.dart';

/// MockBridge：1Hz 定时器模拟引擎统计，驱动全部 UI 开发与测试。
///
/// 模拟输出由正弦 + 确定性 hash 噪声生成（无 Random），同一 tick 序列恒可复现，
/// 便于测试断言。第二个源在启动 3s 后"接入"，让单源态/多源态都能走查。
class MockBridge implements HarmonicBusBridge {
  MockBridge();

  static const _interval = Duration(seconds: 1);

  final _receiverCtrl = StreamController<ReceiverSnapshot>.broadcast();
  final _senderCtrl = StreamController<SenderSnapshot>.broadcast();
  Timer? _receiverTimer;
  Timer? _senderTimer;

  bool _receiverRunning = false;
  double _targetMs = JitterTier.wifi.targetMs;
  int _tick = 0;
  final _sources = <int, _MockSource>{};

  bool _senderRunning = false;
  SenderLinkState _link = SenderLinkState.idle;
  String _host = '';
  int _senderAge = 0;
  int _sentPackets = 0;

  @override
  Stream<ReceiverSnapshot> get receiverSnapshotStream => _receiverCtrl.stream;

  @override
  Stream<SenderSnapshot> get senderSnapshotStream => _senderCtrl.stream;

  @override
  Future<void> startReceiver({required String deviceName, required JitterTier jitterTier}) async {
    _receiverRunning = true;
    _targetMs = jitterTier.targetMs;
    _tick = 0;
    // 模拟两个采集端；名称即 hello.name 回填后的展示名（mock 固定值）。
    _sources
      ..clear()
      ..[1] = _MockSource('客厅 PC')
      ..[2] = _MockSource('安卓平板');
    _receiverTimer?.cancel();
    _receiverTimer = Timer.periodic(_interval, (_) => _onReceiverTick());
    _emitReceiver();
  }

  @override
  Future<void> stopReceiver() async {
    _receiverRunning = false;
    _receiverTimer?.cancel();
    _receiverTimer = null;
    _sources.clear();
    _emitReceiver();
  }

  @override
  Future<void> setSourceGain(int streamId, double gainDb) async {
    final source = _sources[streamId];
    if (source == null) return;
    source.gainDb = gainDb.clamp(minGainDb, maxGainDb);
    _emitReceiver();
  }

  @override
  Future<void> setSourceMute(int streamId, bool muted) async {
    final source = _sources[streamId];
    if (source == null) return;
    source.muted = muted;
    _emitReceiver();
  }

  @override
  Future<void> startSender({required String host, required String deviceName}) async {
    _senderRunning = true;
    _host = host;
    _senderAge = 0;
    _sentPackets = 0;
    _link = SenderLinkState.connecting;
    _senderTimer?.cancel();
    _senderTimer = Timer.periodic(_interval, (_) => _onSenderTick());
    _emitSender();
  }

  @override
  Future<void> stopSender() async {
    _senderRunning = false;
    _senderTimer?.cancel();
    _senderTimer = null;
    _link = SenderLinkState.idle;
    _host = '';
    _sentPackets = 0;
    _emitSender();
  }

  @override
  void dispose() {
    _receiverTimer?.cancel();
    _senderTimer?.cancel();
    _receiverCtrl.close();
    _senderCtrl.close();
  }

  // —— 模拟内核 ——

  void _onReceiverTick() {
    if (!_receiverRunning) return;
    _tick++;
    _emitReceiver();
  }

  void _onSenderTick() {
    if (!_senderRunning) return;
    _senderAge++;
    _link = _nextLink();
    // 120 帧/包 = 2.5ms → 400 包/s；未连接不计数。
    if (_link == SenderLinkState.connected) _sentPackets += 400;
    _emitSender();
  }

  SenderLinkState _nextLink() {
    if (_senderAge < 2) return SenderLinkState.connecting;
    // 已连接后偶发 1 个 tick 的重连窗口（确定性噪声触发）。
    if (_link == SenderLinkState.connected && _noise(_senderAge * 17 + 3) > 0.93) {
      return SenderLinkState.reconnecting;
    }
    return SenderLinkState.connected;
  }

  void _emitReceiver() {
    if (!_receiverRunning) {
      _receiverCtrl.add(ReceiverSnapshot(running: false, jitterTargetMs: _targetMs, sources: const []));
      return;
    }
    // 第二个源在第 3 个 tick 接入。
    final ids = <int>[1, if (_tick >= 3) 2];
    _receiverCtrl.add(ReceiverSnapshot(
      running: true,
      jitterTargetMs: _targetMs,
      sources: [for (final id in ids) _sourceSnapshot(id)],
    ));
  }

  SourceSnapshot _sourceSnapshot(int streamId) {
    final state = _sources[streamId]!;
    final t = _tick.toDouble();
    final phase = streamId == 1 ? 0.0 : 2.1;
    final period = streamId == 1 ? 8.0 : 11.0;
    final baseLevel = streamId == 1 ? -16.0 : -24.0;
    // 静音 → 引擎侧淡出，UI 电平归底。
    final level = state.muted
        ? minGainDb
        : baseLevel +
            7.0 * math.sin(2 * math.pi * t / period + phase) +
            (_noise(_tick * 7 + streamId) - 0.5) * 2.0;
    final rtt = (streamId == 1 ? 4.0 : 6.5) +
        2.0 * math.sin(2 * math.pi * t / 17 + phase) +
        _noise(_tick * 3 + streamId) * 1.5;
    // 偶发丢包尖峰，同时累积 underrun。
    final spike = _noise(_tick * 11 + streamId * 5) > 0.88;
    if (spike) state.underruns++;
    final loss = spike ? 0.5 + _noise(_tick * 13 + streamId) * 1.5 : 0.0;
    final buffered = _targetMs * (0.85 + 0.25 * math.sin(2 * math.pi * t / 9 + phase)) +
        (_noise(_tick * 5 + streamId) - 0.5) * 4.0;
    return SourceSnapshot(
      streamId: streamId,
      name: state.name,
      gainDb: state.gainDb,
      muted: state.muted,
      levelDbfs: level,
      bufferedMs: buffered,
      jitterMs: 2.0 + 1.5 * _noise(_tick * 19 + streamId),
      rttMs: rtt,
      lossPct: loss,
      underruns: state.underruns,
      overruns: state.overruns,
      driftPpm: -40.0 + 80.0 * math.sin(2 * math.pi * t / 23 + phase),
    );
  }

  void _emitSender() {
    if (!_senderRunning) {
      _senderCtrl.add(SenderSnapshot.idle);
      return;
    }
    final connected = _link == SenderLinkState.connected;
    _senderCtrl.add(SenderSnapshot(
      running: true,
      link: _link,
      host: _host,
      streamId: connected ? 7 : 0,
      rttMs: connected
          ? 3.5 + 1.5 * math.sin(2 * math.pi * _senderAge / 15) + _noise(_senderAge * 5)
          : 0,
      sentPackets: _sentPackets,
      levelDbfs: connected
          ? -14.0 + 6.0 * math.sin(2 * math.pi * _senderAge / 7) + (_noise(_senderAge * 9) - 0.5) * 2.0
          : minGainDb,
    ));
  }

  /// 确定性伪噪声 ∈ [0,1)：跨平台 sin-hash，同一整数输入恒定。
  double _noise(int i) {
    final x = math.sin(i * 12.9898) * 43758.5453;
    return x - x.floorToDouble();
  }
}

class _MockSource {
  _MockSource(this.name);

  final String name;
  double gainDb = 0.0;
  bool muted = false;
  int underruns = 0;
  int overruns = 0;
}
