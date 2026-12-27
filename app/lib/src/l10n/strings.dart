/// 应用文案：中文为主，预留英文（zh/en）。
///
/// 当前为轻量查表实现；文案量级上来后再迁 flutter_localizations/arb。
enum AppLocale { zh, en }

class Strings {
  const Strings({
    required this.roleCapture,
    required this.roleReceive,
    required this.settings,
    required this.mixerTitle,
    required this.startReceiver,
    required this.stopReceiver,
    required this.statusRunning,
    required this.statusStopped,
    required this.statusListenerDegraded,
    required this.receiverListenerDegradedHint,
    required this.waitingSources,
    required this.waitingSourcesHint,
    required this.bufferTargetFmt,
    required this.latency,
    required this.loss,
    required this.buffer,
    required this.underrunsFmt,
    required this.overrunsFmt,
    required this.mute,
    required this.unmute,
    required this.senderTitle,
    required this.targetHost,
    required this.discoverySearching,
    required this.discoveryEmpty,
    required this.deviceMaybeOffline,
    required this.receiverDevicesTitle,
    required this.receiverAcceptAll,
    required this.receiverNoSenders,
    required this.receiverNotSelected,
    required this.receiverNotSelectedHint,
    required this.loopbackBlocked,
    required this.discoveryUnavailable,
    required this.discoveryRetry,
    required this.hostManual,
    required this.hostManualHint,
    required this.group,
    required this.defaultGroup,
    required this.groupPassword,
    required this.groupPasswordHint,
    required this.groupNameLabel,
    required this.groupNameHint,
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
    required this.deviceSection,
    required this.defaultDevice,
    required this.inputDevice,
    required this.outputDevice,
    required this.deviceUnsupported,
    required this.wired,
    required this.wifi,
    required this.stable,
    required this.autoTier,
    required this.gapLabel,
    required this.presetHint,
    required this.runtimeSettings,
    required this.jitterTier,
    required this.jitterLockedHintFmt,
    required this.interfaceGroup,
    required this.interfaceGroupDesc,
    required this.generalGroup,
    required this.generalGroupDesc,
    required this.deviceSwitchSaved,
    required this.deviceSwitchDone,
    required this.language,
    required this.languageDesc,
    required this.languageZh,
    required this.languageEn,
    required this.theme,
    required this.themeDesc,
    required this.deviceNameDesc,
    required this.logsTitle,
    required this.logsDesc,
    required this.themeSystem,
    required this.themeLight,
    required this.themeDark,
    required this.autoStart,
    required this.autoStartHint,
    required this.autoSaveHint,
    required this.versionFooter,
    required this.connectionIssue,
    required this.silentCaptureHint,
    required this.chartWindow,
    required this.openLogs,
    required this.linkScoreFmt,
    required this.linkScoreWaiting,
    required this.bluetoothWarning,
    required this.errControlPortBusy,
    required this.errAudioPortBusy,
    required this.errNoOutputDevice,
    required this.errAudioFormat,
    required this.errSenderHost,
    required this.errCapture,
    required this.errUnsupported,
    required this.errStartFailedFmt,
    required this.errStopFailedFmt,
    required this.errorDetails,
    required this.errorDetailsTitle,
    required this.initErrorTitle,
    required this.initErrorLead,
    required this.initErrorHint,
    required this.close,
    required this.trayShow,
    required this.trayQuit,
    required this.bufferLatencyFmt,
    required this.stutterCountFmt,
    required this.dtxSilentBadge,
    required this.dtxKeepaliveHint,
    required this.autoReceiveOnLaunch,
    required this.autoReceiveOnLaunchDesc,
    required this.applyAndReconnect,
    required this.runtimeLockedHint,
    required this.batteryExemptHint,
    required this.batteryExemptAction,
    required this.outputSystemDefault,
    required this.outputBluetoothFmt,
    required this.senderStandby,
    required this.copyDiagnostics,
    required this.diagnosticsCopied,
    required this.diagnosticsTitle,
    required this.diagnosticsDesc,
    required this.captureRunningHint,
    required this.collapseSettings,
    required this.expandSettings,
    required this.autoModeLabel,
    required this.fixedModeLabel,
  });

  final String roleCapture;
  final String roleReceive;

