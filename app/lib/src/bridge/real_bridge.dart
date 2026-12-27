import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;

import '../diagnostics/app_logs.dart';
import '../diagnostics/diagnostics_log.dart';
import 'api.dart';
import 'gen/api/discovery.dart' as gen;
import 'gen/api/diagnostics.dart' as gen;
import 'gen/api/presence.dart' as gen;
import 'gen/api/quality.dart' as gen;
import 'gen/api/receiver.dart' as gen;
import 'gen/api/sender.dart' as gen;
import 'gen/api/system.dart' as gen;
import 'gen/api/types.dart' as gen;
import 'gen/frb_generated.dart' show RustLib;
import 'metrics_log.dart';
import 'platform_channel.dart';

/// hb_net CTRL_PORT（docs/protocol.md §1）：接收端 TCP 控制端口。
/// Dart 侧无法引用 Rust 常量，两处须同步修改。
const int _ctrlPort = 46000;

/// RealBridge：[HarmonicBusBridge] 的 flutter_rust_bridge 实现，
/// 包装 crates/hb_bridge 的 ReceiverSession/SenderSession。
///
/// 铁律（docs/architecture.md）：音频数据不过桥——这里只搬运控制命令与
/// 1 Hz 统计快照，并把 gen 类型薄映射为 api.dart 的 UI 类型。
/// gen 的会话级快照仍没有抖动目标水位字段（逐源 targetMs 已有），
/// 会话级目标由 startReceiver 的档位决定，本类自行保存并在快照映射时回填。
class RealBridge implements HarmonicBusBridge {
  RealBridge();

  static bool _rustLibReady = false;

  /// 加载 Rust 动态库并初始化 flutter_rust_bridge。幂等。
  ///
  /// 失败抛 [BridgeInitError]：调用方（main）应呈现错误界面而非白屏。
  static Future<void> load() async {
    if (_rustLibReady) return;
    try {
      await RustLib.init(externalLibrary: _locateNativeLibrary());
      _rustLibReady = true;
    } on Object catch (error) {
      throw BridgeInitError('hb_bridge native library failed to load.', error);
    }
  }

  /// 定位 hb_bridge 动态库；找不到返回 null 交给 FRB 默认加载器
  /// （裸名 open → 可执行文件同目录，即打包布局）。
  ///
  /// 候选顺序覆盖三种布局：crate 独立构建（FRB 默认约定）、Cargo 工作区
  /// 构建（本仓库 target/）、打包后与 exe 同目录（CMake install）。
  static ExternalLibrary? _locateNativeLibrary() {
    if (!Platform.isWindows) return null; // 本期仅 Windows，其余平台走默认
    final current = Directory.current.path;
    final exeDir = _exeDirectory();
    final candidates = <String>[
      ...[
        'crates/hb_bridge/target/release',
        'target/release',
        'target/debug',
      ].map((rel) => '$current/../$rel/hb_bridge.dll'),
      '$current/target/release/hb_bridge.dll',
      if (exeDir != null) '$exeDir/hb_bridge.dll',
    ];
    for (final candidate in candidates) {
      if (File(candidate).existsSync()) {
        return ExternalLibrary.open(candidate);
      }
    }
    return null;
  }

  static String? _exeDirectory() {
    final exe = Platform.resolvedExecutable;
    final i = exe.lastIndexOf(Platform.pathSeparator);
    return i <= 0 ? null : exe.substring(0, i);
  }

  final _receiverCtrl = StreamController<ReceiverSnapshot>.broadcast();
  final _senderCtrl = StreamController<SenderSnapshot>.broadcast();
  final _discoveryCtrl = StreamController<List<DiscoveredHost>>.broadcast();

  gen.ReceiverSession? _receiver;

  /// 发送端存在播报会话（采集端页面打开期间有效）。与推流会话解耦：
  /// 播报失败只影响"能否被接收端发现"，不影响发送。
  gen.PresenceSession? _presence;
  StreamSubscription<gen.ReceiverSnapshot>? _receiverSub;

  gen.DiscoverySession? _discovery;
  StreamSubscription<List<gen.DiscoveredReceiver>>? _discoverySub;

  /// 1 Hz 指标 CSV（Windows；失败时 no-op）。随接收会话启停。
  MetricsRecorder? _metrics;

