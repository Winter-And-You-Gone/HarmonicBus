import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../bridge/platform_channel.dart';
import '../diagnostics/app_logs.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';
import '../util/format.dart';
import '../util/start_error.dart';
import '../widgets/diagnostics_log_card.dart';
import '../widgets/hb_card.dart';
import '../widgets/hb_dropdown.dart';
import '../widgets/hb_field.dart';
import '../widgets/hb_settings_row.dart';
import '../widgets/level_bar.dart';
import '../widgets/status_badge.dart';

/// 手动输入目标主机的文本框（测试与 UI 定位用）。
const manualHostFieldKey = Key('sender.manualHost');

/// 群组口令文本框。
const groupPasswordFieldKey = Key('sender.groupPassword');

/// 群组名文本框。
const groupNameFieldKey = Key('sender.groupName');

/// 本机设备名文本框（与设置页共用同一个持久化值）。
const deviceNameFieldKey = Key('sender.deviceName');

/// 采集设备下拉框（仅 Windows 有枚举入口）。
const captureDeviceFieldKey = Key('sender.captureDevice');

/// 「当前采集到的是静音」提示条（选错采集设备时的可见反馈）。
const silentCaptureHintKey = Key('sender.silentCaptureHint');

/// 采集端发送页：本机设备/采集设备、群组、目标主机、连接状态、RTT / 已发包 / 电平。
class SenderPage extends StatefulWidget {
  const SenderPage({super.key});

  static const routeName = '/sender';

  @override
  State<SenderPage> createState() => _SenderPageState();
}

class _SenderPageState extends State<SenderPage> {
  late final HarmonicBusBridge _bridge;
  late final SettingsController _settings;
  StreamSubscription<List<DiscoveredHost>>? _discoverySub;

  /// Android 采集状态（授权状态机 + AudioRecord 帧数），1s 轮询显示。
  Timer? _captureTimer;

  /// 已经因为邀请自动连过一次的目标，避免重复触发。
  String? _autoConnectedTo;

  /// 本页发起的发送是否在跑：邀请轮询据此避开"正在发送"的情形。
  bool _sending = false;

  String _captureStatus = '';

  final _manualCtrl = TextEditingController();

  /// 群组名（空 = 默认群组）。与设置共享同一个持久化值。
  final _groupCtrl = TextEditingController();

  /// 手动输入的口令（群组口令；空 = 无）。与设置页共享同一个持久化值，
  /// 这里只是页面内联编辑入口。
  final _passwordCtrl = TextEditingController();

  /// 本机设备名（与设置页同一个持久化值，双入口双向同步）。
  final _deviceNameCtrl = TextEditingController();

  /// 可选的采集源设备（Windows WASAPI 渲染端点）；枚举失败/非 Windows 为空。
  List<String> _audioDevices = const [];
  bool _audioDevicesLoaded = false;

  /// 最近一帧发送快照是否处于运行态（切换设备只在运行中有意义）。
  bool _senderRunning = false;

  /// 运行中连续读到数字静音的秒数（快照 1 Hz）。达到阈值才提示，避免
  /// 用户只是暂停播放就弹警告；在 builder 里累加（同 [_senderRunning]，
  /// 那里不能 setState）。
  int _silentTicks = 0;

  /// 连续静音多少秒开始提示。
  static const int _silentTicksToHint = 5;

  /// 判定为"数字静音"的电平阈值（dBFS）：低于它基本可确定采集到的是零样本。
  static const double _silentDbfs = -90;

  /// 正在重开采集设备：切换期间禁用下拉框，防止连点重复重开。
  bool _switchingDevice = false;