  final String settings;
  final String mixerTitle;
  final String startReceiver;
  final String stopReceiver;
  final String statusRunning;
  final String statusStopped;
  final String statusListenerDegraded;
  final String receiverListenerDegradedHint;

  /// 运行中但尚无源时的空态标题 / 提示。
  final String waitingSources;
  final String waitingSourcesHint;

  /// '{ms}' 为抖动目标水位占位。
  final String bufferTargetFmt;
  final String latency;
  final String loss;
  final String buffer;

  /// '{n}' 为 underrun 计数占位。
  final String underrunsFmt;

  /// '{n}' 为 overrun（缓冲溢出丢包）计数占位。
  final String overrunsFmt;
  final String mute;
  final String unmute;
  final String senderTitle;
  final String targetHost;

  /// 发现列表为空且无错误时的搜索提示。
  final String discoverySearching;

  /// 搜索中列表仍为空时的补充说明。
  final String discoveryEmpty;

  /// 设备连续几轮探测没应答时的灰显提示。
  final String deviceMaybeOffline;

  /// 接收端设备列表标题。
  final String receiverDevicesTitle;

  /// 「全部接收」开关文案。
  final String receiverAcceptAll;

  /// 没发现任何可发送设备时的提示。
  final String receiverNoSenders;

  /// 发送端被接收端拒绝时的提示。
  final String receiverNotSelected;

  /// [receiverNotSelected] 的第二行：告诉用户怎么让接收端放行本设备。
  final String receiverNotSelectedHint;

  /// 回环强制拦截：本机正在收该设备音频时禁止向它推流。
  final String loopbackBlocked;

  /// mDNS 浏览启动失败（回退手动输入）。
  final String discoveryUnavailable;

  /// 重新发起发现（刷新/重试按钮）。
  final String discoveryRetry;
  final String hostManual;
  final String hostManualHint;

  /// 群组名标签（发送页与接收页）。
  final String group;

  /// 默认群组名的展示文本。
  final String defaultGroup;

  /// 群组口令标签。
  final String groupPassword;

  /// 群组口令输入提示。
  final String groupPasswordHint;

  /// 群组名输入框标签（运行页可编辑的群组名）。
  final String groupNameLabel;

  /// 群组名输入提示（空串 = 默认群组）。
  final String groupNameHint;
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

  /// 「本机」卡片标题：本机设备名 + 采集/播放设备。
  final String deviceSection;

  /// 设备下拉框首项（null 值 = 交给系统默认设备）。
  final String defaultDevice;

  /// 采集源设备下拉框标签（采集端页）。
  final String inputDevice;

  /// 播放设备下拉框标签（接收端页）。
  final String outputDevice;

  /// 非 Windows 平台无法枚举设备时的说明（安卓走系统屏幕采集）。
  final String deviceUnsupported;
  final String wired;
  final String wifi;

  /// 稳定档（85ms，Wi-Fi 有周期性停顿时用）。
  final String stable;

  /// 抖动档位的“自适应”选项。
  final String autoTier;

  /// 折线图图例：逐包到达间隔。
  final String gapLabel;
  final String presetHint;

  /// 接收端页「运行设置」卡片标题。
  final String runtimeSettings;

  /// '{ms}' 为当前会话水位；运行中禁用档位时的说明。
  /// 抖动档位行的标题。
  final String jitterTier;

  final String jitterLockedHintFmt;

  /// 设置页分组标题 + 描述（标题在卡片外）。
  final String interfaceGroup;
  final String interfaceGroupDesc;
  final String generalGroup;
  final String generalGroupDesc;

  /// 切换采集/播放设备的即时反馈。未运行时只落盘，必须明确告诉用户
  /// 「下次开始才生效」——否则看起来就像点了没反应。
  final String deviceSwitchSaved;
  final String deviceSwitchDone;

  final String language;
  final String languageDesc;
  final String languageZh;
  final String languageEn;
  final String themeDesc;
  final String deviceNameDesc;
  final String logsTitle;
  final String logsDesc;

  /// 主题模式（外观）小节标题与三个选项。
  final String theme;
  final String themeSystem;
  final String themeLight;
  final String themeDark;

  final String autoStart;
  final String autoStartHint;

  /// 设置自动持久化提示。
  final String autoSaveHint;
  final String versionFooter;

  /// 发送端连接问题提示前缀（后接 Rust 给出的原因）。
  final String connectionIssue;