  /// 接收端播放健康度轮询计数与上次写入日志的行，用于把 Oboe/WASAPI 重建与
  /// 最近错误写进 `app-YYYY-MM-DD.log`（零 FRB 签名改动，仅在状态变化时落盘）。
  int _rxDiagTicks = 0;
  String? _lastPlaybackHealth;
  bool? _lastListenerReady;
  String? _lastListenerError;

  /// 发现/接收/发送会话的代际号：stop/dispose 递增，使仍在 await 中的 start
  /// 放弃后续副作用（避免页面快速离开再进入时，旧 start 覆盖新会话）。
  int _discoveryGeneration = 0;
  int _receiverGeneration = 0;
  int _senderGeneration = 0;

  /// 多播锁的“代际所有者”：只有当前所有者能释放，避免旧 start 的清理
  /// 抢在新 start 持锁后释放。0 = 未持有。
  int _discoveryLockOwner = 0;
  int _receiverLockOwner = 0;

  /// Dart 侧的多播锁持有状态：只用于保证 acquire/release 严格配对
  /// （Kotlin 侧按调用次数 refcount，重复 acquire 会泄漏）。非 Android
  /// 平台 setMulticastLock 是 no-op，但状态仍保持一致，便于测试与推理。
  bool _discoveryMulticastHeld = false;
  bool _receiverMulticastHeld = false;

  /// Target of the session that is (or was last) running; what the mixer
  /// header shows while running, and in the stopped state after a start.
  double _jitterTargetMs = JitterTier.wifi.targetMs;

  /// Override written by `setJitterTargetNow` and not yet consumed by a
  /// successful start. Rust keeps it until a start succeeds (a failed start
  /// can retry with it), so it also wins over the caller's tier argument.
  double? _pendingJitterTargetMs;

  gen.SenderSession? _sender;
  StreamSubscription<gen.SenderSnapshot>? _senderSub;
  String _senderHost = '';
  bool _disposed = false;

  /// 最近一帧发送快照，供内存诊断日志每秒落一行。
  SenderSnapshot? _lastSenderSnapshot;
  Timer? _diagTimer;

  @override
  Stream<ReceiverSnapshot> get receiverSnapshotStream => _receiverCtrl.stream;

  @override
  Stream<SenderSnapshot> get senderSnapshotStream => _senderCtrl.stream;

  @override
  Stream<List<DiscoveredHost>> get discoveredHostsStream =>
      _discoveryCtrl.stream;

  @override
  Future<String> diagnostics() async {
    final rust = gen.diagnostics();
    final platform = await platformDiagnostics();
    final logPath = _metrics?.path ?? MetricsRecorder.logDirectory()?.path;
    final logLine = 'metrics log: ${logPath ?? 'none'}';
    final base = platform.isEmpty ? rust : '$rust\n$platform';
    return '$base$logLine\n';
  }

  @override
  Future<void> startDiscovery({required String group}) async {
    if (_disposed) return;
    final generation = ++_discoveryGeneration;
    // 幂等：先拆旧会话（不推空列表，避免 UI 在选择之间闪一下手动态）。
    await _teardownDiscovery(emitEmpty: false);
    if (_disposed || generation != _discoveryGeneration) return;
    // Android 多播锁先于浏览：daemon 的首次查询就能被收到。
    await _acquireMulticast(discovery: true, generation: generation);
    if (_disposed || generation != _discoveryGeneration) {
      await _releaseMulticast(discovery: true, onlyIfGeneration: generation);
      return;
    }
    gen.DiscoverySession? session;
    try {
      session = await gen.DiscoverySession.start(group: group);
      if (_disposed || generation != _discoveryGeneration) {
        // stop/dispose 与 start 竞争：新会话立即关掉，不写已关闭的控制器。
        // 锁只在仍是本代持有时释放，避免抢走新 start 的锁。
        await session.stop();
        await _releaseMulticast(discovery: true, onlyIfGeneration: generation);
        return;
      }
      _discovery = session;
      // 每个会话只订阅一次：gen 的 snapshotStream 每次调用都会在 Rust 侧
      // 起一条推送线程，多页面共用经本 broadcast 控制器分发。
      _discoverySub = session.snapshotStream().listen(
        (snapshot) {
          if (_disposed) return;
          _discoveryCtrl.add([
            for (final receiver in snapshot) mapDiscovered(receiver),
          ]);
        },
        // 与统计流同策略：发现流错误不进 UI 流（StreamBuilder/订阅方会被
        // 错误打断），记日志即可；接收端消失/找不到都是空列表而非错误。
        onError: (Object error, StackTrace stack) {
          debugPrint('RealBridge: discovery snapshot stream error: $error');
        },
        onDone: _clearDiscoverySub,
      );
    } on Object {
      if (generation == _discoveryGeneration) {
        // start 失败：释放半成品与多播锁，UI 捕获后回退手动。
        await _teardownDiscovery(emitEmpty: false);
      } else {
        await session?.stop();
        await _releaseMulticast(discovery: true, onlyIfGeneration: generation);
      }
      rethrow;
    }
  }