  /// 采集设备变更：先落持久化，运行中再让会话热切换（发送链路不重建）。
  /// 失败时回滚选择并提示，避免"选了但没生效"。
  Future<void> _onCaptureDeviceChanged(String? device) async {
    final bridge = context.read<HarmonicBusBridge>();
    final s = _settings.strings;
    final previous = _settings.captureDevice;
    _settings.setCaptureDevice(device);
    // 未运行：只落盘，下次开始发送才生效。**必须给出明确反馈**——否则用户
    // 选完既听不出变化、界面也只是标签换了个字，会以为"点了没生效"。
    if (!_senderRunning) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              s.deviceSwitchSaved.replaceFirst('{role}', s.roleCapture),
            ),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
      return;
    }
    setState(() => _switchingDevice = true);
    try {
      await bridge.switchCaptureDevice(device);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(s.deviceSwitchDone),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
    } on Object catch (error) {
      if (!mounted) return;
      _settings.setCaptureDevice(previous);
      showBridgeError(context, s, error, receiver: false, stopping: false);
    } finally {
      if (mounted) setState(() => _switchingDevice = false);
    }
  }

  /// 当前发现列表（全量快照）。
  List<DiscoveredHost> _hosts = const [];

  /// 选中的 mDNS instance；null = 手动输入。
  String? _selectedInstance;

  /// 用户显式点了「手动输入」：抑制后续发现快照的首次自动选中，
  /// 否则 RealBridge 每 500 ms 的快照会把手动选择抢回去。
  bool _manualSelected = false;

  /// 选中项从列表中消失的起始时刻（去抖用）。见 [_selectionLossGrace]。
  DateTime? _selectionMissingSince;

  /// 选中项持续缺失多久才回退手动。群组模式下发现只有广播通道，单轮探测
  /// 漏应答属常态；比 Rust 侧 5s TTL 再宽一点，避免两层边界互相放大。
  static const _selectionLossGrace = Duration(seconds: 8);

  bool _discoveryError = false;
  bool _discoveryBusy = false;

  /// 刷新过程中 stopDiscovery 会推一次空列表；此时不要把它当成“选中项
  /// 下线”而回退手动，否则刷新后还得重新点一次目标。
  bool _restartingDiscovery = false;
  bool _busy = false;

  /// 最近一次启动浏览时用的群组；设置页改了群组时据此重新浏览。
  String _browsedGroup = '';

  @override
  void initState() {
    super.initState();
    _bridge = context.read<HarmonicBusBridge>();
    _settings = context.read<SettingsController>();
    _groupCtrl.text = _settings.groupName;
    _passwordCtrl.text = _settings.groupPassword;
    _deviceNameCtrl.text = _settings.deviceName;
    // 群组变化（接收端页编辑/持久化恢复）需要重新浏览：不同群组的接收端互不可见。
    _settings.addListener(_onSettingsChanged);
    // 先订阅再启动：MockBridge/RealBridge 都会立即推一次当前列表。
    _discoverySub = _bridge.discoveredHostsStream.listen(_onHosts);
    _browsedGroup = _settings.effectiveGroupName;
    unawaited(_startDiscovery());
    // 存在播报（2026-11-01）：让接收端的设备列表能看见本机，并接收它的邀请。
    unawaited(_startPresence());
    // 邀请轮询挂在已有的发现流节奏上（见 _onHosts），不另开定时器：
    // 额外 Timer 会在 widget 测试结束时留下 pending 定时器而报错。
    // 设备枚举只在 Windows 有意义：安卓采集源由系统屏幕采集决定。
    if (Platform.isWindows) unawaited(_loadAudioDevices());
    // Android：采集授权/帧数状态轮询（"已连接但没声音"时直接看这里）。
    if (Platform.isAndroid) {
      _captureTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
        final status = await captureStatus();
        if (mounted && status.isNotEmpty) {
          setState(() => _captureStatus = status);
        }
      });
    }
  }

  @override
  void dispose() {
    _settings.removeListener(_onSettingsChanged);
    _captureTimer?.cancel();
    _captureTimer = null;
    _discoverySub?.cancel();
    unawaited(_bridge.stopPresence());
    _discoverySub = null;
    // 页面离开即停止浏览；异步清理不阻塞 widget 销毁。
    unawaited(_bridge.stopDiscovery());
    _manualCtrl.dispose();
    _groupCtrl.dispose();
    _passwordCtrl.dispose();
    _deviceNameCtrl.dispose();
    super.dispose();
  }

  /// 群组/口令/设备名被外部改动（另一页面或持久化恢复）：回填输入框；群组
  /// 变了还要重新浏览——已发现的列表属于旧群组。
  void _onSettingsChanged() {
    if (!mounted) return;
    if (_groupCtrl.text != _settings.groupName) {
      _groupCtrl.text = _settings.groupName;
    }
    if (_passwordCtrl.text != _settings.groupPassword) {
      _passwordCtrl.text = _settings.groupPassword;
    }
    if (_deviceNameCtrl.text != _settings.deviceName) {
      _deviceNameCtrl.text = _settings.deviceName;
    }
    final group = _settings.effectiveGroupName;
    if (group == _browsedGroup) return;
    _browsedGroup = group;
    unawaited(_restartDiscovery());
  }

  /// 枚举可选音频设备；失败降级为「只有默认设备」，不影响采集。
  Future<void> _loadAudioDevices() async {
    try {
      final devices = await _bridge.listAudioDevices();
      if (!mounted) return;
      setState(() {
        _audioDevices = List<String>.unmodifiable(devices);
        _audioDevicesLoaded = true;
      });
      _settings.reconcileCaptureDevice(_audioDevices);
    } on Object catch (error) {
      debugPrint('SenderPage: listAudioDevices failed: $error');
      if (!mounted) return;
      setState(() => _audioDevicesLoaded = true);
    }
  }

  /// 开始存在播报（接收端的设备列表靠它看见本机）。
  ///
  /// 失败只记日志：发现不到接收端时用户仍可手填地址发送，不该弹窗打断。
  Future<void> _startPresence() async {
    try {
      await _bridge.startPresence(
        deviceName: _settings.effectiveDeviceName,
        group: _settings.effectiveGroupName,
      );
    } on Object catch (error) {
      debugPrint('SenderPage: startPresence failed: $error');
    }
  }

  /// 轮询"接收端点了本机"的邀请，空闲时自动连上去。
  ///
  /// 只在**没有在发送**且**用户没手动选中别的目标**时自动连——否则会和用户
  /// 的选择打架。已经为某个地址自动连过就不再重复（`_autoConnectedTo`）。
  Future<void> _pollWanted() async {
    if (!mounted) return;
    if (_sending || _busy) return;
    if (_manualSelected) return; // 用户明确在手填，尊重它
    List<WantedReceiver> wanted;
    try {
      wanted = await _bridge.presenceWanted();
    } on Object {
      return;
    }
    if (!mounted || wanted.isEmpty) return;
    final target = wanted.last.address;
    if (_autoConnectedTo == target) return;
    // 回环拦截在 _startSendingTo 里统一做（自动/手动同一条路），这里不重复。
    _autoConnectedTo = target;
    await _startSendingTo(target);
  }

  /// 回环强制拦截：目标 IP 是否正在向本机推流。
  ///
  /// A 收 B、同时 B 也收 A 时，A 的「系统声音采集」采的是扬声器回环（不是
  /// 麦克风、没有回声消除），会把 B 的声音连同自己的再采回来发出去，形成
  /// 正反馈啸叫。所以只要本机正在收某个 IP 的音频，就**禁止**向该 IP 推流
  /// ——手动选择也不放行（安全约束，不是提示）。
  ///
  /// 源 IP 来自 `SourceSnapshot.host`（2026-11-01 为此新增的 FFI 字段）。
  Future<bool> _loopbackBlocked(String address) async {
    final peerHost = address.split(':').first;
    if (peerHost.isEmpty) return false;
    // 主动向 Rust 要当前值：不能靠页面订阅缓存 —— 页面是懒构建的，
    // 用户直接进采集端页时守卫也必须准确。
    List<String> hosts;
    try {
      hosts = await _bridge.receiverSourceHosts();
    } on Object catch (error) {
      AppLogs.add('loopback guard: source query failed: $error');
      return false;
    }
    if (hosts.isNotEmpty) {
      AppLogs.add('loopback guard: receiver sources = ${hosts.join(',')}');
    }
    return hosts.contains(peerHost);
  }

  /// 告诉用户为什么被拦下：这不是网络故障，继续试也没用。
  void _showLoopbackBlocked([String address = '']) {
    if (!mounted) return;
    final s = _settings.strings;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(s.loopbackBlocked),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 6),
      ),
    );
    AppLogs.add(
      'loopback blocked: refuse to send to $address (already receiving it)',
    );
  }

  /// 用邀请给的地址直接开始发送（不经过选设备）。
  Future<void> _startSendingTo(String address) async {
    final s = _settings.strings;
    if (await _loopbackBlocked(address)) {
      _autoConnectedTo = address;
      _showLoopbackBlocked(address);
      return;
    }
    setState(() => _busy = true);
    try {
      await _bridge.startSender(
        host: address,
        deviceName: _settings.effectiveDeviceName,
        group: _settings.effectiveGroupName,
        password: _passwordCtrl.text,
        captureDevice: _settings.captureDevice,
      );
    } on Object catch (error) {
      if (!mounted) return;
      // 被接收端拒收（not-selected）时 showBridgeError 会给出可操作的原因。
      _autoConnectedTo = null;
      showBridgeError(context, s, error, receiver: false, stopping: false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startDiscovery() async {
    try {
      await _bridge.startDiscovery(group: _settings.effectiveGroupName);
    } on Object catch (error) {
      debugPrint('SenderPage: startDiscovery failed: $error');
      if (!mounted) return;
      setState(() => _discoveryError = true);
    }
  }

  /// 重试/刷新：stop + start 重新浏览。
  Future<void> _restartDiscovery() async {
    if (_discoveryBusy) return;
    setState(() {
      _discoveryBusy = true;
      _discoveryError = false;
      _restartingDiscovery = true;
    });
    try {
      await _bridge.stopDiscovery();
      await _bridge.startDiscovery(group: _settings.effectiveGroupName);
    } on Object catch (error) {
      debugPrint('SenderPage: restart discovery failed: $error');
      if (mounted) {
        setState(() {
          _discoveryError = true;
          // 刷新失败且没有可用列表：回到手动输入，避免出现“无选中项”死态。
          if (_hosts.isEmpty) {
            _selectedInstance = null;
            _manualSelected = true;
          }
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _discoveryBusy = false;
          _restartingDiscovery = false;
        });
      }
    }
  }

  void _onHosts(List<DiscoveredHost> hosts) {
    if (!mounted) return;
    // 顺带看一眼有没有接收端在邀请本机（复用发现流的 500ms 节奏，
    // 不额外开定时器）。
    unawaited(_pollWanted());
    // 只在"空↔非空"翻转时记一行：这正是"设备列表闪烁"的现场证据，
    // 平时不刷屏（日志只保留一天）。instance 前缀区分通道来源：
    // `bcast-<ip>` = UDP 广播/单播发现，其它 = mDNS。
    if (hosts.isEmpty != _hosts.isEmpty) {
      AppLogs.add(
        'discovery ${hosts.isEmpty ? 'LIST EMPTY' : 'LIST OK'} '
        'count=${hosts.length} group=${_settings.effectiveGroupName.isEmpty ? '<default>' : _settings.effectiveGroupName} '
        'sources=${hosts.map((h) => h.instance.startsWith('bcast-') ? 'bcast' : 'mdns').toSet().join(',')}',
      );
    }
    setState(() {
      _hosts = hosts;
      // 刷新时 stop 推的空列表不是“接收端下线”，保留当前选择等新列表。
      if (_restartingDiscovery && hosts.isEmpty) return;
      final selected = _selectedInstance;
      if (selected != null) {
        if (hosts.any((h) => h.instance == selected)) {
          _selectionMissingSince = null; // 又出现了：撤销倒计时
        } else {
          // 群组模式下 mDNS 常被 AP 过滤、只剩广播通道，单轮探测漏一个应答
          // 就会让列表短暂缺项。旧实现在缺失的瞬间就回退手动，于是选中态
          // 每秒被清空、按钮永远点不了。这里去抖：持续缺失超过宽限才回退。
          final since = _selectionMissingSince ??= DateTime.now();
          if (DateTime.now().difference(since) >= _selectionLossGrace &&
              hosts.isNotEmpty) {
            // a) 接收端确实下线：回退手动，且不自动改选其他接收端
            //    （避免声音被悄悄发到另一台机器）。
            _selectedInstance = null;
            _manualSelected = true;
            _selectionMissingSince = null;
          }
        }
      }
      // b) 首次发现结果自动选第一项，提升首次使用体验；用户已手动选择或
      //    已输入文本时不打扰。
      if (_selectedInstance == null &&
          !_manualSelected &&
          _manualCtrl.text.trim().isEmpty &&
          hosts.isNotEmpty) {
        _selectedInstance = hosts.first.instance;
        _selectionMissingSince = null;
      }
    });
  }

  void _selectHost(String instance) {
    setState(() {
      _selectedInstance = instance;
      _manualSelected = false;
    });
  }

  void _selectManual() {
    // c) 手动输入：null = 手动。
    setState(() {
      _selectedInstance = null;
      _manualSelected = true;
    });
  }

  String? get _chosenHost {
    final instance = _selectedInstance;
    if (instance == null) {
      final text = _manualCtrl.text.trim();
      return text.isEmpty ? null : text;
    }
    for (final host in _hosts) {
      if (host.instance == instance) return host.address;
    }
    return null;
  }

  Future<void> _toggle({required bool running}) async {
    if (_busy) return;
    final settings = context.read<SettingsController>();
    final s = settings.strings;
    final host = _chosenHost;
    if (!running && host == null) return;
    // 回环强制拦截：本机正在收这个 IP 的音频时，不允许向它推流（会啸叫）。
    // 手动选择同样拦截——这是安全约束，不是可选项。
    if (!running && await _loopbackBlocked(host!)) {
      _showLoopbackBlocked(host);
      return;
    }
    setState(() => _busy = true);
    try {
      if (running) {
        await _bridge.stopSender();
        _sending = false;
      } else {
        await _bridge.startSender(
          host: host!,
          deviceName: settings.effectiveDeviceName,
          group: settings.effectiveGroupName,
          password: _passwordCtrl.text,
          captureDevice: settings.captureDevice,
        );
        _sending = true;
        // 手动选了目标：清掉"因邀请自动连"的记忆，换目标时才允许再自动连。
        _autoConnectedTo = null;
      }
    } on Object catch (error) {
      if (!mounted) return;
      showBridgeError(context, s, error, receiver: false, stopping: running);
      // 连不上且这台设备本来就被标成"可能已离线"：直接把它从列表剔除，
      // 免得灰显的行一直挂着、用户反复点同一个已离线的设备。
      if (!running) {
        final instance = _selectedInstance;
        if (instance != null &&
            _hosts.any((h) => h.instance == instance && h.stale)) {
          setState(() {
            _hosts = _hosts.where((h) => h.instance != instance).toList();
            _selectedInstance = null;
          });
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    // 外壳（ShellPage）提供 Scaffold 与页面标题，这里只渲染内容。
    return StreamBuilder<SenderSnapshot>(
      stream: _bridge.senderSnapshotStream,
      initialData: SenderSnapshot.idle,
      builder: (context, snap) {
        final ss = snap.data!;
        final running = ss.running;
        // 供设备切换判断运行态（builder 里不能直接 setState）。
        _senderRunning = running;
        // 连续静音计数：采集设备选错（虚拟声卡没声音进来）时链路一切正常，
        // 只有电平恒为 -120 dBFS——不给提示用户只能看到"连接着但没声音"。
        _silentTicks = running && ss.levelDbfs <= _silentDbfs
            ? _silentTicks + 1
            : 0;
        final showSilentHint = _silentTicks >= _silentTicksToHint;
        // 运行中永远可按（走停止分支）；未运行时须已选定目标主机。
        final canPress = !_busy && (running || _chosenHost != null);
        return ListView(
          padding: const EdgeInsets.fromLTRB(
            Dimens.lg,
            Dimens.lg,
            Dimens.lg,
            Dimens.lg,
          ),
          children: [
            Row(
              children: [
                StatusBadge(
                  label: linkStateLabel(s, ss.link),
                  tone: _linkTone(ss.link),
                ),
                const Spacer(),
                FilledButton.icon(
                  onPressed: canPress ? () => _toggle(running: running) : null,
                  icon: _busy
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: c.onBrand,
                          ),
                        )
                      : Icon(
                          running
                              ? Icons.stop_outlined
                              : Icons.play_arrow_outlined,
                          size: 16,
                        ),
                  label: Text(running ? s.stopSending : s.startSending),
                ),
              ],
            ),
            if (running &&
                ss.link != SenderLinkState.connected &&
                ss.lastError != null)
              Padding(
                padding: const EdgeInsets.only(top: Dimens.sm),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 16,
                      color: c.destructive,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${s.connectionIssue}：${ss.lastError}',
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: c.destructive),
                      ),
                    ),
                  ],
                ),
              ),
            if (showSilentHint)
              Padding(
                key: silentCaptureHintKey,
                padding: const EdgeInsets.only(top: Dimens.sm),
                child: HbNotice(
                  tone: c.warn,
                  icon: Icons.volume_off_outlined,
                  message: s.silentCaptureHint,
                ),
              ),
            if (running && Platform.isAndroid && _captureStatus.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: Dimens.xs),
                child: Text(
                  '${s.captureState}：$_captureStatus',
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: c.textTertiary),
                ),
              ),
            const SizedBox(height: Dimens.md),
            // 本机：设备名（接收端混音台展示名）+ 采集源设备。运行中禁用
            // ——名字随会话握手已发出，采集设备在会话构造期固定。
            //
            // 版式与设置页一致（ZCode SettingsRow）：标题在左、控件在右，
            // 一项一行。设备名较长，用 wide 变体 280（ZCode 的 192 会截断）。
            HbSettingsGroup(
              title: s.deviceSection,
              children: [
                HbSettingsRow(
                  isFirst: true,
                  title: s.deviceName,
                  controlWidth: TokSettings.controlWidthWide,
                  control: HbTextField(
                    fieldKey: deviceNameFieldKey,
                    controller: _deviceNameCtrl,
                    enabled: !running,
                    hint: s.deviceNameHint,
                    onChanged: (v) => settings.deviceName = v,
                  ),
                ),
                if (Platform.isWindows)
                  HbSettingsRow(
                    title: s.inputDevice,
                    controlWidth: TokSettings.controlWidthWide,
                    control: AudioDeviceDropdown(
                      fieldKey: captureDeviceFieldKey,
                      defaultLabel: s.defaultDevice,
                      devices: _audioDevices,
                      value: settings.captureDevice,
                      // 运行中也可切换：只重开采集 worker，发送
                      // 线程与网络会话继续跑。
                      enabled: _audioDevicesLoaded && !_switchingDevice,
                      onChanged: _onCaptureDeviceChanged,
                    ),
                  )
                else
                  HbSettingsRow(
                    title: s.inputDevice,
                    controlWidth: TokSettings.controlWidthWide,
                  ),
              ],
            ),
            const SizedBox(height: Dimens.md),
            // 群组：只有同群组的接收端可见/可入会；运行中禁用（已建立的
            // 会话不会因改名迁移到别的群组）。版式同「本机」。
            // 群组描述放在**分组标题下面**（卡片外），与鸿蒙端一致。
            // 之前它挂在「群组名称」行的 description 上，两端位置不同。
            HbSettingsGroup(
              title: s.group,
              description: s.groupHint,
              children: [
                HbSettingsRow(
                  isFirst: true,
                  title: s.groupNameLabel,
                  controlWidth: TokSettings.controlWidthWide,
                  control: HbTextField(
                    fieldKey: groupNameFieldKey,
                    controller: _groupCtrl,
                    enabled: !running,
                    hint: s.groupNameHint,
                    onChanged: (v) => settings.groupName = v,
                  ),
                ),
                HbSettingsRow(
                  title: s.groupPassword,
                  controlWidth: TokSettings.controlWidthWide,
                  control: HbTextField(
                    fieldKey: groupPasswordFieldKey,
                    controller: _passwordCtrl,
                    enabled: !running,
                    obscureText: true,
                    hint: s.groupPasswordHint,
                    onChanged: settings.setGroupPassword,
                  ),
                ),
              ],
            ),
            const SizedBox(height: Dimens.md),
            // 分组标题/描述在卡片外（ZCode 观感）。刷新按钮跟着标题走。
            Row(
              children: [
                Expanded(
                  child: Text(
                    s.targetHost,
                    style: TextStyle(
                      fontSize: TokText.headlineMedium,
                      fontWeight: AppTheme.weightStrong,
                      fontFamily: AppTheme.fontFamilyStrong,
                      color: c.foreground,
                      height: 1.2,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: running || _discoveryBusy
                      ? null
                      : _restartDiscovery,
                  tooltip: s.discoveryRetry,
                  icon: const Icon(Icons.refresh_outlined, size: 16),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                s.discoveredHosts,
                style: TextStyle(
                  fontSize: TokText.bodyMedium,
                  height: 24 / TokText.bodyMedium,
                  color: c.foregroundSubtle,
                ),
              ),
            ),
            const SizedBox(height: 16),
            HbCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_discoveryError)
                    Padding(
                      padding: const EdgeInsets.only(bottom: Dimens.sm),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              s.discoveryUnavailable,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: c.destructive),
                            ),
                          ),
                          TextButton(
                            onPressed: running || _discoveryBusy
                                ? null
                                : _restartDiscovery,
                            child: Text(s.discoveryRetry),
                          ),
                        ],
                      ),
                    )
                  else if (_hosts.isEmpty) ...[
                    Padding(
                      padding: const EdgeInsets.only(bottom: Dimens.xs),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: Dimens.sm),
                          Expanded(
                            child: Text(
                              s.discoverySearching,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: c.textTertiary),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: Dimens.sm),
                      child: Text(
                        s.discoveryEmpty,
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: c.textTertiary),
                      ),
                    ),
                  ] else
                    for (final host in _hosts)
                      _HostTile(
                        title: host.name,
                        subtitle: host.address,
                        // 丢了几轮应答：灰显提示，但不从列表移除——
                        // 直接移除会让列表跳（现场报告的核心问题）。
                        stale: host.stale,
                        staleLabel: s.deviceMaybeOffline,
                        selected: _selectedInstance == host.instance,
                        enabled: !running,
                        onTap: () => _selectHost(host.instance),
                      ),
                  _HostTile(
                    title: s.hostManual,
                    selected: _selectedInstance == null,
                    enabled: !running,
                    onTap: _selectManual,
                    // 输入框和「手动输入」同行（用户要求），
                    // 且不给 label——避免标题嵌进描边缺口里。
                    trailing: _selectedInstance == null
                        ? HbTextField(
                            fieldKey: manualHostFieldKey,
                            controller: _manualCtrl,
                            enabled: !running,
                            keyboardType: TextInputType.url,
                            hint: s.hostManualHint,
                            onChanged: (_) => setState(() {}),
                          )
                        : null,
                  ),
                ],
              ),
            ),
            const SizedBox(height: Dimens.md),
            HbCard(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _StatTile(
                    label: s.rtt,
                    value: running && ss.link == SenderLinkState.connected
                        ? fmtMs(ss.rttMs)
                        : '—',
                  ),
                  _StatTile(
                    label: s.packetsSent,
                    value: running ? '${ss.sentPackets}' : '—',
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s.level,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: c.textTertiary),
                        ),
                        const SizedBox(height: 8),
                        LevelBar(dbfs: ss.levelDbfs),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: Dimens.sm),
            Text(
              s.senderFootnote,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: c.textTertiary),
            ),
            const SizedBox(height: Dimens.md),
            // 桌面端的日志改为直接落盘（安装目录 logs\，只留最近一天），
            // 界面上的「诊断日志（仅内存）」卡片只保留在移动端。
            if (!Platform.isWindows) const DiagnosticsLogCard(),
          ],
        );
      },
    );
  }

  BadgeTone _linkTone(SenderLinkState state) => switch (state) {
    SenderLinkState.connected => BadgeTone.ok,
    SenderLinkState.connecting => BadgeTone.info,
    SenderLinkState.reconnecting => BadgeTone.warn,
    SenderLinkState.idle => BadgeTone.neutral,
  };
}