  /// 运行中采集到的电平持续为数字静音时的提示（多半选错了采集设备，
  /// 例如选了虚拟声卡但系统声音没路由进去）。
  final String silentCaptureHint;

  /// 设置页诊断信息面板。

  /// 指标折线图窗口说明（最近 5 分钟）。
  final String chartWindow;

  /// 设置页打开指标日志目录。
  final String openLogs;

  /// '{q}' 为链路质量（好/中/差）。
  final String linkScoreFmt;
  final String linkScoreWaiting;

  /// 接收端默认输出为蓝牙时的延迟黄条。
  final String bluetoothWarning;

  final String errControlPortBusy;
  final String errAudioPortBusy;
  final String errNoOutputDevice;
  final String errAudioFormat;
  final String errSenderHost;
  final String errCapture;
  final String errUnsupported;

  /// '{detail}' 为底层错误首行。
  final String errStartFailedFmt;
  final String errStopFailedFmt;

  /// SnackBar 操作按钮（查看底层错误）。
  final String errorDetails;
  final String errorDetailsTitle;

  /// 原生桥加载失败界面（设置尚未载入时按持久化语言选择）。
  final String initErrorTitle;
  final String initErrorLead;
  final String initErrorHint;
  final String close;

  /// 托盘菜单。
  final String trayShow;
  final String trayQuit;

  /// 直白延迟摘要：'缓冲延迟 {ms} ms'。
  final String bufferLatencyFmt;

  /// 直白卡顿计数徽章：'卡顿 {n} 次'。
  final String stutterCountFmt;

  /// DTX 静音省电徽章与 1 Hz 保活副标题。
  final String dtxSilentBadge;
  final String dtxKeepaliveHint;

  /// 启动 App 时自动接收开关。
  final String autoReceiveOnLaunch;
  final String autoReceiveOnLaunchDesc;

  /// 运行态修改设置后一键应用并重连。
  final String applyAndReconnect;
  final String runtimeLockedHint;

  /// Android 电池优化豁免轻提示条。
  final String batteryExemptHint;
  final String batteryExemptAction;

  /// 平台真实输出设备展示文案。
  final String outputSystemDefault;
  final String outputBluetoothFmt;

  /// 已发现但尚未推流的发送端状态标签。
  final String senderStandby;

  /// 设置页复制诊断信息。
  final String copyDiagnostics;
  final String diagnosticsCopied;
  final String diagnosticsTitle;
  final String diagnosticsDesc;

  /// 非 Windows 采集设备说明。
  final String captureRunningHint;

  /// 折叠式运行设置语义提示。
  final String collapseSettings;
  final String expandSettings;
  final String autoModeLabel;
  final String fixedModeLabel;