  @override
  Future<void> stopDiscovery() {
    _discoveryGeneration++;
    return _teardownDiscovery(emitEmpty: true);
  }

  @override
  Future<void> startReceiver({
    required String deviceName,
    required JitterTier jitterTier,
    String group = '',
    String password = '',
    String? outputDevice,
    double? autoSeedMs,
  }) async {
    final generation = ++_receiverGeneration;
    // UI 正常不会在运行中重复启动；防御性先停（Rust stop 幂等）。
    // Rust 的覆盖优先于本次档位参数（ReceiverSession::start 内已如此），
    // 本地先算出同一个值，供运行态快照回填。自适应档的档位参数是 -1 哨兵，
    // 若调用方传入持久化记忆水位 autoSeedMs（20..=150ms），编码为 -autoSeedMs
    // 透传给 Rust resolve_jitter_request，本地展示同步用该值（-1 不进 UI）。
    final requested = jitterTier.targetMs;
    final wireJitterMs = encodeStartJitterMs(
      jitterTier,
      autoSeedMs: autoSeedMs,
    );
    final seededDisplay =
        jitterTier.isAuto && wireJitterMs <= -autoJitterStartMs
        ? -wireJitterMs
        : null;
    final target =
        _pendingJitterTargetMs ??
        seededDisplay ??
        (requested < 0 ? autoJitterStartMs : requested);
    await _teardownReceiver();
    if (_disposed || generation != _receiverGeneration) return;
    _jitterTargetMs = target;
    // Android 上接收端要收广播/组播地址的 UDP 包（发现应答与音频流），
    // 持锁期间省电策略不会过滤这些地址；必须先于会话建立拿到锁，
    // 否则首包（握手/音频）会被内核丢掉。
    await _acquireMulticast(discovery: false, generation: generation);
    if (_disposed || generation != _receiverGeneration) {
      await _releaseMulticast(discovery: false, onlyIfGeneration: generation);
      return;
    }
    gen.ReceiverSession? session;
    try {
      session = await gen.ReceiverSession.startWithOutput(
        name: deviceName,
        jitterMs: wireJitterMs,
        group: group,
        password: password,
        outputDevice: outputDevice,
      );
      if (_disposed || generation != _receiverGeneration) {
        // stop/dispose 与 start 竞争：锁只在仍是本代持有时释放。
        await session.stop();
        await _releaseMulticast(discovery: false, onlyIfGeneration: generation);
        return;
      }
      _pendingJitterTargetMs = null; // Rust 在 start 成功后清除覆盖
      _receiver = session;
      _rxDiagTicks = 0;
      _lastPlaybackHealth = null;
      _lastListenerReady = null;
      _lastListenerError = null;
      // 启动即记录绑定地址（TCP/UDP）到 app-*.log，便于事后排查换 IP / 监听问题。
      final bindSummary = extractReceiverBindSummary(gen.diagnostics());
      AppLogs.add(bindSummary == null ? 'rx start' : 'rx start $bindSummary');
      // 1 Hz 指标 CSV（Windows）；失败自动 no-op，不影响音频。
      _metrics = MetricsRecorder.start();
      // 每个会话只订阅一次：gen 的 snapshotStream 每次调用都会在 Rust 侧
      // 起一条推送线程，多页面共用经本 broadcast 控制器分发。
      _receiverSub = session.snapshotStream().listen(
        (snapshot) {
          if (_disposed) return;
          final mapped = mapReceiverSnapshot(
            snapshot,
            jitterTargetMs: _jitterTargetMs,
          );
          if (_lastListenerReady != mapped.listenerReady ||
              _lastListenerError != mapped.listenerError) {
            _lastListenerReady = mapped.listenerReady;
            _lastListenerError = mapped.listenerError;
            AppLogs.add(
              'rx listener ready=${mapped.listenerReady} '
              'running=${mapped.running} '
              'err=${mapped.listenerError ?? 'none'}',
            );
          }
          _receiverCtrl.add(mapped);
          _metrics?.record(mapped);
          _rxDiagTicks++;
          final suspectStall = mapped.sources.any((s) => s.bufferedMs == 0);
          if (_rxDiagTicks % 5 == 0 || suspectStall) {
            _logPlaybackHealthIfChanged();
          }
        },
        // gen 流的错误不进 UI 流：页面 StreamBuilder 用 snap.data! 取值，
        // 错误会直接砸出异常界面。记日志即可（错误仅序列化异常等罕见路径）。
        onError: (Object error, StackTrace stack) {
          debugPrint('RealBridge: receiver snapshot stream error: $error');
        },
        onDone: _clearReceiverSub,
      );
    } on Object {
      if (generation == _receiverGeneration) {
        // start 失败时引擎从未运行；teardown 释放锁并补一条停止快照，
        // 确保 UI 回到停止态（RealBridge 可能刚拆掉旧会话）。
        await _teardownReceiver();
      } else {
        await session?.stop();
        await _releaseMulticast(discovery: false, onlyIfGeneration: generation);
        if (!_disposed) {
          _receiverCtrl.add(
            ReceiverSnapshot(
              running: false,
              jitterTargetMs: _jitterTargetMs,
              sources: const [],
            ),
          );
        }
      }
      rethrow;
    }
  }

