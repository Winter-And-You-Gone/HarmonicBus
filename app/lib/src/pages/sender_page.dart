import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../diagnostics/app_logs.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';
import '../util/format.dart';
import '../util/start_error.dart';
import '../widgets/hb_card.dart';
import '../widgets/hb_collapsible.dart';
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

/// 采集端运行设置折叠头。
const senderRuntimeFoldKey = Key('sender.runtimeFold');

/// 采集端一键「应用并重连」按钮。
const senderApplyReconnectKey = Key('sender.applyReconnect');

/// 采集端发送页：与接收端对称的层次结构——
/// 顶部状态卡 → 首屏采集电平与目标主机列表 → 底部折叠式运行设置。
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

  String? _autoConnectedTo;
  bool _sending = false;
  SenderLinkState _lastLink = SenderLinkState.idle;
  String? _activeHost;
  String? _lastConnectedInstance;
  String? _lastConnectedName;
  bool _activeIsManual = false;
  DateTime? _lastAutoSwitchAt;
  static const _autoSwitchCooldown = Duration(seconds: 2);

  final _manualCtrl = TextEditingController();
  final _groupCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _deviceNameCtrl = TextEditingController();

  List<String> _audioDevices = const [];
  bool _audioDevicesLoaded = false;

  bool _senderRunning = false;
  bool _lastRunning = false;
  bool _settingsExpanded = true;

  int _silentTicks = 0;
  static const int _silentTicksToHint = 5;
  static const double _silentDbfs = -90;

  bool _switchingDevice = false;

  List<DiscoveredHost> _hosts = const [];
  String? _selectedInstance;
  bool _manualSelected = false;
  DateTime? _selectionMissingSince;
  static const _selectionLossGrace = Duration(seconds: 8);

  bool _discoveryError = false;
  bool _discoveryBusy = false;
  bool _restartingDiscovery = false;
  bool _busy = false;
  String _browsedGroup = '';

  @override
  void initState() {
    super.initState();
    _bridge = context.read<HarmonicBusBridge>();
    _settings = context.read<SettingsController>();
    _groupCtrl.text = _settings.groupName;
    _passwordCtrl.text = _settings.groupPassword;
    _deviceNameCtrl.text = _settings.deviceName;
    _settings.addListener(_onSettingsChanged);
    _discoverySub = _bridge.discoveredHostsStream.listen(_onHosts);
    _browsedGroup = _settings.effectiveGroupName;
    unawaited(_startDiscovery());
    unawaited(_startPresence());
    if (Platform.isWindows) unawaited(_loadAudioDevices());
  }

  @override
  void dispose() {
    _settings.removeListener(_onSettingsChanged);
    _discoverySub?.cancel();
    unawaited(_bridge.stopPresence());
    _discoverySub = null;
    unawaited(_bridge.stopDiscovery());
    _manualCtrl.dispose();
    _groupCtrl.dispose();
    _passwordCtrl.dispose();
    _deviceNameCtrl.dispose();
    super.dispose();
  }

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
    unawaited(_startPresence());
  }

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

  Future<void> _onCaptureDeviceChanged(String? device) async {
    final bridge = context.read<HarmonicBusBridge>();
    final s = _settings.strings;
    final previous = _settings.captureDevice;
    _settings.setCaptureDevice(device);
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

  Future<void> _pollWanted() async {
    if (!mounted) return;
    if (_sending || _busy) return;
    if (_manualSelected) return;
    List<WantedReceiver> wanted;
    try {
      wanted = await _bridge.presenceWanted();
    } on Object {
      return;
    }
    if (!mounted || wanted.isEmpty) return;
    final target = wanted.last.address;
    if (_autoConnectedTo == target) return;
    _autoConnectedTo = target;
    DiscoveredHost? matched;
    for (final host in _hosts) {
      if (host.address == target) {
        matched = host;
        break;
      }
    }
    await _startSendingTo(target, matchedHost: matched, manual: false);
  }

  Future<bool> _loopbackBlocked(String address) async {
    final peerHost = address.split(':').first;
    if (peerHost.isEmpty) return false;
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

  Future<void> _startSendingTo(
    String address, {
    DiscoveredHost? matchedHost,
    bool manual = false,
  }) async {
    final s = _settings.strings;
    setState(() => _busy = true);
    try {
      if (await _loopbackBlocked(address)) {
        _autoConnectedTo = address;
        _showLoopbackBlocked(address);
        return;
      }
      await _bridge.startSender(
        host: address,
        deviceName: _settings.effectiveDeviceName,
        group: _settings.effectiveGroupName,
        password: _passwordCtrl.text,
        captureDevice: _settings.captureDevice,
      );
      _sending = true;
      _activeHost = address;
      _activeIsManual = manual;
      _lastConnectedInstance = matchedHost?.instance;
      _lastConnectedName = matchedHost?.name;
    } on Object catch (error) {
      if (!mounted) return;
      _autoConnectedTo = null;
      _sending = false;
      showBridgeError(context, s, error, receiver: false, stopping: false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  DiscoveredHost? _findReconnectTarget(List<DiscoveredHost> hosts) {
    if (!_sending || !_senderRunning || _busy) return null;
    if (_manualSelected || _activeIsManual) return null;
    if (_lastLink != SenderLinkState.reconnecting) return null;
    final now = DateTime.now();
    final lastSwitch = _lastAutoSwitchAt;
    if (lastSwitch != null &&
        now.difference(lastSwitch) < _autoSwitchCooldown) {
      return null;
    }
    final activeHost = _activeHost;
    final lastName = _lastConnectedName;
    final lastInstance = _lastConnectedInstance;
    final fresh = hosts.where((h) => !h.stale).toList();
    if (lastName != null && lastName.isNotEmpty) {
      for (final h in fresh) {
        if (h.name == lastName && h.address != activeHost) return h;
      }
      for (final h in fresh) {
        if (lastInstance != null &&
            h.instance == lastInstance &&
            h.address != activeHost) {
          return h;
        }
      }
      return null;
    }
    if (fresh.length == 1 && fresh.single.address != activeHost) {
      return fresh.single;
    }
    return null;
  }

  Future<void> _switchTargetOnReconnect(DiscoveredHost target) async {
    if (!mounted || _busy || !_sending || !_senderRunning) return;
    if (_manualSelected || _activeIsManual) return;
    if (_lastLink != SenderLinkState.reconnecting) return;
    final s = _settings.strings;
    _lastAutoSwitchAt = DateTime.now();
    setState(() => _busy = true);
    try {
      if (await _loopbackBlocked(target.address)) {
        _showLoopbackBlocked(target.address);
        return;
      }
      AppLogs.add(
        'auto-reconnect switch: ${_activeHost ?? '<none>'} -> '
        '${target.address} (${target.name})',
      );
      await _bridge.stopSender();
      await _bridge.startSender(
        host: target.address,
        deviceName: _settings.effectiveDeviceName,
        group: _settings.effectiveGroupName,
        password: _passwordCtrl.text,
        captureDevice: _settings.captureDevice,
      );
      _sending = true;
      _activeHost = target.address;
      _activeIsManual = false;
      _lastConnectedInstance = target.instance;
      _lastConnectedName = target.name;
      if (mounted) {
        setState(() {
          _selectedInstance = target.instance;
          _manualSelected = false;
          _selectionMissingSince = null;
        });
      }
    } on Object catch (error) {
      if (!mounted) return;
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
          if (_hosts.isEmpty && !_manualSelected) {
            _selectedInstance = null;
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
    unawaited(_pollWanted());
    if (hosts.isEmpty != _hosts.isEmpty) {
      AppLogs.add(
        'discovery ${hosts.isEmpty ? 'LIST EMPTY' : 'LIST OK'} '
        'count=${hosts.length} group=${_settings.effectiveGroupName.isEmpty ? '<default>' : _settings.effectiveGroupName}',
      );
    }
    setState(() {
      _hosts = hosts;
      if (_restartingDiscovery && hosts.isEmpty) return;
      final selected = _selectedInstance;
      if (selected != null) {
        if (hosts.any((h) => h.instance == selected)) {
          _selectionMissingSince = null;
        } else {
          final since = _selectionMissingSince ??= DateTime.now();
          if (DateTime.now().difference(since) >= _selectionLossGrace &&
              hosts.isNotEmpty) {
            _selectedInstance = null;
            _selectionMissingSince = null;
          }
        }
      }
      if (_selectedInstance == null &&
          !_manualSelected &&
          _manualCtrl.text.trim().isEmpty &&
          hosts.isNotEmpty) {
        _selectedInstance = hosts.first.instance;
        _selectionMissingSince = null;
      }
    });
    final reconnectTarget = _findReconnectTarget(hosts);
    if (reconnectTarget != null) {
      unawaited(_switchTargetOnReconnect(reconnectTarget));
    }
  }

  void _selectHost(String instance) {
    setState(() {
      _selectedInstance = instance;
      _manualSelected = false;
    });
  }

  void _selectManual() {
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
    setState(() => _busy = true);
    try {
      if (!running) {
        if (await _loopbackBlocked(host!)) {
          _showLoopbackBlocked(host);
          return;
        }
        DiscoveredHost? matched;
        final instance = _selectedInstance;
        if (instance != null) {
          for (final h in _hosts) {
            if (h.instance == instance) {
              matched = h;
              break;
            }
          }
        }
        await _bridge.startSender(
          host: host,
          deviceName: settings.effectiveDeviceName,
          group: settings.effectiveGroupName,
          password: _passwordCtrl.text,
          captureDevice: settings.captureDevice,
        );
        _sending = true;
        _autoConnectedTo = null;
        _activeHost = host;
        _activeIsManual = _manualSelected || instance == null;
        _lastConnectedInstance = matched?.instance;
        _lastConnectedName = matched?.name;
      } else {
        await _bridge.stopSender();
        _sending = false;
        _activeHost = null;
        _activeIsManual = false;
        _lastConnectedInstance = null;
        _lastConnectedName = null;
      }
    } on Object catch (error) {
      if (!mounted) return;
      showBridgeError(context, s, error, receiver: false, stopping: running);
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

  Future<void> _applyAndReconnect() async {
    if (_busy) return;
    final host = _chosenHost;
    final s = _settings.strings;
    setState(() => _busy = true);
    try {
      await _bridge.stopSender();
      _sending = false;
      _activeHost = null;
      _activeIsManual = false;
      _lastConnectedInstance = null;
      _lastConnectedName = null;
      if (host != null && !(await _loopbackBlocked(host))) {
        DiscoveredHost? matched;
        final instance = _selectedInstance;
        if (instance != null) {
          for (final h in _hosts) {
            if (h.instance == instance) {
              matched = h;
              break;
            }
          }
        }
        await _bridge.startSender(
          host: host,
          deviceName: _settings.effectiveDeviceName,
          group: _settings.effectiveGroupName,
          password: _passwordCtrl.text,
          captureDevice: _settings.captureDevice,
        );
        _sending = true;
        _activeHost = host;
        _activeIsManual = _manualSelected || instance == null;
        _lastConnectedInstance = matched?.instance;
        _lastConnectedName = matched?.name;
      }
    } on Object catch (error) {
      if (!mounted) return;
      showBridgeError(context, s, error, receiver: false, stopping: false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final settings = context.watch<SettingsController>();
    final s = settings.strings;

    return StreamBuilder<SenderSnapshot>(
      stream: _bridge.senderSnapshotStream,
      initialData: SenderSnapshot.idle,
      builder: (context, snap) {
        final ss = snap.data!;
        final running = ss.running;
        _senderRunning = running;
        _lastLink = ss.link;

        if (running != _lastRunning) {
          _lastRunning = running;
          _settingsExpanded = !running;
        }

        // 仅在已连接且已发出有效音频包后才渲染电平：未连接/刚启动 sent=0 时
        // 不得把未初始化或残留电平画成满格 0 dBFS，也不累计静音告警。
        final hasActiveLevel =
            running &&
            ss.link == SenderLinkState.connected &&
            ss.sentPackets > 0;
        final displayLevelDbfs = hasActiveLevel ? ss.levelDbfs : -120.0;
        final isDtxSilent = hasActiveLevel && ss.levelDbfs <= _silentDbfs;
        _silentTicks = hasActiveLevel && ss.levelDbfs <= _silentDbfs
            ? _silentTicks + 1
            : 0;
        final showSilentHint = _silentTicks >= _silentTicksToHint;
        final canPress = !_busy && (running || _chosenHost != null);
        final groupLabel = settings.effectiveGroupName.isEmpty
            ? s.defaultGroup
            : settings.effectiveGroupName;

        return ListView(
          padding: const EdgeInsets.fromLTRB(
            Dimens.lg,
            Dimens.lg,
            Dimens.lg,
            Dimens.xl,
          ),
          children: [
            // 1. 顶部状态卡（与接收端完全对称）
            HbCard(
              padding: const EdgeInsets.all(Dimens.lg),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: Dimens.sm,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            StatusBadge(
                              label: linkStateLabel(s, ss.link),
                              tone: _linkTone(ss.link),
                            ),
                            if (isDtxSilent)
                              StatusBadge(
                                label: s.dtxSilentBadge,
                                tone: BadgeTone.info,
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: Dimens.sm),
                      FilledButton.icon(
                        onPressed: canPress
                            ? () => _toggle(running: running)
                            : null,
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
                  const SizedBox(height: Dimens.md),
                  Wrap(
                    spacing: Dimens.lg,
                    runSpacing: 6,
                    children: [
                      _InlineMetric(
                        label: s.rtt,
                        value: running && ss.link == SenderLinkState.connected
                            ? fmtMs(ss.rttMs)
                            : '—',
                      ),
                      _InlineMetric(
                        label: s.packetsSent,
                        value: running ? '${ss.sentPackets}' : '—',
                      ),
                      if (isDtxSilent)
                        _InlineMetric(
                          label: s.dtxKeepaliveHint,
                          value: 'DTX',
                          accent: c.info,
                        ),
                    ],
                  ),
                  if (running && ss.lastError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: Dimens.sm),
                      child: HbNotice(
                        tone: c.destructive,
                        icon: Icons.warning_amber_rounded,
                        message: '${s.connectionIssue}: ${ss.lastError}',
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: Dimens.md),
            // 2. 首屏核心区：实时采集电平 + 采集设备一键切换 + 静音提示
            HbCard(
              padding: const EdgeInsets.all(Dimens.lg),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          s.level,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                      ),
                      Text(
                        isDtxSilent
                            ? s.dtxKeepaliveHint
                            : (hasActiveLevel
                                  ? '${ss.levelDbfs.toStringAsFixed(0)} dBFS'
                                  : '—'),
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: isDtxSilent ? c.info : c.textSecondary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Dimens.sm),
                  LevelBar(dbfs: displayLevelDbfs),
                  const SizedBox(height: Dimens.md),
                  if (Platform.isWindows)
                    Row(
                      children: [
                        Text(
                          s.inputDevice,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: c.textSecondary),
                        ),
                        const SizedBox(width: Dimens.md),
                        Expanded(
                          child: AudioDeviceDropdown(
                            fieldKey: captureDeviceFieldKey,
                            defaultLabel: s.defaultDevice,
                            devices: _audioDevices,
                            value: settings.captureDevice,
                            enabled: _audioDevicesLoaded && !_switchingDevice,
                            onChanged: _onCaptureDeviceChanged,
                          ),
                        ),
                      ],
                    )
                  else
                    Row(
                      children: [
                        Icon(
                          Icons.graphic_eq_outlined,
                          size: 14,
                          color: c.textTertiary,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            s.captureRunningHint,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: c.textTertiary),
                          ),
                        ),
                      ],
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
                ],
              ),
            ),
            const SizedBox(height: Dimens.md),
            // 3. 首屏核心区：目标主机发现 / 选择列表
            Row(
              children: [
                Expanded(
                  child: Text(
                    s.targetHost,
                    style: TextStyle(
                      fontSize: TokText.headlineMedium,
                      letterSpacing: AppTheme.trackingFor(
                        TokText.headlineMedium,
                      ),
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
            const SizedBox(height: Dimens.sm),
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
                        stale: host.stale,
                        staleLabel: s.deviceMaybeOffline,
                        selected: _selectedInstance == host.instance,
                        enabled: !running,
                        onTap: () => _selectHost(host.instance),
                      ),
                  _HostTile(
                    title: s.hostManual,
                    selected: _manualSelected,
                    enabled: !running,
                    onTap: _selectManual,
                    trailing: _manualSelected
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
            // 4. 折叠式运行设置（与接收端对称：运行态默认收起）
            HbCollapsibleSection(
              headerKey: senderRuntimeFoldKey,
              title: s.runtimeSettings,
              summary:
                  '${settings.effectiveDeviceName} · $groupLabel'
                  '${settings.groupPassword.isEmpty ? '' : ' · 🔒'}',
              description: running ? s.runtimeLockedHint : null,
              expanded: _settingsExpanded,
              onToggle: () =>
                  setState(() => _settingsExpanded = !_settingsExpanded),
              trailingAction: running
                  ? TextButton(
                      key: senderApplyReconnectKey,
                      onPressed: _busy ? null : _applyAndReconnect,
                      child: Text(s.applyAndReconnect),
                    )
                  : null,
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
                HbSettingsRow(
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
            const SizedBox(height: Dimens.sm),
            Text(
              s.senderFootnote,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: c.textTertiary),
            ),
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

class _InlineMetric extends StatelessWidget {
  const _InlineMetric({required this.label, required this.value, this.accent});

  final String label;
  final String value;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: c.textTertiary),
        ),
        const SizedBox(width: 6),
        Text(
          value,
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
            fontWeight: FontWeight.w700,
            color: accent ?? c.foreground,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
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
  final Widget? trailing;
  final bool stale;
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
        borderRadius: BorderRadius.circular(Dimens.radiusLg),
        child: InkWell(
          borderRadius: BorderRadius.circular(Dimens.radiusLg),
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
                  color: selected ? c.ok : c.textTertiary,
                  size: 15,
                ),
                const SizedBox(width: Dimens.sm),
                if (trailing != null) ...[
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontSize: TokText.labelMedium,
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
                                fontSize: TokText.labelMedium,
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
                                ?.copyWith(
                                  fontSize: TokText.labelSmall,
                                  color: c.textTertiary,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                          ),
                        if (stale)
                          Text(
                            staleLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  fontSize: TokText.labelSmall,
                                  color: c.textTertiary,
                                ),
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