  static const Strings zh = Strings(
    roleCapture: '采集端',
    roleReceive: '接收端',
    settings: '设置',
    mixerTitle: '接收端 · 混音台',
    startReceiver: '启动接收',
    stopReceiver: '停止接收',
    statusRunning: '运行中',
    statusStopped: '已停止',
    statusListenerDegraded: '监听异常',
    receiverListenerDegradedHint: '控制面监听已失效或正在自动重建，发送端暂时无法连接。',
    waitingSources: '等待采集端接入…',
    waitingSourcesHint:
        '本机已通过 mDNS + UDP 广播（_harmonicbus._tcp / UDP 46002）广播，采集端可自动发现',
    bufferTargetFmt: '目标水位 {ms} ms',
    latency: '延迟',
    loss: '丢包',
    buffer: '水位',
    underrunsFmt: '欠载 {n}',
    overrunsFmt: '溢出 {n}',
    mute: '静音',
    unmute: '取消静音',
    senderTitle: '采集端 · 发送',
    targetHost: '目标主机',
    discoverySearching: '正在搜索接收端…',
    discoveryEmpty: '未发现接收端，请确认接收端已启动并处于同一局域网',
    deviceMaybeOffline: '可能已离线',
    receiverDevicesTitle: '设备列表',
    receiverAcceptAll: '全部接收',
    receiverNoSenders: '暂未发现可发送的设备',
    receiverNotSelected: '接收端未接收本设备',
    receiverNotSelectedHint: '在接收端的设备列表里勾选本设备，或让接收端开启「全部接收」。',
    loopbackBlocked: '已拒绝：本机正在接收这台设备的音频，再向它发送会形成回路哮叫。这是安全限制，不能手动绕过。',
    discoveryUnavailable: '自动发现不可用，请手动输入接收端 IP',
    discoveryRetry: '重新搜索',
    hostManual: '手动输入',
    hostManualHint: '接收端 IP，如 192.168.1.20',
    group: '群组',
    defaultGroup: '默认群组',
    groupPassword: '群组口令',
    groupPasswordHint: '群组未设口令时留空',
    groupNameLabel: '群组名称',
    groupNameHint: '留空 = 默认群组',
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
    deviceSection: '本机',
    defaultDevice: '默认设备',
    inputDevice: '采集设备',
    outputDevice: '播放设备',
    deviceUnsupported: '由系统屏幕采集决定，无法选择设备',
    wired: '有线',
    wifi: 'Wi-Fi',
    stable: '稳定',
    autoTier: '自动',
    gapLabel: '间隔',
    presetHint: '自动按实测抖动在 12–150 ms 内弹性调节；有线 15 / Wi-Fi 40 / 稳定 85 为固定档，运行中不可改',
    runtimeSettings: '运行设置',
    jitterTier: '抖动档位',
    jitterLockedHintFmt: '下次启动生效；当前会话 {ms} ms',
    interfaceGroup: '界面设置',
    interfaceGroupDesc: '设置应用主题和界面文字大小。',
    generalGroup: '通用',
    generalGroupDesc: '设备名、启动行为与日志。',
    deviceSwitchSaved: '已保存，下次开始{role}时生效',
    deviceSwitchDone: '已切换设备',
    language: '界面语言',
    languageDesc: '选择应用界面显示的语言。',
    languageZh: '中文',
    languageEn: 'English',
    theme: '外观',
    themeDesc: '浅色、深色，或跟随系统设置。',
    deviceNameDesc: '其他设备在局域网里看到的名字。',
    logsTitle: '日志目录',
    logsDesc: '打开日志文件夹（软件安装目录下，只保留最近一天）。',
    themeSystem: '跟随系统',
    themeLight: '浅色',
    themeDark: '深色',
    autoStart: '开机自启',
    autoStartHint: '暂未支持，后续版本开放',
    autoSaveHint: '设置会即时保存，无需手动确认',
    versionFooter: 'HarmonicBus v1.36.2',
    connectionIssue: '连接问题',
    silentCaptureHint: '当前采集到的是静音（-120 dBFS）：本机没有声音输出到所选采集设备。若选的是虚拟声卡（FxSound / AudioRelay 等），需要先把系统声音路由进去；否则请在「采集设备」里改选正在出声的播放设备。',
    chartWindow: '最近 5 分钟',
    openLogs: '打开日志目录',
    linkScoreFmt: '链路 {v} 分',
    linkScoreWaiting: '链路 —',
    bluetoothWarning:
        '当前默认输出是蓝牙设备，无线音频会额外增加 100 ms 以上的延迟；建议接收端改用有线或 5 GHz Wi-Fi 音箱。',
    errControlPortBusy: '控制端口 46000 已被占用，请关闭占用该端口的程序后重试。',
    errAudioPortBusy: '音频端口 46001 已被占用，请关闭占用该端口的程序后重试。',
    errNoOutputDevice: '未找到可用的音频输出设备，请检查系统默认播放设备后重试。',
    errAudioFormat:
        '当前音频输出格式不受支持（需要 48 kHz 立体声 f32，或可转换的 s16 格式），请更换输出设备或系统输出格式。',
    errSenderHost: '无法解析目标主机地址，请检查 IP 是否正确（例如 192.168.1.20）。',
    errCapture: '无法采集系统声音，请检查默认播放设备是否可用。',
    errUnsupported: '当前平台不支持该操作。',
    errStartFailedFmt: '启动失败：{detail}',
    errStopFailedFmt: '停止失败：{detail}',
    errorDetails: '详情',
    errorDetailsTitle: '错误详情',
    initErrorTitle: 'HarmonicBus 启动失败',
    initErrorLead: '核心会话组件（hb_bridge 动态库）未找到或无法加载。',
    initErrorHint: '请先在仓库根目录构建 Rust 动态库，然后重新启动本程序。详见仓库 README。',
    close: '关闭',
    trayShow: '显示主窗口',
    trayQuit: '退出',
    bufferLatencyFmt: '缓冲延迟 {ms} ms',
    stutterCountFmt: '卡顿 {n} 次',
    dtxSilentBadge: '静音省电中',
    dtxKeepaliveHint: '1 Hz 保活',
    autoReceiveOnLaunch: '启动时自动接收',
    autoReceiveOnLaunchDesc: '打开应用后自动开始接收监听。',
    applyAndReconnect: '应用并重连',
    runtimeLockedHint: '运行中调整档位或群组需重连生效',
    batteryExemptHint: '未加入电池优化白名单，息屏后可能断流或卡顿',
    batteryExemptAction: '去豁免',
    outputSystemDefault: '系统默认',
    outputBluetoothFmt: '蓝牙 · {name}',
    senderStandby: '待机',
    copyDiagnostics: '复制诊断',
    diagnosticsCopied: '已复制诊断信息到剪贴板',
    diagnosticsTitle: '运行诊断',
    diagnosticsDesc: '复制本机网络与会话状态，便于排障。',
    captureRunningHint: '系统音频采集由平台自动管理',
    collapseSettings: '收起',
    expandSettings: '展开',
    autoModeLabel: '自动 {ms} ms',
    fixedModeLabel: '{tier} {ms} ms',
  );

