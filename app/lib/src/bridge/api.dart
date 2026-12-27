/// UI ↔ 引擎桥抽象（控制命令 + 统计快照）。
///
/// 音频数据永不过 UI 层（docs/architecture.md）：桥上只有控制命令与统计。
/// 快照字段命名对齐 crates/hb_core/src/types.rs 的 SourceStats/SenderStats
/// （snake_case → camelCase 一一对应），RealBridge 只需做薄映射。
/// 实现：MockBridge（UI 开发/测试）与 RealBridge（flutter_rust_bridge 包装
/// hb_bridge 会话层）。
library;

/// 增益范围（UI 契约）：-60 dB（视为静音）到 +12 dB 提升上限。
const double minGainDb = -60.0;
const double maxGainDb = 12.0;

/// 自适应档的本地展示提示值（ms），对齐 hb_core 的 AUTO_START_MS。
/// -1 哨兵只用于跨 FFI 传"开自适应"，任何 UI 状态都不得出现 -1：
/// 引擎给出逐源实测目标之前，界面一律显示这个起始值。
const double autoJitterStartMs = 20.0;

/// 自适应档冷启动记忆水位的上限（ms），对齐 hb_core 的 AUTO_ELASTIC_MAX_MS。
const double autoJitterMaxMs = 150.0;

/// 抖动缓冲档位（docs/protocol.md §3：wired 15ms / wifi 40ms / stable 85ms
/// 目标水位）。stable 供 Wi-Fi 链路有周期性停顿（扫描/省电）时使用。
enum JitterTier {
  /// 连续自适应：由引擎按实测网络抖动在 12–150ms 内弹性选目标水位。
  ///
  /// 负值是与 Rust 约定的“自适应”哨兵：`hb_receiver_start` / FRB `start`
  /// 看到负数就开自适应，起烋 20ms。用符号而不新增参数，
  /// 是为了三端调用点与 C ABI 都不用改签名。
  auto(-1),
  wired(15),
  wifi(40),
  stable(85);

  const JitterTier(this.targetMs);

  final double targetMs;

  /// 是否为自适应档。
  bool get isAuto => this == JitterTier.auto;
}

/// 每源快照（对应 hb_core SourceStats）。
class SourceSnapshot {
  const SourceSnapshot({
    required this.streamId,
    required this.name,
    required this.gainDb,
    required this.muted,
    required this.levelDbfs,
    required this.bufferedMs,
    required this.jitterMs,
    this.targetMs = 0,
    required this.rttMs,
    required this.lossPct,
    required this.underruns,
    required this.overruns,
    required this.driftPpm,
    this.host = '',
    this.dtxSilent = false,
  });

  /// SourceStats.stream_id（= welcome.session_id）
  final int streamId;

  /// SourceStats.name（hello 后回填的展示名）
  final String name;

  /// SourceStats.gain_db
  final double gainDb;

  /// SourceStats.muted
  final bool muted;

  /// SourceStats.level_dbfs（混音前实测电平）
  final double levelDbfs;

  /// SourceStats.buffered_ms（抖动缓冲当前水位）
  final double bufferedMs;

  /// SourceStats.jitter_ms（网络侧到达间抖动，RFC 3550 式）
  final double jitterMs;

  /// 当前生效的目标水位（ms）。自适应时它会随网络变化。
  final double targetMs;

  /// SourceStats.rtt_ms
  final double rttMs;

  /// SourceStats.loss_pct
  final double lossPct;

  /// SourceStats.underruns
  final int underruns;

  /// SourceStats.overruns
  final int overruns;

  /// SourceStats.drift_ppm（PI 控制器输出的重采样微调）
  final double driftPpm;

  /// 该源的 TCP 对端 IP（空串 = 未知）。回环判定用：本机若正要向同一 IP
  /// 推流，就是 A↔B 互推，会啸叫，必须拒绝。
  final String host;

  /// 是否处于发送端 DTX 静音省电态（1 Hz 保活）。
  final bool dtxSilent;
}

/// 接收端快照。
class ReceiverSnapshot {
  const ReceiverSnapshot({
    required this.running,
    required this.jitterTargetMs,
    required this.sources,
    this.listenerReady = true,
    this.listenerError,
    this.maxArrivalGapMs = 0,
    this.avgArrivalGapMs = 0,
    this.maxIngressMs = 0,
  });

  /// 引擎未运行时的空快照。
  // 目标水位取 wifi 档默认 40（enum 实例字段不能用于 const 表达式）。
  static const idle = ReceiverSnapshot(
    running: false,
    jitterTargetMs: 40,
    sources: [],
    listenerReady: false,
  );

  final bool running;

  /// TCP 控制面监听是否就绪；运行中变为 false 时表示监听已失效或正在重建，
  /// 界面不得继续假装绿色「运行中」。
  final bool listenerReady;

