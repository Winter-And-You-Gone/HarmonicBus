/// 应用文案：中文为主，预留英文（zh/en）。
///
/// 当前为轻量查表实现；文案量级上来后再迁 flutter_localizations/arb。
enum AppLocale { zh, en }

class Strings {
  const Strings({
    required this.roleSelectTitle,
    required this.roleCapture,
    required this.roleReceive,
    required this.roleCaptureDesc,
    required this.roleReceiveDesc,
    required this.roleReceiveLocked,
    required this.settings,
    required this.mixerTitle,
    required this.startReceiver,
    required this.stopReceiver,
    required this.statusRunning,
    required this.statusStopped,
    required this.statusNotRunning,
    required this.idleNoReceiver,
    required this.idleNoReceiverHint,
    required this.waitingSources,
    required this.waitingSourcesHint,
    required this.runningSourcesFmt,
    required this.bufferTargetFmt,
    required this.latency,
    required this.loss,
    required this.buffer,
    required this.underrunsFmt,
    required this.mute,
    required this.unmute,
    required this.senderTitle,
    required this.targetHost,
    required this.hostManual,
    required this.hostManualHint,
    required this.startSending,
    required this.stopSending,
    required this.linkIdle,
    required this.linkConnecting,
    required this.linkConnected,
    required this.linkReconnecting,
    required this.rtt,
    required this.packetsSent,
    required this.level,
    required this.senderFootnote,
    required this.deviceName,
    required this.deviceNameHint,
    required this.jitterPreset,
    required this.wired,
    required this.wifi,
    required this.presetHint,
    required this.language,
    required this.autoStart,
    required this.autoStartHint,
    required this.versionFooter,
  });

  final String roleSelectTitle;
  final String roleCapture;
  final String roleReceive;
  final String roleCaptureDesc;
  final String roleReceiveDesc;

  /// 平台能力开关：安卓上接收端角色置灰时的说明（第 3 期仅开放采集端）。
  final String roleReceiveLocked;
  final String settings;
  final String mixerTitle;
  final String startReceiver;
  final String stopReceiver;
  final String statusRunning;
  final String statusStopped;
  final String statusNotRunning;

  /// 接收端未运行时的空态标题 / 提示。
  final String idleNoReceiver;
  final String idleNoReceiverHint;

  /// 运行中但尚无源时的空态标题 / 提示。
  final String waitingSources;
  final String waitingSourcesHint;

  /// '{n}' 为源数量占位。
  final String runningSourcesFmt;

  /// '{ms}' 为抖动目标水位占位。
  final String bufferTargetFmt;
  final String latency;
  final String loss;
  final String buffer;

  /// '{n}' 为 underrun 计数占位。
  final String underrunsFmt;
  final String mute;
  final String unmute;
  final String senderTitle;
  final String targetHost;
  final String hostManual;
  final String hostManualHint;
  final String startSending;
  final String stopSending;
  final String linkIdle;
  final String linkConnecting;
  final String linkConnected;
  final String linkReconnecting;
  final String rtt;
  final String packetsSent;
  final String level;
  final String senderFootnote;
  final String deviceName;
  final String deviceNameHint;
  final String jitterPreset;
  final String wired;
  final String wifi;
  final String presetHint;
  final String language;
  final String autoStart;
  final String autoStartHint;
  final String versionFooter;