  static const Strings en = Strings(
    roleCapture: 'Capture',
    roleReceive: 'Receive',
    settings: 'Settings',
    mixerTitle: 'Receive · Mixer',
    startReceiver: 'Start receiving',
    stopReceiver: 'Stop receiving',
    statusRunning: 'Running',
    statusStopped: 'Stopped',
    statusListenerDegraded: 'Listener issue',
    receiverListenerDegradedHint: 'Control listener is unavailable or rebuilding; senders cannot connect until it recovers.',
    waitingSources: 'Waiting for capture devices…',
    waitingSourcesHint: 'Advertising via mDNS + UDP broadcast (_harmonicbus._tcp / UDP 46002); capture devices can find this machine automatically',
    bufferTargetFmt: 'Target buffer {ms} ms',
    latency: 'Latency',
    loss: 'Loss',
    buffer: 'Buffer',
    underrunsFmt: 'Underruns {n}',
    overrunsFmt: 'Overruns {n}',
    mute: 'Mute',
    unmute: 'Unmute',
    senderTitle: 'Capture · Send',
    targetHost: 'Target host',
    discoverySearching: 'Searching for receivers…',
    discoveryEmpty: 'No receivers found. Make sure a receiver is running on the same network.',
    deviceMaybeOffline: 'Maybe offline',
    receiverDevicesTitle: 'Devices',
    receiverAcceptAll: 'Accept all',
    receiverNoSenders: 'No sendable devices found',
    receiverNotSelected: 'The receiver did not accept this device',
    receiverNotSelectedHint: 'Tick this device in the receiver device list, or enable Accept all there.',
    loopbackBlocked: 'Blocked: this device is already sending audio to you, so sending back would create a feedback loop. This is a safety limit and cannot be overridden.',
    discoveryUnavailable:
        'Auto-discovery unavailable. Enter the receiver IP manually.',
    discoveryRetry: 'Search again',
    hostManual: 'Enter manually',
    hostManualHint: 'Receiver IP, e.g. 192.168.1.20',
    group: 'Group',
    defaultGroup: 'Default group',
    groupPassword: 'Group password',
    groupPasswordHint: 'Leave empty if the group has no password',
    groupNameLabel: 'Group name',
    groupNameHint: 'Empty = default group',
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
    deviceSection: 'This device',
    defaultDevice: 'Default device',
    inputDevice: 'Capture device',
    outputDevice: 'Output device',
    deviceUnsupported:
        'The system screen capture decides the source; no device selection',
    wired: 'Wired',
    wifi: 'Wi-Fi',
    stable: 'Stable',
    autoTier: 'Auto',
    gapLabel: 'Gap',
    presetHint: 'Auto adapts elastically within 12–150 ms; Wired 15 / Wi-Fi 40 / Stable 85 are fixed tiers, locked while running',
    runtimeSettings: 'Runtime settings',
    jitterTier: 'Jitter tier',
    jitterLockedHintFmt: 'Applies on next start; current session {ms} ms',
    interfaceGroup: 'Interface',
    interfaceGroupDesc: 'Theme and text size for the app interface.',
    generalGroup: 'General',
    generalGroupDesc: 'Device name, startup behaviour and logs.',
    deviceSwitchSaved: 'Saved; applies the next time you start {role}',
    deviceSwitchDone: 'Device switched',
    language: 'Language',
    languageDesc: 'Choose the language used by the app UI.',
    languageZh: '中文',
    languageEn: 'English',
    theme: 'Appearance',
    themeDesc: 'Light, dark, or follow the system setting.',
    deviceNameDesc: 'The name other devices see on your network.',
    logsTitle: 'Log folder',
    logsDesc:
        'Open the log folder (inside the app folder; keeps the last 24 hours).',
    themeSystem: 'System',
    themeLight: 'Light',
    themeDark: 'Dark',
    autoStart: 'Launch at startup',
    autoStartHint: 'Not available yet; coming in a later release',
    autoSaveHint: 'Settings are saved as soon as you change them',
    versionFooter: 'HarmonicBus v1.36.2',
    connectionIssue: 'Connection problem',
    silentCaptureHint: 'Capturing digital silence (-120 dBFS): nothing on this PC is playing into the selected capture device. Virtual endpoints (FxSound / AudioRelay) need system audio routed into them first; otherwise pick the playback device that is actually producing sound.',
    chartWindow: 'Last 5 min',
    openLogs: 'Open log folder',
    linkScoreFmt: 'Link {v}/100',
    linkScoreWaiting: 'Link —',
    bluetoothWarning: 'The default output is a Bluetooth device; wireless audio adds 100 ms or more of latency. Prefer wired or 5 GHz Wi-Fi speakers on the receiver.',
    errControlPortBusy: 'Control port 46000 is already in use. Close the program using it and try again.',
    errAudioPortBusy: 'Audio port 46001 is already in use. Close the program using it and try again.',
    errNoOutputDevice: 'No usable audio output device was found. Check the system default playback device and try again.',
    errAudioFormat: 'The current audio output format is not supported (48 kHz stereo f32, or a convertible s16 format is required). Change the output device or the system output format.',
    errSenderHost: 'Could not resolve the target host. Check the IP address (for example 192.168.1.20).',
    errCapture: 'Could not capture system audio. Check that the default playback device is available.',
    errUnsupported: 'This operation is not supported on the current platform.',
    errStartFailedFmt: 'Failed to start: {detail}',
    errStopFailedFmt: 'Failed to stop: {detail}',
    errorDetails: 'Details',
    errorDetailsTitle: 'Error details',
    initErrorTitle: 'HarmonicBus failed to start',
    initErrorLead: 'The core session library (the hb_bridge native library) is missing or failed to load.',
    initErrorHint: 'Build the Rust library from the repository root first, then restart the app. See the README for details.',
    close: 'Close',
    trayShow: 'Show main window',
    trayQuit: 'Quit',
    bufferLatencyFmt: 'Buffer latency {ms} ms',
    stutterCountFmt: 'Stutters {n}',
    dtxSilentBadge: 'Silent power-save',
    dtxKeepaliveHint: '1 Hz keepalive',
    autoReceiveOnLaunch: 'Auto-receive on launch',
    autoReceiveOnLaunchDesc:
        'Start listening automatically when the app opens.',
    applyAndReconnect: 'Apply & reconnect',
    runtimeLockedHint: 'Reconnect to apply tier or group changes',
    batteryExemptHint:
        'Battery optimization is active; background audio may stutter',
    batteryExemptAction: 'Allow',
    outputSystemDefault: 'System default',
    outputBluetoothFmt: 'Bluetooth · {name}',
    senderStandby: 'Standby',
    copyDiagnostics: 'Copy diagnostics',
    diagnosticsCopied: 'Diagnostics copied to clipboard',
    diagnosticsTitle: 'Diagnostics',
    diagnosticsDesc:
        'Copy local network and session state for troubleshooting.',
    captureRunningHint: 'System audio capture is managed by the platform',
    collapseSettings: 'Collapse',
    expandSettings: 'Expand',
    autoModeLabel: 'Auto {ms} ms',
    fixedModeLabel: '{tier} {ms} ms',
  );

  static Strings of(AppLocale locale) => locale == AppLocale.zh ? zh : en;
}
