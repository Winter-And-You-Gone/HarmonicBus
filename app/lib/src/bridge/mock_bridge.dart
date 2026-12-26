import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'api.dart';

/// MockBridge：1Hz 定时器模拟引擎统计，驱动全部 UI 开发与测试。
///
/// 模拟输出由正弦 + 确定性 hash 噪声生成（无 Random），同一 tick 序列恒可复现，
/// 便于测试断言。第二个源在启动 3s 后"接入"，让单源态/多源态都能走查。
///
/// 可选注入用于 UI 测试：启动失败、蓝牙默认输出、强制链路质量。
class MockBridge implements HarmonicBusBridge {
  MockBridge({
    this.receiverStartError,
    this.senderStartError,
    List<DiscoveredHost>? discoveredHosts,
    this.discoveryStartError,
    this.bluetoothOutput = false,
    this.linkScoreOverride,
  }) : discoveredHosts = discoveredHosts ?? defaultDiscoveredHosts;

  /// 非空时 `startReceiver` 抛出该错误（模拟端口占用/设备缺失）。
  final Object? receiverStartError;

  /// 非空时 `startSender` 抛出该错误（模拟地址错误/采集失败）。
  final Object? senderStartError;

  /// 发现列表的模拟结果；默认两台接收端。
  final List<DiscoveredHost> discoveredHosts;

  /// 非空时 `startDiscovery` 抛出该错误（模拟 mDNS 守护进程不可用）。
  final Object? discoveryStartError;

  /// `defaultOutputIsBluetooth` 的返回值（模拟蓝牙默认输出）。
  final bool bluetoothOutput;

  /// 非空时 `linkScore` 恒返回该分数（UI 徽章测试）。
  final int? linkScoreOverride;

  static const defaultDiscoveredHosts = <DiscoveredHost>[
    DiscoveredHost(
      instance: 'living-room',
      name: '客厅接收端',
      host: '192.168.1.20',
      address: '192.168.1.20:46000',
    ),
    DiscoveredHost(
      instance: 'study',
      name: '书房接收端',
      host: '192.168.1.21',
      address: '192.168.1.21:46000',
    ),
  ];

  static const _interval = Duration(seconds: 1);
  static const _discoveryDelay = Duration(seconds: 1);

  final _receiverCtrl = StreamController<ReceiverSnapshot>.broadcast();
  final _senderCtrl = StreamController<SenderSnapshot>.broadcast();
  final _discoveryCtrl = StreamController<List<DiscoveredHost>>.broadcast();
  Timer? _receiverTimer;
  Timer? _senderTimer;
  Timer? _discoveryTimer;
  bool _disposed = false;

  bool _receiverRunning = false;
  double _targetMs = JitterTier.wifi.targetMs;

  /// 由 `setJitterTargetNow` 写入、下一次 start 消费（对齐 Rust 覆盖语义）。
  double? _jitterOverrideMs;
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
  Stream<List<DiscoveredHost>> get discoveredHostsStream =>
      _discoveryCtrl.stream;

  /// 测试用：直接推一帧发现列表，模拟真实广播探测结果时有时无
  /// （群组模式下只剩广播通道，单轮漏应答会让列表短暂缺项）。
  @visibleForTesting
  void emitHosts(List<DiscoveredHost> hosts) {
    if (_disposed) return;
    _discoveryCtrl.add(List<DiscoveredHost>.unmodifiable(hosts));
  }

  @override
  Future<void> startDiscovery({required String group}) async {
    final startError = discoveryStartError;
    if (startError != null) throw startError;
    if (_disposed) return;
    // 幂等：重复调用取消旧 Timer，重新从空列表开始（模拟重新浏览）。
    _discoveryTimer?.cancel();
    _discoveryCtrl.add(const []);
    _discoveryTimer = Timer(_discoveryDelay, () {
      _discoveryTimer = null;
      if (_disposed) return;
      _discoveryCtrl.add(List<DiscoveredHost>.unmodifiable(discoveredHosts));
    });
  }