  @override
  Future<void> stopReceiver() {
    _receiverGeneration++;
    return _teardownReceiver();
  }

  @override
  bool get receiverRunning => _receiver != null;

  @override
  Future<List<DiscoveredSender>> receiverSenders() async {
    final session = _receiver;
    if (session == null) return const [];
    final rows = await session.senders();
    return [
      for (final r in rows)
        DiscoveredSender(name: r.name, host: r.host, stale: r.stale),
    ];
  }

  @override
  Future<List<String>> receiverSourceHosts() async {
    final session = _receiver;
    if (session == null) return const [];
    return session.sourceHosts();
  }

  @override
  Future<void> setReceiverSelection({
    required bool acceptAll,
    required List<String> names,
    required List<String> invite,
  }) async {
    await _receiver?.setSelection(
      acceptAll: acceptAll,
      names: names,
      invite: invite,
    );
  }

  @override
  Future<void> startPresence({
    required String deviceName,
    required String group,
  }) async {
    await _teardownPresence();
    try {
      _presence = await gen.PresenceSession.start(
        name: deviceName,
        group: group,
      );
    } on Object catch (error) {
      // 播报失败不致命：手填地址仍可发送。
      debugPrint('RealBridge: presence start failed: $error');
      _presence = null;
      rethrow;
    }
  }

  @override
  Future<List<WantedReceiver>> presenceWanted() async {
    final presence = _presence;
    if (presence == null) return const [];
    final rows = await presence.wanted();
    return [
      for (final w in rows)
        WantedReceiver(host: w.host, port: w.port, address: w.address),
    ];
  }

  @override
  Future<void> stopPresence() => _teardownPresence();

  Future<void> _teardownPresence() async {
    final presence = _presence;
    _presence = null;
    if (presence == null) return;
    try {
      await presence.stop();
    } on Object catch (error) {
      debugPrint('RealBridge: presence stop failed: $error');
    }
  }

  @override
  void setJitterTargetNow(double jitterMs) {
    if (_disposed) return;
    // 原值透传给 Rust：负数是"开自适应"的哨兵，由引擎侧解释。
    gen.setJitterTargetNow(jitterMs: jitterMs);
    // 本地状态只存展示值：哨兵/越界值不许进 UI（clamp 会把 -1 变成 2ms）。
    // 负数在 Rust 侧清除固定覆盖，本地同步清 _pendingJitterTargetMs，
    // 避免覆盖掉下次自动档启动的记忆水位。
    final target = resolveJitterTargetMs(jitterMs);
    _pendingJitterTargetMs = jitterMs < 0 ? null : target;
    // 运行中：hb_core 在会话构造期固定水位，保持当前会话的实际目标；
    // 新档位留给下一次 start（停止时由 _teardownReceiver 切到停止态快照）。
    if (_receiver != null) return;
    _jitterTargetMs = target;
    _receiverCtrl.add(
      ReceiverSnapshot(
        running: false,
        jitterTargetMs: _jitterTargetMs,
        sources: const [],
      ),
    );
  }