  /// 监听失效/重建中的原因（正常时为 null）。
  final String? listenerError;

  /// 当前抖动目标水位（与引擎一致，供水位徽章阈值使用）。
  final double jitterTargetMs;

  final List<SourceSnapshot> sources;

  /// 会话级逐包到达间隔（AudioRelay 式“延迟”指标）：
  /// max 量化链路断档时长（现场 0.4–0.8s 的停顿会直接显形），avg 是常态。
  final double maxArrivalGapMs;

  /// 宿主导入延迟（ms）：socket 收到 → 引擎取出处理的最长时间。
  /// 与 [maxArrivalGapMs] 一起看可区分「网络断档」与「接收线程被卡住」。
  final double maxIngressMs;
  final double avgArrivalGapMs;
}

/// 发送端链路状态。
enum SenderLinkState { idle, connecting, connected, reconnecting }

/// 发送端快照（对应 hb_core SenderStats）。
///
/// 无 jitter/loss/buffered 字段：第 2 期裁定（docs/protocol.md）——发送端无逐包
/// ACK，原理上不可观测，三项以接收端视角为准。
class SenderSnapshot {
  const SenderSnapshot({
    required this.running,
    required this.link,
    required this.host,
    required this.streamId,
    required this.rttMs,
    required this.sentPackets,
    required this.levelDbfs,
    this.lastError,
  });

  /// 引擎未运行时的空快照。
  static const idle = SenderSnapshot(
    running: false,
    link: SenderLinkState.idle,
    host: '',
    streamId: 0,
    rttMs: 0,
    sentPackets: 0,
    levelDbfs: -60,
  );

  final bool running;
  final SenderLinkState link;
  final String host;

  /// SenderStats.stream_id（未连接时为 0）
  final int streamId;

  /// SenderStats.rtt_ms
  final double rttMs;

  /// SenderStats.sent_packets
  final int sentPackets;

  /// SenderStats.level_dbfs
  final double levelDbfs;

  /// 最近一次连接问题（连接失败/断开/被拒），成功后清空；供页面提示与诊断。
  final String? lastError;
}

/// 一台被 mDNS 发现的接收端（与生成代码解耦的 UI 类型）。
///
/// [instance] 是 mDNS 实例名，接收端在线期间稳定，UI 用它作为选中标识；
/// [name] 是 TXT 记录里的展示名（缺失时回退 instance）；[address] 已带控制
/// 端口，可直接交给 [HarmonicBusBridge.startSender]。
/// 接收端设备列表里的一台**可发送**设备（2026-11-01）。
///
/// 身份就是设备名：勾选状态按名字持久化，所以设备改名后旧勾选自然失效。
class DiscoveredSender {
  const DiscoveredSender({
    required this.name,
    required this.host,
    this.stale = false,
  });

  /// 设备名（也是白名单的键）。
  final String name;

  /// 播报来源 IP。
  final String host;

  /// 很久没播报：可能已离线，界面灰显但仍在列表里。
  final bool stale;
}

/// 邀请本机连接的接收端（接收端在设备列表里点了这台设备）。
class WantedReceiver {
  const WantedReceiver({
    required this.host,
    required this.port,
    required this.address,
  });

  final String host;
  final int port;

  /// `host:port`，可直接交给 `startSender`。
  final String address;
}

class DiscoveredHost {
  const DiscoveredHost({
    required this.instance,
    required this.name,
    required this.host,
    required this.address,
    this.stale = false,
  });

  /// 稳定身份（接收端持续应答期间不变）。
  final String instance;

  /// 展示名（接收端上报的名字，缺失时为 instance）。
  final String name;

  /// 解析后的 IP（不含端口）。
  final String host;

  /// `host:port`，可直接作为发送目标。
  final String address;

  /// 连续几轮探测都没应答：可能已离线。
  ///
  /// 仍然留在列表里（单轮丢应答不代表设备走了，直接移除会让列表跳），
  /// 界面灰显提示；点连接失败时才剔除。
  final bool stale;
}

/// 桥抽象：页面只依赖本接口，不接触具体实现。
abstract class HarmonicBusBridge {
  /// 开始浏览接收端。只显示 [group] 群组内的接收端（空串 = 默认群组）。
  ///
  /// 生命周期：进入采集端页时启动、离开时 [stopDiscovery]。幂等——重复调用
  /// 会先停掉旧会话。mDNS 守护进程/浏览建立失败时抛错，UI 捕获后回退手动
  /// 输入（发现不到接收端是空列表，不是错误）。
  Future<void> startDiscovery({required String group});

  /// 停止浏览，并向 [discoveredHostsStream] 推一次空列表。
  Future<void> stopDiscovery();