  @override
  Future<void> stopDiscovery() async {
    _discoveryTimer?.cancel();
    _discoveryTimer = null;
    // dispose 后页面可能还会走一次 leave 清理：静默忽略，避免向已关闭的
    // 控制器写事件（真机上桥的生命周期比页面长，这里是防御性语义）。
    if (_disposed) return;
    _discoveryCtrl.add(const []);
  }

  /// 测试用：最近一次 `startReceiver` 传入的自动档冷启动记忆水位。
  double? lastAutoSeedMs;

  @override
  Future<void> startReceiver({
    required String deviceName,
    required JitterTier jitterTier,
    String group = '',
    String password = '',
    String? outputDevice,
    double? autoSeedMs,
  }) async {
    final startError = receiverStartError;
    if (startError != null) throw startError;
    lastAutoSeedMs = autoSeedMs;
    _receiverRunning = true;
    final fallbackTarget =
        jitterTier.isAuto &&
            autoSeedMs != null &&
            autoSeedMs.isFinite &&
            autoSeedMs >= autoJitterStartMs
        ? autoSeedMs.clamp(autoJitterStartMs, autoJitterMaxMs).toDouble()
        : jitterTier.targetMs;
    _targetMs = _jitterOverrideMs ?? fallbackTarget;
    _jitterOverrideMs = null; // 覆盖只消费一次（Rust 在 start 成功后清除）
    _tick = 0;
    // 模拟两个采集端；名称即 hello.name 回填后的展示名（mock 固定值）。
    _sources
      ..clear()
      ..addAll({
        for (final (id, name, host) in mockReceiverSources)
          id: _MockSource(name, host: host),
      });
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
    // 与 RealBridge 同语义：停止态展示下一次 start 将采用的目标水位
    // （运行中切档时覆盖尚未消费）。
    _targetMs = _jitterOverrideMs ?? _targetMs;
    _emitReceiver();
  }

  /// 测试用：接收端启动时装入的源（默认两台；回环守卫用例可注入带 IP 的源）。
  List<(int, String, String)> mockReceiverSources = const [
    (1, '客厅 PC', ''),
    (2, '安卓平板', ''),
  ];

  /// 测试用：最后一次 `startSender` 的参数（null = 根本没发起）。
  ({String host, String deviceName, String group})? lastSenderStart;

  /// 测试用：接收端设备列表的假数据（页面与勾选用例直接注入）。
  final List<DiscoveredSender> mockSenders = [];

  /// 测试用：最近一次 `setReceiverSelection` 的参数，断言用。
  ({bool acceptAll, List<String> names, List<String> invite})? lastSelection;

  @override
  bool get receiverRunning => _receiverRunning;

  @override
  Future<List<DiscoveredSender>> receiverSenders() async =>
      List.of(mockSenders);

  @override
  Future<List<String>> receiverSourceHosts() async => [
    for (final (_, _, host) in mockReceiverSources)
      if (host.isNotEmpty) host,
  ];

  @override
  Future<void> setReceiverSelection({
    required bool acceptAll,
    required List<String> names,
    required List<String> invite,
  }) async {
    lastSelection = (acceptAll: acceptAll, names: names, invite: invite);
  }

  /// 测试用：注入"接收端邀请本机连接"的列表。
  final List<WantedReceiver> mockWanted = [];

  @override
  Future<void> startPresence({
    required String deviceName,
    required String group,
  }) async {}

  @override
  Future<List<WantedReceiver>> presenceWanted() async => List.of(mockWanted);

  @override
  Future<void> stopPresence() async {}

  @override
  void setJitterTargetNow(double jitterMs) {
    if (!jitterMs.isFinite) return;
    final target = jitterMs.clamp(2.0, 250.0).toDouble();
    _jitterOverrideMs = target;
    // 未运行时立刻反映到停止态快照（页面顶部的目标水位）；运行中保持
    // 当前会话水位，只把覆盖留给下一次 start。
    if (!_receiverRunning) {
      _targetMs = target;
      _emitReceiver();
    }
  }