  static const Strings zh = Strings(
    roleSelectTitle: '选择角色',
    roleCapture: '采集端',
    roleReceive: '接收端',
    roleCaptureDesc: '采集本机系统声音，发送给接收端混音播放',
    roleReceiveDesc: '接收多路采集端声音，混音后本机播放',
    roleReceiveLocked: '下期开放',
    settings: '设置',
    mixerTitle: '接收端 · 混音台',
    startReceiver: '启动接收',
    stopReceiver: '停止接收',
    statusRunning: '运行中',
    statusStopped: '已停止',
    statusNotRunning: '未运行',
    idleNoReceiver: '接收端未运行',
    idleNoReceiverHint: '点击右上角「启动接收」开始监听',
    waitingSources: '等待采集端接入…',
    waitingSourcesHint: '本机已通过 mDNS 广播（_harmonicbus._tcp），采集端可自动发现',
    runningSourcesFmt: '运行中 · {n} 个源',
    bufferTargetFmt: '目标水位 {ms} ms',
    latency: '延迟',
    loss: '丢包',
    buffer: '水位',
    underrunsFmt: '欠载 {n}',
    mute: '静音',
    unmute: '取消静音',
    senderTitle: '采集端 · 发送',
    targetHost: '目标主机',
    hostManual: '手动输入',
    hostManualHint: '接收端 IP，如 192.168.1.20',
    startSending: '开始发送',
    stopSending: '停止发送',
    linkIdle: '未连接',
    linkConnecting: '连接中',
    linkConnected: '已连接',
    linkReconnecting: '重连中',
    rtt: 'RTT',
    packetsSent: '已发包',
    level: '电平',
    senderFootnote: '水位 / 丢包以接收端视角统计为准（发送端无逐包 ACK，不可观测）',
    deviceName: '设备名',
    deviceNameHint: '在接收端混音台中显示的名字',
    jitterPreset: '抖动缓冲档位',
    wired: '有线',
    wifi: 'Wi-Fi',
    presetHint: '有线目标 15 ms / Wi-Fi 40 ms，随接收端启动生效',
    language: '语言 / Language',
    autoStart: '开机自启',
    autoStartHint: '暂未支持，后续版本开放',
    versionFooter: 'HarmonicBus v0.3.0-dev（当前由 MockBridge 驱动）',
  );

  static const Strings en = Strings(
    roleSelectTitle: 'Choose a role',
    roleCapture: 'Capture',
    roleReceive: 'Receive',
    roleCaptureDesc: 'Capture system audio on this device and stream it to the receiver',
    roleReceiveDesc: 'Receive multiple capture streams, mix and play them locally',
    roleReceiveLocked: 'Next release',
    settings: 'Settings',
    mixerTitle: 'Receive · Mixer',
    startReceiver: 'Start receiving',
    stopReceiver: 'Stop receiving',
    statusRunning: 'Running',
    statusStopped: 'Stopped',
    statusNotRunning: 'Not running',
    idleNoReceiver: 'Receiver is not running',
    idleNoReceiverHint: 'Tap Start receiving in the top right to begin listening',
    waitingSources: 'Waiting for capture devices…',
    waitingSourcesHint:
        'Advertising via mDNS (_harmonicbus._tcp); capture devices can find this machine automatically',
    runningSourcesFmt: 'Running · {n} sources',
    bufferTargetFmt: 'Target buffer {ms} ms',
    latency: 'Latency',
    loss: 'Loss',
    buffer: 'Buffer',
    underrunsFmt: 'Underruns {n}',
    mute: 'Mute',
    unmute: 'Unmute',
    senderTitle: 'Capture · Send',
    targetHost: 'Target host',
    hostManual: 'Enter manually',
    hostManualHint: 'Receiver IP, e.g. 192.168.1.20',
    startSending: 'Start sending',
    stopSending: 'Stop sending',
    linkIdle: 'Offline',
    linkConnecting: 'Connecting',
    linkConnected: 'Connected',
    linkReconnecting: 'Reconnecting',
    rtt: 'RTT',
    packetsSent: 'Packets sent',
    level: 'Level',
    senderFootnote: 'Buffer and loss stats reflect the receiver side (no per-packet ACK on the sender)',
    deviceName: 'Device name',
    deviceNameHint: 'Shown in the receiver mixer',
    jitterPreset: 'Jitter buffer preset',
    wired: 'Wired',
    wifi: 'Wi-Fi',
    presetHint: 'Wired targets 15 ms, Wi-Fi 40 ms; applied when the receiver starts',
    language: 'Language / 语言',
    autoStart: 'Launch at startup',
    autoStartHint: 'Not available yet; coming in a later release',
    versionFooter: 'HarmonicBus v0.3.0-dev (UI driven by MockBridge)',
  );

  static Strings of(AppLocale locale) => locale == AppLocale.zh ? zh : en;
}
