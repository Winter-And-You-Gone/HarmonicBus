import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;

import 'api.dart';
import 'gen/api/receiver.dart' as gen;
import 'gen/api/sender.dart' as gen;
import 'gen/api/types.dart' as gen;
import 'gen/frb_generated.dart' show RustLib;

/// hb_net CTRL_PORT（docs/protocol.md §1）：接收端 TCP 控制端口。
/// Dart 侧无法引用 Rust 常量，两处须同步修改。
const int _ctrlPort = 46000;

/// RealBridge：[HarmonicBusBridge] 的 flutter_rust_bridge 实现，
/// 包装 crates/hb_bridge 的 ReceiverSession/SenderSession。
///
/// 铁律（docs/architecture.md）：音频数据不过桥——这里只搬运控制命令与
/// 1 Hz 统计快照，并把 gen 类型薄映射为 api.dart 的 UI 类型。
/// gen 快照没有抖动目标水位字段：接收端水位由 startReceiver 的档位决定，
/// 本类自行保存并在快照映射时回填。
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
      throw BridgeInitError(
        'Rust 会话层（hb_bridge.dll）加载失败。',
        error,
      );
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

  gen.ReceiverSession? _receiver;
  StreamSubscription<gen.ReceiverSnapshot>? _receiverSub;
  double _jitterTargetMs = JitterTier.wifi.targetMs;

  gen.SenderSession? _sender;
  StreamSubscription<gen.SenderSnapshot>? _senderSub;
  String _senderHost = '';

  @override
  Stream<ReceiverSnapshot> get receiverSnapshotStream => _receiverCtrl.stream;

  @override
  Stream<SenderSnapshot> get senderSnapshotStream => _senderCtrl.stream;

  @override
  Future<void> startReceiver({
    required String deviceName,
    required JitterTier jitterTier,
  }) async {
    // UI 正常不会在运行中重复启动；防御性先停（Rust stop 幂等）。
    await _teardownReceiver();
    _jitterTargetMs = jitterTier.targetMs;
    final session = await gen.ReceiverSession.start(
      name: deviceName,
      jitterMs: jitterTier.targetMs,
    );
    _receiver = session;
    // 每个会话只订阅一次：gen 的 snapshotStream 每次调用都会在 Rust 侧
    // 起一条推送线程，多页面共用经本 broadcast 控制器分发。
    _receiverSub = session.snapshotStream().listen(
      (snapshot) => _receiverCtrl.add(
        mapReceiverSnapshot(snapshot, jitterTargetMs: _jitterTargetMs),
      ),
      // gen 流的错误不进 UI 流：页面 StreamBuilder 用 snap.data! 取值，
      // 错误会直接砸出异常界面。记日志即可（错误仅序列化异常等罕见路径）。
      onError: (Object error, StackTrace stack) {
        debugPrint('RealBridge: receiver snapshot stream error: $error');
      },
      onDone: _clearReceiverSub,
    );
  }

  @override
  Future<void> stopReceiver() => _teardownReceiver();

  @override
  Future<void> setSourceGain(int streamId, double gainDb) async {
    await _receiver?.setSourceGain(
      streamId: streamId,
      gainDb: gainDb.clamp(minGainDb, maxGainDb),
    );
  }

  @override
  Future<void> setSourceMute(int streamId, bool muted) async {
    await _receiver?.setSourceMute(streamId: streamId, muted: muted);
  }

  @override
  Future<void> startSender({
    required String host,
    required String deviceName,
  }) async {
    // UI 正常不会在运行中重复启动；防御性先停（Rust stop 幂等）。
    await _teardownSender();
    _senderHost = host;
    final session = await gen.SenderSession.start(
      peer: withCtrlPort(host),
      name: deviceName,
    );
    _sender = session;
    _senderSub = session.snapshotStream().listen(
      (snapshot) =>
          _senderCtrl.add(mapSenderSnapshot(snapshot, host: _senderHost)),
      onError: (Object error, StackTrace stack) {
        debugPrint('RealBridge: sender snapshot stream error: $error');
      },
      onDone: _clearSenderSub,
    );
  }

  @override
  Future<void> stopSender() => _teardownSender();

  @override
  void dispose() {
    // 抽象返回 void（对齐 MockBridge）；拆会话的 Future 不等待，
    // 优雅停止由 DesktopHost 退出流程先 await stopReceiver/stopSender。
    unawaited(_teardownReceiver());
    unawaited(_teardownSender());
    unawaited(_receiverCtrl.close());
    unawaited(_senderCtrl.close());
  }

  // —— 拆会话 ——

  /// stop 后 Rust 推送线程 ≤1 tick 才推 running=false 收尾项并退出；
  /// 这里先取消订阅再 stop，并主动补发一条停止快照，让 UI 立即回到
  /// 空态（对齐 MockBridge 的停止语义）。
  Future<void> _teardownReceiver() async {
    await _receiverSub?.cancel();
    _receiverSub = null;
    final session = _receiver;
    _receiver = null;
    if (session == null) return;
    await session.stop();
    _receiverCtrl.add(ReceiverSnapshot(
      running: false,
      jitterTargetMs: _jitterTargetMs,
      sources: const [],
    ));
  }

  Future<void> _teardownSender() async {
    await _senderSub?.cancel();
    _senderSub = null;
    final session = _sender;
    _sender = null;
    _senderHost = '';
    if (session == null) return;
    await session.stop();
    _senderCtrl.add(SenderSnapshot.idle);
  }

  void _clearReceiverSub() {
    if (_receiverSub != null) _receiverSub = null;
  }

  void _clearSenderSub() {
    if (_senderSub != null) _senderSub = null;
  }

  /// 裸主机名/IP 补控制端口；已带端口（host:port）原样透传。
  /// UI 的发现列表只给 IPv4 地址；IPv6 字面量须写成 [::1]:46000 形式。
  @visibleForTesting
  static String withCtrlPort(String host) {
    final h = host.trim();
    return h.contains(':') ? h : '$h:$_ctrlPort';
  }

  // —— gen → UI 快照映射（纯函数，供单测覆盖） ——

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
        rttMs: s.rttMs,
        lossPct: s.lossPct,
        underruns: s.underruns,
        overruns: s.overruns,
        driftPpm: s.driftPpm,
      );

  @visibleForTesting
  static ReceiverSnapshot mapReceiverSnapshot(
    gen.ReceiverSnapshot s, {
    required double jitterTargetMs,
  }) => ReceiverSnapshot(
    running: s.running,
    jitterTargetMs: jitterTargetMs,
    sources: [for (final source in s.sources) mapSourceSnapshot(source)],
  );

  /// 链路态判定（hb_bridge session/sender.rs 语义）：
  /// running=false → idle；connected → connected；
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