  /// 与 `crates/hb_bridge/src/api/quality.rs` 同阈值；生产走 Rust 函数，
  /// 这里只为 Mock/测试提供确定性分档。
  @override
  int linkScore({
    required double rttMs,
    required double jitterMs,
    required double lossPct,
  }) => linkScoreOverride ?? _scoreFrom(rttMs, jitterMs, lossPct);

  /// 与 `quality.rs` 同口径的简化实现（仅给 Mock/测试用）。
  static int _scoreFrom(double rttMs, double jitterMs, double lossPct) {
    if (!rttMs.isFinite || !jitterMs.isFinite || !lossPct.isFinite) return 0;
    double jf = jitterMs <= 35
        ? 100
        : jitterMs <= 150
        ? 100 + (30 - 100) * ((jitterMs - 35) / 115)
        : 30 + (0 - 30) * ((jitterMs - 150) / 150).clamp(0.0, 1.0);
    double lf = lossPct <= 0.1
        ? 100
        : lossPct <= 2
        ? 100 + (60 - 100) * ((lossPct - 0.1) / 1.9)
        : 60 + (0 - 60) * ((lossPct - 2) / 3).clamp(0.0, 1.0);
    double rf = rttMs <= 30
        ? 100
        : rttMs <= 80
        ? 100 + (70 - 100) * ((rttMs - 30) / 50)
        : 70 + (0 - 70) * ((rttMs - 80) / 120).clamp(0.0, 1.0);
    jf = jf.clamp(0.0, 100.0);
    lf = lf.clamp(0.0, 100.0);
    rf = rf.clamp(0.0, 100.0);
    if (jf <= 0 || lf <= 0 || rf <= 0) return 0;
    final v =
        100 *
        math.pow(jf / 100, 0.55) *
        math.pow(lf / 100, 0.30) *
        math.pow(rf / 100, 0.15);
    return v.round().clamp(0, 100);
  }

  @override
  Future<bool> defaultOutputIsBluetooth() async => bluetoothOutput;

  /// 测试注入的假设备列表；默认两台（模拟有多块声卡的机器）。
  List<String> audioDevices = const [
    'Speakers (Realtek(R) Audio)',
    'Headphones (USB Audio Device)',
  ];

  @override
  Future<List<String>> listAudioDevices() async => audioDevices;

  /// 最近一次运行中切换设备的选择（测试断言用；null = 默认设备）。
  String? lastSwitchedOutputDevice;
  String? lastSwitchedCaptureDevice;

  @override
  Future<void> switchOutputDevice(String? device) async {
    if (!_receiverRunning) {
      throw StateError('接收端未运行，无法切换播放设备');
    }
    lastSwitchedOutputDevice = device;
  }

  @override
  Future<void> switchCaptureDevice(String? device) async {
    if (!_senderRunning) {
      throw StateError('采集端未运行，无法切换采集设备');
    }
    lastSwitchedCaptureDevice = device;
  }

  @override
  Future<String> diagnostics() async => const String.fromEnvironment(
    'HB_MOCK_DIAGNOSTICS',
    defaultValue:
        'HarmonicBus v1.1.1 (mock)\n'
        'local ipv4:\n  192.168.1.20 (mock0)\n'
        'receiver: idle\n'
        'discovery:\n'
        'mdns: ok (count=2)\n'
        'broadcast: ok (count=2)\n'
        'sender: idle\n',
  );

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
  Future<void> startSender({
    required String host,
    required String deviceName,
    String group = '',
    String password = '',
    String? captureDevice,
  }) async {
    final startError = senderStartError;
    if (startError != null) throw startError;
    // 测试用：记下最后一次真正发起的发送（回环守卫用例断言“根本没发起”）。
    lastSenderStart = (host: host, deviceName: deviceName, group: group);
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
    if (_disposed) return;
    _disposed = true;
    _receiverTimer?.cancel();
    _senderTimer?.cancel();
    _discoveryTimer?.cancel();
    _discoveryTimer = null;
    _receiverCtrl.close();
    _senderCtrl.close();
    _discoveryCtrl.close();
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
    if (_link == SenderLinkState.connected &&
        _noise(_senderAge * 17 + 3) > 0.93) {
      return SenderLinkState.reconnecting;
    }
    return SenderLinkState.connected;
  }