  /// 当前发现的接收端全量快照；浏览期间持续重发（RealBridge 每 500 ms）。
  /// 空列表是正常状态（尚未发现任何接收端）。
  Stream<List<DiscoveredHost>> get discoveredHostsStream;

  /// 开发/排障用诊断文本：本机网卡、接收端/采集端会话视图、发现通道健康度，
  /// Android 上还会追加采集授权/通知权限/多播锁状态。设置页展示并可复制。
  Future<String> diagnostics();

  Future<void> startReceiver({
    required String deviceName,
    required JitterTier jitterTier,
    String group = '',
    String password = '',
    String? outputDevice,
    double? autoSeedMs,
  });

  Future<void> stopReceiver();

  /// 当前在网段上播报「可以发送音频」的设备（接收端设备列表）。
  ///
  /// 只有接收端会话在跑时才有数据；[stale] 为真的设备仍在列表里（灰显），
  /// 只是很久没播报了。
  Future<List<DiscoveredSender>> receiverSenders();

  /// 设置接收端的设备准入（2026-11-01）。
  ///
  /// [acceptAll] 为真 = 全部接收（所有已知与之后新出现的设备都放行）；
  /// 否则只放行 [names] 里的设备。[invite] 里列出的设备会被主动邀请连上来
  /// （单台勾选要立即生效时用；全部接收时传空，等设备自己连）。
  Future<void> setReceiverSelection({
    required bool acceptAll,
    required List<String> names,
    required List<String> invite,
  });

  /// 当前正在向本机推流的源 IP（去重）。
  ///
  /// 回环守卫用：直接向 Rust 要当前值，不靠页面订阅缓存
  /// （页面是懒构建的，采集端页没打开时也必须准确）。
  Future<List<String>> receiverSourceHosts();

  /// 开始发送端的存在播报（进入采集端页面即调用）。失败只是不能被发现，
  /// 仍可手填地址发送，所以调用方按警告处理。
  Future<void> startPresence({
    required String deviceName,
    required String group,
  });

  /// 最近邀请本机连接的接收端（接收端点了这台设备）。
  Future<List<WantedReceiver>> presenceWanted();

  /// 停止存在播报。
  Future<void> stopPresence();

  /// 一次性覆盖抖动目标水位（毫秒），在下一次 `startReceiver` 生效。
  /// 引擎在会话构造期固定水位，运行中的会话不会被热改。
  void setJitterTargetNow(double jitterMs);

  /// 用接收端视角的实测值（SourceStats）算链路质量分（0–100，越高越好；
  /// 0 = 无法判断）。
  int linkScore({
    required double rttMs,
    required double jitterMs,
    required double lossPct,
  });

  /// 当前默认播放设备是否疑似蓝牙（Windows 侧按端点友好名匹配；
  /// 其他平台恒为 false）。用于接收端延迟黄条。
  Future<bool> defaultOutputIsBluetooth();

  /// 范围 [minGainDb, maxGainDb]，实现方负责钳位。
  Future<void> setSourceGain(int streamId, double gainDb);

  Future<void> setSourceMute(int streamId, bool muted);

  /// 开始向 [host] 推流。`group`/`password` 指定要加入的群组（空串 =
  /// 默认群组 / 无口令）；接收端群组不同或口令错误时会拒绝入会，错误经
  /// 发送快照的 `lastError` 呈现。`captureDevice` 是 loopback 采集的**渲染
  /// 端点友好名**（Windows；null/空 = 默认设备），Android 上忽略。
  Future<void> startSender({
    required String host,
    required String deviceName,
    String group = '',
    String password = '',
    String? captureDevice,
  });

  /// 可选的音频设备友好名（Windows：WASAPI 渲染端点；其他平台返回空列表，
  /// 不抛错）。运行页的设备下拉框在此基础上自行补一项「默认设备」。
  Future<List<String>> listAudioDevices();

  /// **运行中**切换接收端播放设备（null = 默认设备）。
  ///
  /// 引擎、抖动缓冲、各源与整个收发会话都不重建，只是播放端重开设备
  /// （会有几十毫秒静音）。设备打不开时恢复原设备并抛错，不会让会话哑掉。
  /// 会话未运行时抛错。
  Future<void> switchOutputDevice(String? device);

  /// **运行中**切换采集端采集设备（null = 默认设备）。
  ///
  /// 发送线程、引擎、保活/重连与 UDP 会话都不重建，只是采集端重开设备。
  /// 设备打不开时恢复原设备并抛错。非 Windows（PCM 由平台供源）抛错。
  Future<void> switchCaptureDevice(String? device);

  Future<void> stopSender();

  Stream<ReceiverSnapshot> get receiverSnapshotStream;

  /// 接收端会话当前是否在跑（常开判断/避免重复启动用）。
  bool get receiverRunning;

  Stream<SenderSnapshot> get senderSnapshotStream;

  void dispose();
}