class _HostTile extends StatelessWidget {
  const _HostTile({
    required this.title,
    this.subtitle,
    this.stale = false,
    this.staleLabel = '',
    required this.selected,
    required this.enabled,
    required this.onTap,
    this.trailing,
  });

  final String title;
  final String? subtitle;

  /// 行尾附加控件（目前只有「手动输入」用）。
  ///
  /// 用户要求：IP 输入框要和「手动输入」这个选项**同一行**，
  /// 不能分行。放在行尾而不是另起一行，行高也不会因为输入框而撑大。
  final Widget? trailing;

  /// 长时间没应答：可能已离线。这一行灰显，但仍可点（设备也可能只是丢了几轮
  /// 广播，连接还能成功）。
  final bool stale;

  /// [stale] 为真时显示在地址下面的提示文案。
  final String staleLabel;

  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: selected ? c.selected : Colors.transparent,
        borderRadius: BorderRadius.circular(Dimens.radiusMd),
        child: InkWell(
          borderRadius: BorderRadius.circular(Dimens.radiusMd),
          hoverColor: c.hover,
          onTap: enabled ? onTap : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Dimens.sm,
              vertical: 6,
            ),
            child: Row(
              children: [
                Icon(
                  selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  color: selected ? c.foreground : c.textTertiary,
                  size: 14,
                ),
                const SizedBox(width: Dimens.sm),
                // 有 trailing 时标题不再 Expanded（否则会把输入框挤到最右）。
                if (trailing != null) ...[
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontSize: 13,
                      color: !enabled
                          ? c.disabledText
                          : (stale ? c.textTertiary : c.foreground),
                    ),
                  ),
                  const SizedBox(width: Dimens.md),
                  Expanded(child: trailing!),
                ] else
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                fontSize: 13,
                                color: !enabled
                                    ? c.disabledText
                                    : (stale ? c.textTertiary : c.foreground),
                              ),
                        ),
                        if (subtitle != null)
                          Text(
                            subtitle!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(fontSize: 11, color: c.textTertiary),
                          ),
                        if (stale)
                          Text(
                            staleLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(fontSize: 11, color: c.textTertiary),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: c.textTertiary),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}