  void _emitReceiver() {
    if (!_receiverRunning) {
      _receiverCtrl.add(
        ReceiverSnapshot(
          running: false,
          jitterTargetMs: _targetMs,
          sources: const [],
        ),
      );
      return;
    }
    // 第二个源在第 3 个 tick 接入。
    final ids = <int>[1, if (_tick >= 3) 2];
    _receiverCtrl.add(
      ReceiverSnapshot(
        running: true,
        jitterTargetMs: _targetMs,
        sources: [for (final id in ids) _sourceSnapshot(id)],
      ),
    );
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
    final rtt =
        (streamId == 1 ? 4.0 : 6.5) +
        2.0 * math.sin(2 * math.pi * t / 17 + phase) +
        _noise(_tick * 3 + streamId) * 1.5;
    // 偶发丢包尖峰，同时累积 underrun。
    final spike = _noise(_tick * 11 + streamId * 5) > 0.88;
    if (spike) state.underruns++;
    final loss = spike ? 0.5 + _noise(_tick * 13 + streamId) * 1.5 : 0.0;
    final buffered =
        _targetMs * (0.85 + 0.25 * math.sin(2 * math.pi * t / 9 + phase)) +
        (_noise(_tick * 5 + streamId) - 0.5) * 4.0;
    return SourceSnapshot(
      streamId: streamId,
      name: state.name,
      gainDb: state.gainDb,
      muted: state.muted,
      levelDbfs: level,
      bufferedMs: buffered,
      jitterMs: 2.0 + 1.5 * _noise(_tick * 19 + streamId),
      // 模拟自适应的实时目标（与 Rust 算法同口径：3×抖动+8，钳在 12–60）。
      targetMs: (3.0 * (2.0 + 1.5 * _noise(_tick * 19 + streamId)) + 8.0)
          .clamp(12.0, 60.0)
          .toDouble(),
      rttMs: rtt,
      lossPct: loss,
      underruns: state.underruns,
      overruns: state.overruns,
      driftPpm: -40.0 + 80.0 * math.sin(2 * math.pi * t / 23 + phase),
      host: state.host,
    );
  }

  void _emitSender() {
    if (!_senderRunning) {
      _senderCtrl.add(SenderSnapshot.idle);
      return;
    }
    final connected = _link == SenderLinkState.connected;
    _senderCtrl.add(
      SenderSnapshot(
        running: true,
        link: _link,
        host: _host,
        streamId: connected ? 7 : 0,
        rttMs: connected
            ? 3.5 +
                  1.5 * math.sin(2 * math.pi * _senderAge / 15) +
                  _noise(_senderAge * 5)
            : 0,
        sentPackets: _sentPackets,
        levelDbfs: connected
            ? -14.0 +
                  6.0 * math.sin(2 * math.pi * _senderAge / 7) +
                  (_noise(_senderAge * 9) - 0.5) * 2.0
            : minGainDb,
      ),
    );
  }

  /// 确定性伪噪声 ∈ [0,1)：跨平台 sin-hash，同一整数输入恒定。
  double _noise(int i) {
    final x = math.sin(i * 12.9898) * 43758.5453;
    return x - x.floorToDouble();
  }
}

class _MockSource {
  _MockSource(this.name, {this.host = ''});

  final String name;

  /// 源的 TCP 对端 IP（回环守卫用例需要造出“本机正在收某 IP”的现场）。
  final String host;
  double gainDb = 0.0;
  bool muted = false;
  int underruns = 0;
  int overruns = 0;
}