  /// 编码 `startWithOutput(jitterMs: ...)` 的 FFI 参数：
  /// 固定档原样透传（15/40/85）；自动档若带有效记忆水位（>20ms），
  /// 编码为 `-clamped`（-20..-150），否则保持 `-1` 默认冷启动。
  @visibleForTesting
  static double encodeStartJitterMs(JitterTier tier, {double? autoSeedMs}) {
    if (!tier.isAuto) return tier.targetMs;
    if (autoSeedMs != null &&
        autoSeedMs.isFinite &&
        autoSeedMs > autoJitterStartMs) {
      return -autoSeedMs.clamp(autoJitterStartMs, autoJitterMaxMs).toDouble();
    }
    return tier.targetMs;
  }

  /// 跨 FFI 的抖动目标值 → 本地展示值。负数是自适应哨兵（见
  /// [JitterTier.auto]），换成起始提示值；正数夹到 Rust 侧接受的范围内。
  @visibleForTesting
  static double resolveJitterTargetMs(double jitterMs) =>
      jitterMs < 0 ? autoJitterStartMs : jitterMs.clamp(2.0, 250.0).toDouble();

  @override
  int linkScore({
    required double rttMs,
    required double jitterMs,
    required double lossPct,
  }) => gen.linkScore(rttMs: rttMs, jitterMs: jitterMs, lossPct: lossPct);

  @override
  Future<bool> defaultOutputIsBluetooth() => gen.defaultOutputIsBluetooth();

  @override
  Future<List<String>> listAudioDevices() async {
    try {
      return gen.listAudioDevices();
    } on Object catch (error) {
      // 枚举失败不该让运行页崩：UI 会只显示「默认设备」并记日志。
      debugPrint('RealBridge: listAudioDevices failed: $error');
      return const [];
    }
  }

  @override
  Future<void> switchOutputDevice(String? device) async {
    final session = _receiver;
    if (session == null) {
      throw StateError('接收端未运行，无法切换播放设备');
    }
    await session.switchOutputDevice(device: _blankToNull(device));
  }

  @override
  Future<void> switchCaptureDevice(String? device) async {
    final session = _sender;
    if (session == null) {
      throw StateError('采集端未运行，无法切换采集设备');
    }
    await session.switchCaptureDevice(device: _blankToNull(device));
  }

  /// 空串与 null 等价（都表示「默认设备」）。
  static String? _blankToNull(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  @override
  Future<void> setSourceGain(int streamId, double gainDb) async {
    try {
      await _receiver?.setSourceGain(
        streamId: streamId,
        gainDb: gainDb.clamp(minGainDb, maxGainDb),
      );
    } on Object catch (error) {
      // 拖滑杆与停止会话竞争时会话可能恰好已销毁：记日志，不抛未处理异常。
      debugPrint('RealBridge: setSourceGain failed: $error');
    }
  }

  @override
  Future<void> setSourceMute(int streamId, bool muted) async {
    try {
      await _receiver?.setSourceMute(streamId: streamId, muted: muted);
    } on Object catch (error) {
      debugPrint('RealBridge: setSourceMute failed: $error');
    }
  }

  @override
  Future<void> startSender({
    required String host,
    required String deviceName,
    String group = '',
    String password = '',
    String? captureDevice,
  }) async {
    // UI 正常不会在运行中重复启动；防御性先停（Rust stop 幂等）。
    // 代际守卫与 receiver/discovery 同款：stop/dispose 递增后，仍在 await
    // 中的旧 start 不得覆盖新会话（快速离开再进入页面的竞态）。
    final generation = ++_senderGeneration;
    await _teardownSender();
    if (_disposed || generation != _senderGeneration) return;
    _senderHost = host;
    try {
      final session = await gen.SenderSession.start(
        peer: withCtrlPort(host),
        name: deviceName,
        device: (captureDevice != null && captureDevice.trim().isNotEmpty)
            ? captureDevice
            : null,
        group: group,
        password: password,
      );
      if (_disposed || generation != _senderGeneration) {
        // stop/dispose 与 start 竞争：新会话立即关掉，不写已关闭的控制器。
        await session.stop();
        return;
      }
      _sender = session;
      _senderSub = session.snapshotStream().listen(
        (snapshot) {
          if (_disposed) return;
          final mapped = mapSenderSnapshot(snapshot, host: _senderHost);
          _lastSenderSnapshot = mapped;
          _senderCtrl.add(mapped);
        },
        onError: (Object error, StackTrace stack) {
          debugPrint('RealBridge: sender snapshot stream error: $error');
        },
        onDone: _clearSenderSub,
      );
      // Android：Dart 侧显式触发采集授权（Kotlin 轮询仍作兜底）。
      await setSenderActive(active: true);
      DiagnosticsLog.instance.add('sender start host=$host');
      _startDiagnosticsTimer();
    } on Object catch (error) {
      if (generation == _senderGeneration) {
        DiagnosticsLog.instance.add('sender start failed: $error');
        await setSenderActive(active: false);
        _senderHost = '';
        _senderCtrl.add(SenderSnapshot.idle);
      }
      // 过代际的失败不做清理：新 start 已接管 _senderHost/授权状态，
      // 旧路径在这里乱动会覆盖新会话的状态。
      rethrow;
    }
  }

  /// 每秒把发送快照 + 采集状态写进内存诊断日志（不落盘）。
  /// `dt` 由 DiagnosticsLog 自动计算：明显大于 1.2s 即整进程被冻结/限流。
  void _startDiagnosticsTimer() {
    _diagTimer?.cancel();
    _diagTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      final s = _lastSenderSnapshot;
      final cap = await captureStatus();
      final parts = <String>[
        'link=${s?.link.name ?? '-'}',
        'rtt=${s?.rttMs.toStringAsFixed(1) ?? '-'}',
        'sent=${s?.sentPackets ?? 0}',
        'lvl=${s?.levelDbfs.toStringAsFixed(1) ?? '-'}',
        if (cap.isNotEmpty) 'cap=$cap',
        if (s?.lastError != null) 'err=${s!.lastError}',
      ];
      DiagnosticsLog.instance.add(parts.join(' '));
    });
  }

  @override
  Future<void> stopSender() {
    _senderGeneration++;
    return _teardownSender();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    // 让仍在 await 中的 start 看到自己已过期（不再写流/不抢新会话）。
    _receiverGeneration++;
    _discoveryGeneration++;
    _senderGeneration++;
    // 抽象返回 void（对齐 MockBridge）；拆会话的 Future 不等待，
    // 优雅停止由 DesktopHost 退出流程先 await stopReceiver/stopSender。
    // 关闭流控制器放在 teardown 之后，避免“add after close”。
    unawaited(_disposeAsync());
  }

  Future<void> _disposeAsync() async {
    await _teardownReceiver();
    await _teardownSender();
    await _teardownDiscovery(emitEmpty: false);
    // teardown 已按需释放；这里再兜底一次，保证两把锁都回到未持有状态。
    await _releaseMulticast(discovery: false);
    await _releaseMulticast(discovery: true);
    await _receiverCtrl.close();
    await _senderCtrl.close();
    await _discoveryCtrl.close();
  }

  // —— 拆会话 ——

  /// stop 后 Rust 推送线程 ≤1 tick 才推 running=false 收尾项并退出；
  /// 这里先取消订阅再 stop，并主动补发一条停止快照，让 UI 立即回到
  /// 空态（对齐 MockBridge 的停止语义）。
  Future<void> _teardownReceiver() async {
    final session = _receiver;
    _receiver = null;
    final sub = _receiverSub;
    _receiverSub = null;
    _lastListenerReady = null;
    _lastListenerError = null;
    if (session != null) {
      AppLogs.add('rx stop');
    }
    // 先释放锁再 await：旧的 teardown 不会在新 start 持锁后才释放。
    await _releaseMulticast(discovery: false);
    await _metrics?.stop();
    _metrics = null;
    try {
      await sub?.cancel();
      if (session != null) await session.stop();
    } finally {
      // 即使 cancel/stop 报错，Dart 侧句柄也已丢弃；UI 应回到停止态。
      // 停止态展示下一次 start 的目标：运行中切档时覆盖已记入 pending，
      // 否则与刚结束的会话一致。
      _jitterTargetMs = _pendingJitterTargetMs ?? _jitterTargetMs;
      if (!_disposed) {
        _receiverCtrl.add(
          ReceiverSnapshot(
            running: false,
            jitterTargetMs: _jitterTargetMs,
            sources: const [],
          ),
        );
      }
    }
  }

  Future<void> _teardownSender() async {
    final session = _sender;
    _sender = null;
    final sub = _senderSub;
    _senderSub = null;
    _senderHost = '';
    _diagTimer?.cancel();
    _diagTimer = null;
    _lastSenderSnapshot = null;
    // 先通知 Kotlin 会话已停（停采集服务/授权状态回 IDLE），再拆 Rust 侧。
    await setSenderActive(active: false);
    if (session != null) {
      DiagnosticsLog.instance.add('sender stop');
    }
    try {
      await sub?.cancel().timeout(const Duration(seconds: 5));
      if (session != null) {
        // Rust 侧的采集/播放 join 已各有上限，这里再加一道总时限：
        // 任何平台层卡死都不允许把"停止"按钮永远留在转圈状态。
        await session.stop().timeout(const Duration(seconds: 15));
      }
    } on TimeoutException catch (error) {
      DiagnosticsLog.instance.add('sender stop timed out: $error');
    } finally {
      _senderCtrl.add(SenderSnapshot.idle);
    }
  }

  /// 拆发现会话。先取消订阅再 stop，避免停止过程中的最后一条快照推给 UI；
  /// [emitEmpty] 为 true 时向 UI 推空列表（stopDiscovery 语义）。
  Future<void> _teardownDiscovery({required bool emitEmpty}) async {
    final session = _discovery;
    _discovery = null;
    final sub = _discoverySub;
    _discoverySub = null;
    // 先释放锁再 await：旧的 teardown 不会在新 start 持锁后才释放。
    await _releaseMulticast(discovery: true);
    try {
      await sub?.cancel();
      if (session != null) await session.stop();
    } finally {
      if (emitEmpty && !_disposed) _discoveryCtrl.add(const []);
    }
  }

  /// 获取多播锁并登记代际所有者。重复获取是幂等的（底层 `_setMulticast`
  /// 的布尔状态保证只 acquire 一次），所有者更新为最新一代。
  Future<void> _acquireMulticast({
    required bool discovery,
    required int generation,
  }) async {
    if (discovery) {
      _discoveryLockOwner = generation;
    } else {
      _receiverLockOwner = generation;
    }
    await _setMulticast(discovery: discovery, enabled: true);
  }

  /// 释放多播锁。[onlyIfGeneration] 非空时只在仍是该代持有时释放，
  /// 避免旧的 start 清理时抢走新 start 的锁。
  Future<void> _releaseMulticast({
    required bool discovery,
    int? onlyIfGeneration,
  }) async {
    if (onlyIfGeneration != null) {
      final owner = discovery ? _discoveryLockOwner : _receiverLockOwner;
      if (owner != onlyIfGeneration) return;
    }
    if (discovery) {
      _discoveryLockOwner = 0;
    } else {
      _receiverLockOwner = 0;
    }
    await _setMulticast(discovery: discovery, enabled: false);
  }

  /// 多播锁的唯一入口：Dart 侧布尔状态保证每个方向只 acquire/release 一次。
  Future<void> _setMulticast({
    required bool discovery,
    required bool enabled,
  }) async {
    if (discovery) {
      if (_discoveryMulticastHeld == enabled) return;
      _discoveryMulticastHeld = enabled;
    } else {
      if (_receiverMulticastHeld == enabled) return;
      _receiverMulticastHeld = enabled;
    }
    // 先改状态再 await：并发调用不会重复 acquire（Kotlin refcount 泄漏）。
    await setMulticastLock(enabled: enabled);
  }

  void _clearReceiverSub() {
    if (_receiverSub != null) _receiverSub = null;
  }

  void _clearSenderSub() {
    if (_senderSub != null) _senderSub = null;
  }

  void _clearDiscoverySub() {
    if (_discoverySub != null) _discoverySub = null;
  }

  /// 裸主机名/IP 补控制端口；已带端口（host:port）原样透传。
  /// UI 的发现列表只给 IPv4 地址；IPv6 字面量须写成 [::1]:46000 形式。
  @visibleForTesting
  static String withCtrlPort(String host) {
    final h = host.trim();
    return h.contains(':') ? h : '$h:$_ctrlPort';
  }

  // —— gen → UI 快照映射（纯函数，供单测覆盖） ——

  /// Rust 发现项 → UI 类型（字段一一对应，端口已并入 address）。
  @visibleForTesting
  static DiscoveredHost mapDiscovered(gen.DiscoveredReceiver receiver) =>
      DiscoveredHost(
        instance: receiver.instance,
        name: receiver.name,
        host: receiver.host,
        address: receiver.address,
        stale: receiver.stale,
      );

  @visibleForTesting
  static SourceSnapshot mapSourceSnapshot(gen.SourceSnapshot s) =>
      SourceSnapshot(
        streamId: s.streamId,
        name: s.name,
        gainDb: s.gainDb,
        muted: s.muted,
        levelDbfs: s.levelDbfs,
        bufferedMs: s.bufferedMs,
        jitterMs: s.jitterMs,
        targetMs: s.targetMs,
        rttMs: s.rttMs,
        lossPct: s.lossPct,
        underruns: s.underruns,
        overruns: s.overruns,
        driftPpm: s.driftPpm,
        host: s.host,
      );

  @visibleForTesting
  static ReceiverSnapshot mapReceiverSnapshot(
    gen.ReceiverSnapshot s, {
    required double jitterTargetMs,
  }) => ReceiverSnapshot(
    running: s.running,
    listenerReady: s.listenerReady,
    listenerError: s.listenerError,
    jitterTargetMs: jitterTargetMs,
    sources: [for (final source in s.sources) mapSourceSnapshot(source)],
    maxArrivalGapMs: s.maxArrivalGapMs,
    avgArrivalGapMs: s.avgArrivalGapMs,
    maxIngressMs: s.maxIngressMs,
  );

  /// 从 Rust `diagnostics()` 输出中提取接收端绑定地址与监听状态摘要（纯函数，便于单测）。
  @visibleForTesting
  static String? extractReceiverBindSummary(String diagnosticsText) {
    for (final raw in diagnosticsText.split('\n')) {
      final trimmed = raw.trim();
      if (trimmed.startsWith('receiver:') && trimmed.contains('ctrl=')) {
        final tokens = trimmed.split(RegExp(r'\s+'));
        final kept = <String>[
          for (final t in tokens)
            if (t.startsWith('ctrl=') ||
                t.startsWith('audio=') ||
                t.startsWith('listener_ready=') ||
                t.startsWith('listener_rebinds='))
              t,
        ];
        if (kept.isNotEmpty) return kept.join(' ');
      }
    }
    return null;
  }

  /// 链路态判定（hb_bridge session/sender.rs 语义）：
  /// running=false → idle；connected → connected；
  void _logPlaybackHealthIfChanged() {
    try {
      final line = extractPlaybackHealthLine(gen.diagnostics());
      if (line == null || line == _lastPlaybackHealth) return;
      _lastPlaybackHealth = line;
      if (line != _healthyPlaybackLine) {
        AppLogs.add('rx $line');
      }
    } on Object catch (error) {
      debugPrint('RealBridge: playback health poll failed: $error');
    }
  }

  static const String _healthyPlaybackLine =
      'playback: restarts=0 rebuilding=false last_error=none';

  /// 从 Rust `diagnostics()` 输出中提取接收端播放健康度行（纯函数，便于单测）。
  @visibleForTesting
  static String? extractPlaybackHealthLine(String diagnosticsText) {
    for (final raw in diagnosticsText.split('\n')) {
      final trimmed = raw.trim();
      if (trimmed.startsWith('playback:')) return trimmed;
    }
    return null;
  }

  /// 断连但 session_id 保留（宽限续连，docs/protocol.md §1）→ reconnecting；
  /// 尚未进入会话（session_id==0）→ connecting。
  @visibleForTesting
  static SenderSnapshot mapSenderSnapshot(
    gen.SenderSnapshot s, {
    required String host,
  }) {
    final SenderLinkState link;
    if (!s.running) {
      link = SenderLinkState.idle;
    } else if (s.connected) {
      link = SenderLinkState.connected;
    } else if (s.sessionId != 0) {
      link = SenderLinkState.reconnecting;
    } else {
      link = SenderLinkState.connecting;
    }
    return SenderSnapshot(
      running: s.running,
      link: link,
      host: host,
      // api.dart 契约：未连接时 stream_id 归零（重连宽限期间也不展示旧 id）。
      streamId: s.connected ? s.sessionId : 0,
      rttMs: s.rttMs,
      sentPackets: s.sentPackets,
      levelDbfs: s.levelDbfs,
      lastError: s.lastError,
    );
  }
}

/// Rust 动态库加载/初始化失败：携带面向用户的说明与底层错误。
class BridgeInitError implements Exception {
  BridgeInitError(this.message, this.cause);

  final String message;
  final Object cause;

  @override
  String toString() => '$message\n$cause';
}
