import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../bridge/platform_channel.dart';
import '../l10n/strings.dart';
import '../settings/sender_selection_store.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';
import '../util/format.dart';
import '../util/start_error.dart';
import '../widgets/db_slider.dart';
import '../widgets/hb_card.dart';
import '../widgets/hb_checkbox.dart';
import '../widgets/hb_collapsible.dart';
import '../widgets/hb_dropdown.dart';
import '../widgets/hb_field.dart';
import '../widgets/hb_segmented.dart';
import '../widgets/hb_settings_row.dart';
import '../widgets/hb_switch.dart';
import '../widgets/level_bar.dart';
import '../widgets/metrics_chart.dart';
import '../widgets/mute_button.dart';
import '../widgets/status_badge.dart';

/// 接收端页抖动档位四档分段按钮（测试定位用）。
const receiverJitterSelectorKey = Key('receiver.jitter');

/// 接收端页群组名输入框。
const receiverGroupNameFieldKey = Key('receiver.groupName');

/// 接收端页群组口令输入框。
const receiverGroupPasswordFieldKey = Key('receiver.groupPassword');

/// 播放设备下拉框（仅 Windows 有枚举入口）。
const receiverOutputDeviceFieldKey = Key('receiver.outputDevice');

/// 运行设置折叠头（测试定位用）。
const receiverRuntimeFoldKey = Key('receiver.runtimeFold');

/// 启动时自动接收开关（测试定位用）。
const receiverAutoStartKey = Key('receiver.autoReceiveOnLaunch');

/// 运行态一键「应用并重连」按钮。
const receiverApplyReconnectKey = Key('receiver.applyReconnect');

/// Android 电池豁免轻提示条。
const receiverBatteryBannerKey = Key('receiver.batteryBanner');

/// 接收端是否在进入页面时自动开始接收。
///
/// 默认 false（2026-11-04 裁定）：常开会静默占住 UDP 46001；用户可在
/// 「启动时自动接收」开关中主动开启。
const bool receiverAutoStartDefault = false;

/// Flutter test 会在编译期注入 FLUTTER_TEST=true（--dart-define）。
bool get isFlutterTestRun =>
    WidgetsBinding.instance.runtimeType.toString().contains('Test');

/// 设备列表的轮询间隔。测试里设为 null 关闭轮询，避免 pumpAndSettle 挂起。
Duration? get receiverDevicePollInterval =>
    isFlutterTestRun ? null : const Duration(milliseconds: 500);

/// 判定发送端进入 DTX 静音省电态的电平阈值（dBFS）。
const double _dtxSilentDbfs = -90.0;

/// 接收端混音台：顶部状态卡 → 首屏合并设备与混音卡 → 底部折叠式运行设置。
class ReceiverPage extends StatefulWidget {
  const ReceiverPage({super.key, this.autoStart = receiverAutoStartDefault});

  final bool autoStart;

  static const routeName = '/receiver';

  @override
  State<ReceiverPage> createState() => _ReceiverPageState();
}

class _ReceiverPageState extends State<ReceiverPage> {
  static const _store = SenderSelectionStore();

  bool _autoStartTried = false;
  bool _busy = false;
  bool _switchingDevice = false;

  /// 运行设置折叠状态：停止态默认展开，运行态默认收起。
  bool _settingsExpanded = true;
  bool _lastRunning = false;

  late final SettingsController _settings;
  late final TextEditingController _groupCtrl;
  late final TextEditingController _passwordCtrl;

  List<String> _audioDevices = const [];
  bool _audioDevicesLoaded = false;

  /// Android 当前输出设备信息（用于展示「蓝牙 · HUAWEI FreeClip」等）。
  ({bool isBluetooth, String name})? _androidOutput;

  /// 设备准入与发现状态（与混音卡合并展示）。
  List<DiscoveredSender> _senders = const [];
  bool _acceptAll = true;
  Set<String> _selected = {};
  Set<String> _invite = {};
  Timer? _poll;
  bool _selectionLoaded = false;

  @override
  void initState() {
    super.initState();
    _settings = context.read<SettingsController>();
    _groupCtrl = TextEditingController(text: _settings.groupName);
    _passwordCtrl = TextEditingController(text: _settings.groupPassword);
    _settings.addListener(_syncFromSettings);
    if (Platform.isWindows) {
      unawaited(_loadAudioDevices());
    } else if (Platform.isAndroid && !isFlutterTestRun) {
      unawaited(_loadAndroidOutput());
    }
    unawaited(_loadSelectionPrefs());
    if (widget.autoStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _autoStart());
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _settings.flushAutoJitterMemory();
    _settings.removeListener(_syncFromSettings);
    _groupCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  void _syncFromSettings() {
    if (_groupCtrl.text != _settings.groupName) {
      _groupCtrl.text = _settings.groupName;
    }
    if (_passwordCtrl.text != _settings.groupPassword) {
      _passwordCtrl.text = _settings.groupPassword;
    }
  }

  Future<void> _autoStart() async {
    if (_autoStartTried || !mounted) return;
    _autoStartTried = true;
    final bridge = context.read<HarmonicBusBridge>();
    if (bridge.receiverRunning) return;
    try {
      await bridge.startReceiver(
        deviceName: _settings.effectiveDeviceName,
        jitterTier: _settings.jitterTier,
        group: _settings.effectiveGroupName,
        password: _settings.groupPassword,
        outputDevice: _settings.outputDevice,
        autoSeedMs: _settings.effectiveAutoJitterSeedMs,
      );
    } on Object catch (error) {
      debugPrint('ReceiverPage: auto start failed: $error');
    }
  }

  Future<void> _loadAudioDevices() async {
    try {
      final devices = await context
          .read<HarmonicBusBridge>()
          .listAudioDevices();
      if (!mounted) return;
      setState(() {
        _audioDevices = List<String>.unmodifiable(devices);
        _audioDevicesLoaded = true;
      });
      _settings.reconcileOutputDevice(_audioDevices);
    } on Object catch (error) {
      debugPrint('ReceiverPage: listAudioDevices failed: $error');
      if (!mounted) return;
      setState(() => _audioDevicesLoaded = true);
    }
  }

  Future<void> _loadAndroidOutput() async {
    final info = await androidOutputAudioDevice();
    if (!mounted) return;
    setState(() => _androidOutput = info);
  }

  Future<void> _loadSelectionPrefs() async {
    final saved = await _store.load();
    if (!mounted) return;
    setState(() {
      _acceptAll = saved.acceptAll;
      _selected = saved.selected.toSet();
      _invite = saved.invite.toSet();
      _selectionLoaded = true;
    });
    await _refreshSenders();
  }

  void _syncPolling(bool running) {
    final interval = receiverDevicePollInterval;
    if (running && interval != null) {
      _poll ??= Timer.periodic(interval, (_) => _refreshSenders());
    } else {
      _poll?.cancel();
      _poll = null;
    }
  }

  Future<void> _refreshSenders() async {
    if (!mounted) return;
    final bridge = context.read<HarmonicBusBridge>();
    List<DiscoveredSender> senders;
    try {
      senders = await bridge.receiverSenders();
    } on Object {
      senders = const [];
    }
    if (!mounted) return;
    setState(() => _senders = senders);
    await _applySelection(bridge);
  }

  Future<void> _applySelection(HarmonicBusBridge bridge) async {
    final live = _senders.where((s) => !s.stale).map((s) => s.name).toSet();
    final invite = _invite.where(live.contains).toList();
    try {
      await bridge.setReceiverSelection(
        acceptAll: _acceptAll,
        names: _selected.toList(),
        invite: invite,
      );
    } on Object {
      // 会话未启动时忽略，下一轮再推。
    }
  }

  Future<void> _toggleAcceptAll(bool value) async {
    setState(() => _acceptAll = value);
    await _store.saveAcceptAll(value);
    if (!mounted) return;
    await _applySelection(context.read<HarmonicBusBridge>());
  }

  Future<void> _toggleDevice(String name, bool on) async {
    setState(() {
      if (on) {
        _selected.add(name);
        _invite.add(name);
      } else {
        _selected.remove(name);
        _invite.remove(name);
      }
    });
    await _store.saveSelected(_selected);
    await _store.saveInvite(_invite);
    if (!mounted) return;
    await _applySelection(context.read<HarmonicBusBridge>());
  }

  Future<void> _onOutputDeviceChanged(
    String? device, {
    required bool running,
  }) async {
    final bridge = context.read<HarmonicBusBridge>();
    final s = _settings.strings;
    final previous = _settings.outputDevice;
    _settings.setOutputDevice(device);
    if (!running) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              s.deviceSwitchSaved.replaceFirst('{role}', s.roleReceive),
            ),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
      return;
    }
    setState(() => _switchingDevice = true);
    try {
      await bridge.switchOutputDevice(device);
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
      _settings.setOutputDevice(previous);
      showBridgeError(context, s, error, receiver: true, stopping: false);
    } finally {
      if (mounted) setState(() => _switchingDevice = false);
    }
  }

  Future<void> _toggle({required bool running}) async {
    if (_busy) return;
    final bridge = context.read<HarmonicBusBridge>();
    final s = _settings.strings;
    setState(() => _busy = true);
    try {
      if (running) {
        _settings.flushAutoJitterMemory();
        await bridge.stopReceiver();
      } else {
        await bridge.startReceiver(
          deviceName: _settings.effectiveDeviceName,
          jitterTier: _settings.jitterTier,
          group: _settings.effectiveGroupName,
          password: _settings.groupPassword,
          outputDevice: _settings.outputDevice,
          autoSeedMs: _settings.effectiveAutoJitterSeedMs,
        );
      }
      if (Platform.isAndroid && !isFlutterTestRun) {
        unawaited(_loadAndroidOutput());
      }
    } on Object catch (error) {
      if (!mounted) return;
      showBridgeError(context, s, error, receiver: true, stopping: running);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _applyAndReconnect() async {
    if (_busy) return;
    final bridge = context.read<HarmonicBusBridge>();
    final s = _settings.strings;
    setState(() => _busy = true);
    try {
      _settings.flushAutoJitterMemory();
      await bridge.stopReceiver();
      await bridge.startReceiver(
        deviceName: _settings.effectiveDeviceName,
        jitterTier: _settings.jitterTier,
        group: _settings.effectiveGroupName,
        password: _settings.groupPassword,
        outputDevice: _settings.outputDevice,
        autoSeedMs: _settings.effectiveAutoJitterSeedMs,
      );
    } on Object catch (error) {
      if (!mounted) return;
      showBridgeError(context, s, error, receiver: true, stopping: false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _outputSummary(Strings s) {
    if (Platform.isWindows) {
      return _settings.outputDevice ?? s.defaultDevice;
    }
    final info = _androidOutput;
    if (info != null) {
      if (info.isBluetooth) {
        return s.outputBluetoothFmt.replaceFirst(
          '{name}',
          info.name.isEmpty ? s.outputSystemDefault : info.name,
        );
      }
      if (info.name.isNotEmpty) return info.name;
    }
    return s.outputSystemDefault;
  }

  String _tierSummary(Strings s, double targetMs) {
    final ms = targetMs.toStringAsFixed(0);
    return switch (_settings.jitterTier) {
      JitterTier.auto => s.autoModeLabel.replaceFirst('{ms}', ms),
      JitterTier.wired =>
        s.fixedModeLabel
            .replaceFirst('{tier}', s.wired)
            .replaceFirst('{ms}', ms),
      JitterTier.wifi =>
        s.fixedModeLabel
            .replaceFirst('{tier}', s.wifi)
            .replaceFirst('{ms}', ms),
      JitterTier.stable =>
        s.fixedModeLabel
            .replaceFirst('{tier}', s.stable)
            .replaceFirst('{ms}', ms),
    };
  }

  int? _worstLinkScore(HarmonicBusBridge bridge, List<SourceSnapshot> sources) {
    int? worst;
    for (final source in sources) {
      final score = bridge.linkScore(
        rttMs: source.rttMs,
        jitterMs: source.jitterMs,
        lossPct: source.lossPct,
      );
      if (worst == null || score < worst) worst = score;
    }
    return worst;
  }

  BadgeTone _scoreTone(int? score) {
    if (score == null) return BadgeTone.neutral;
    if (score >= 80) return BadgeTone.ok;
    if (score >= 60) return BadgeTone.warn;
    return BadgeTone.bad;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.watch<SettingsController>();
    final s = settings.strings;

    final autoIdleTargetMs =
        settings.effectiveAutoJitterSeedMs ?? autoJitterStartMs;
    final initialSnapshot = ReceiverSnapshot(
      running: false,
      jitterTargetMs: settings.jitterTier.isAuto
          ? autoIdleTargetMs
          : settings.jitterTier.targetMs,
      sources: const [],
    );

    return StreamBuilder<ReceiverSnapshot>(
      stream: bridge.receiverSnapshotStream,
      initialData: initialSnapshot,
      builder: (context, snap) {
        final rs = snap.data!;
        final running = rs.running;
        final listenerDegraded = running && !rs.listenerReady;

        // 运行态切换时自动折叠/展开运行设置，并启停设备轮询。
        if (running != _lastRunning) {
          if (_lastRunning && !running) {
            _settings.flushAutoJitterMemory();
          }
          _lastRunning = running;
          _settingsExpanded = !running;
          _syncPolling(running);
        }

        final score = _worstLinkScore(bridge, rs.sources);
        final autoTier = settings.jitterTier == JitterTier.auto;
        final liveTargets = rs.sources
            .map((x) => x.targetMs)
            .where((x) => x > 0);
        if (running && autoTier && liveTargets.isNotEmpty) {
          final maxTarget = liveTargets.reduce((a, b) => a > b ? a : b);
          _settings.recordAutoJitterTarget(maxTarget);
        }
        final double targetMs;
        if (autoTier) {
          targetMs = liveTargets.isNotEmpty
              ? liveTargets.reduce((a, b) => a + b) / liveTargets.length
              : (running ? rs.jitterTargetMs : autoIdleTargetMs);
        } else {
          targetMs = rs.jitterTargetMs;
        }
        final groupLabel = settings.effectiveGroupName.isEmpty
            ? s.defaultGroup
            : settings.effectiveGroupName;
        final outputLabel = _outputSummary(s);

        // 合并发现列表与活跃源：活跃源用完整混音卡，其余发现设备用紧凑待机卡。
        final activeNames = rs.sources.map((x) => x.name).toSet();
        final senderByName = {for (final x in _senders) x.name: x};
        final standbySenders = _senders
            .where((x) => !activeNames.contains(x.name))
            .toList();

        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: _BluetoothWarning(running: rs.running)),
            const SliverToBoxAdapter(child: _BatteryExemptionBanner()),
            // 1. 顶部状态卡：运行状态 + 链路评分 + 主操作按钮 + 缓冲/输出/群组摘要
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                Dimens.lg,
                Dimens.lg,
                Dimens.lg,
                Dimens.md,
              ),
              sliver: SliverToBoxAdapter(
                child: HbCard(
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
                                  label: !running
                                      ? s.statusStopped
                                      : (listenerDegraded
                                            ? s.statusListenerDegraded
                                            : s.statusRunning),
                                  tone: !running
                                      ? BadgeTone.neutral
                                      : (listenerDegraded
                                            ? BadgeTone.bad
                                            : BadgeTone.ok),
                                ),
                                if (running && !listenerDegraded)
                                  StatusBadge(
                                    label: score == null
                                        ? s.linkScoreWaiting
                                        : s.linkScoreFmt.replaceFirst(
                                            '{v}',
                                            '$score',
                                          ),
                                    tone: _scoreTone(score),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(width: Dimens.sm),
                          FilledButton.icon(
                            onPressed: _busy
                                ? null
                                : () => _toggle(running: running),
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
                            label: Text(
                              running ? s.stopReceiver : s.startReceiver,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Dimens.md),
                      Wrap(
                        spacing: Dimens.md,
                        runSpacing: 6,
                        children: [
                          _RuntimeFact(
                            icon: Icons.waterfall_chart_outlined,
                            label: s.bufferLatencyFmt.replaceFirst(
                              '{ms}',
                              targetMs.toStringAsFixed(0),
                            ),
                          ),
                          _RuntimeFact(
                            icon: _androidOutput?.isBluetooth == true
                                ? Icons.bluetooth_audio_outlined
                                : Icons.volume_up_outlined,
                            label: outputLabel,
                          ),
                          _RuntimeFact(
                            icon: Icons.groups_outlined,
                            label:
                                '${s.group}: $groupLabel'
                                '${settings.groupPassword.isEmpty ? '' : ' · 🔒'}',
                          ),
                        ],
                      ),
                      if (listenerDegraded ||
                          (!running && rs.listenerError != null))
                        Padding(
                          key: const Key('receiver.listenerNotice'),
                          padding: const EdgeInsets.only(top: Dimens.sm),
                          child: HbNotice(
                            tone: c.destructive,
                            icon: Icons.warning_amber_rounded,
                            message:
                                rs.listenerError ??
                                s.receiverListenerDegradedHint,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            // 2. 首屏核心区：合并后的设备与混音卡 + 紧凑「全部接收」开关
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                Dimens.lg,
                Dimens.xs,
                Dimens.lg,
                Dimens.sm,
              ),
              sliver: SliverToBoxAdapter(
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        s.receiverDevicesTitle,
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
                    Text(
                      s.receiverAcceptAll,
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: c.textSecondary),
                    ),
                    const SizedBox(width: Dimens.xs),
                    HbSwitch(
                      key: const Key('receiver.acceptAll'),
                      value: _acceptAll,
                      semanticLabel: s.receiverAcceptAll,
                      onChanged: _selectionLoaded ? _toggleAcceptAll : null,
                    ),
                  ],
                ),
              ),
            ),
            if (rs.sources.isEmpty && standbySenders.isEmpty)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(
                  Dimens.lg,
                  0,
                  Dimens.lg,
                  Dimens.md,
                ),
                sliver: SliverToBoxAdapter(
                  child: HbCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Dimens.lg,
                      vertical: Dimens.xl,
                    ),
                    child: _EmptyState(
                      icon: Icons.graphic_eq_outlined,
                      title: s.waitingSources,
                      hint: s.waitingSourcesHint,
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(
                  Dimens.lg,
                  0,
                  Dimens.lg,
                  Dimens.md,
                ),
                sliver: SliverList.separated(
                  itemCount: rs.sources.length + standbySenders.length,
                  separatorBuilder: (_, _) => const SizedBox(height: Dimens.sm),
                  itemBuilder: (_, i) {
                    if (i < rs.sources.length) {
                      final source = rs.sources[i];
                      final discovered = senderByName[source.name];
                      return _MergedSourceCard(
                        source: source,
                        host: source.host.isNotEmpty
                            ? source.host
                            : (discovered?.host ?? ''),
                        targetMs: source.targetMs,
                        maxGapMs: rs.maxArrivalGapMs,
                        avgGapMs: rs.avgArrivalGapMs,
                        checked: _acceptAll || _selected.contains(source.name),
                        checkEnabled: !_acceptAll && _selectionLoaded,
                        onCheckChanged: (v) => _toggleDevice(source.name, v),
                      );
                    }
                    final sender = standbySenders[i - rs.sources.length];
                    return _StandbySenderCard(
                      sender: sender,
                      checked: _acceptAll || _selected.contains(sender.name),
                      checkEnabled: !_acceptAll && _selectionLoaded,
                      onCheckChanged: (v) => _toggleDevice(sender.name, v),
                    );
                  },
                ),
              ),
            // 3. 折叠式运行设置（运行态默认收起，停止态默认展开）
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                Dimens.lg,
                Dimens.xs,
                Dimens.lg,
                Dimens.xl,
              ),
              sliver: SliverToBoxAdapter(
                child: HbCollapsibleSection(
                  headerKey: receiverRuntimeFoldKey,
                  title: s.runtimeSettings,
                  summary: '${_tierSummary(s, targetMs)} · $groupLabel',
                  description: running ? s.runtimeLockedHint : s.presetHint,
                  expanded: _settingsExpanded,
                  onToggle: () =>
                      setState(() => _settingsExpanded = !_settingsExpanded),
                  trailingAction: running
                      ? TextButton(
                          key: receiverApplyReconnectKey,
                          onPressed: _busy ? null : _applyAndReconnect,
                          child: Text(s.applyAndReconnect),
                        )
                      : null,
                  children: [
                    HbSettingsRow(
                      isFirst: true,
                      title: s.jitterTier,
                      controlWidth: TokSettings.controlWidthWide,
                      minControlWidth: 240,
                      control: HbSegmentedGroove(
                        child: SegmentedButton<JitterTier>(
                          key: receiverJitterSelectorKey,
                          showSelectedIcon: false,
                          style: const ButtonStyle(
                            visualDensity: VisualDensity.compact,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          segments: [
                            ButtonSegment(
                              value: JitterTier.auto,
                              label: HbSegmentChip(
                                label: s.autoTier,
                                subLabel: autoTier
                                    ? '${targetMs.toStringAsFixed(0)} ms'
                                    : null,
                                selected:
                                    settings.jitterTier == JitterTier.auto,
                              ),
                            ),
                            ButtonSegment(
                              value: JitterTier.wired,
                              label: HbSegmentChip(
                                label: s.wired,
                                subLabel: '15 ms',
                                selected:
                                    settings.jitterTier == JitterTier.wired,
                              ),
                            ),
                            ButtonSegment(
                              value: JitterTier.wifi,
                              label: HbSegmentChip(
                                label: s.wifi,
                                subLabel: '40 ms',
                                selected:
                                    settings.jitterTier == JitterTier.wifi,
                              ),
                            ),
                            ButtonSegment(
                              value: JitterTier.stable,
                              label: HbSegmentChip(
                                label: s.stable,
                                subLabel: '85 ms',
                                selected:
                                    settings.jitterTier == JitterTier.stable,
                              ),
                            ),
                          ],
                          selected: {settings.jitterTier},
                          onSelectionChanged: running
                              ? null
                              : (selection) =>
                                    settings.jitterTier = selection.first,
                        ),
                      ),
                    ),
                    HbSettingsRow(
                      title: s.groupNameLabel,
                      controlWidth: TokSettings.controlWidthWide,
                      control: HbTextField(
                        fieldKey: receiverGroupNameFieldKey,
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
                        fieldKey: receiverGroupPasswordFieldKey,
                        controller: _passwordCtrl,
                        enabled: !running,
                        obscureText: true,
                        hint: s.groupPasswordHint,
                        onChanged: settings.setGroupPassword,
                      ),
                    ),
                    HbSettingsRow(
                      title: s.outputDevice,
                      controlWidth: TokSettings.controlWidthWide,
                      control: Platform.isWindows
                          ? AudioDeviceDropdown(
                              fieldKey: receiverOutputDeviceFieldKey,
                              defaultLabel: s.defaultDevice,
                              devices: _audioDevices,
                              value: settings.outputDevice,
                              enabled: _audioDevicesLoaded && !_switchingDevice,
                              onChanged: (v) =>
                                  _onOutputDeviceChanged(v, running: running),
                            )
                          : Align(
                              alignment: Alignment.centerRight,
                              child: Text(
                                outputLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: c.textSecondary),
                              ),
                            ),
                    ),
                    HbSettingsRow(
                      title: s.autoReceiveOnLaunch,
                      description: s.autoReceiveOnLaunchDesc,
                      compactControl: true,
                      control: HbSwitch(
                        key: receiverAutoStartKey,
                        value: settings.autoReceiveOnLaunch,
                        semanticLabel: s.autoReceiveOnLaunch,
                        onChanged: (v) => settings.autoReceiveOnLaunch = v,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _RuntimeFact extends StatelessWidget {
  const _RuntimeFact({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 260),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: c.textTertiary),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: c.textSecondary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 默认输出为蓝牙时的延迟提醒。
class _BluetoothWarning extends StatefulWidget {
  const _BluetoothWarning({required this.running});

  final bool running;

  @override
  State<_BluetoothWarning> createState() => _BluetoothWarningState();
}

class _BluetoothWarningState extends State<_BluetoothWarning> {
  bool _visible = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(covariant _BluetoothWarning oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running != widget.running) _refresh();
  }

  Future<void> _refresh() async {
    final request = ++_request;
    final bridge = context.read<HarmonicBusBridge>();
    try {
      final bluetooth = await bridge.defaultOutputIsBluetooth();
      if (!mounted || request != _request) return;
      if (_visible != bluetooth) setState(() => _visible = bluetooth);
    } on Object catch (error) {
      debugPrint('ReceiverPage: defaultOutputIsBluetooth failed: $error');
      if (mounted && request == _request && _visible) {
        setState(() => _visible = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    if (!_visible) return const SizedBox.shrink();
    final s = context.watch<SettingsController>().strings;
    return Container(
      width: double.infinity,
      color: c.warnBg,
      padding: const EdgeInsets.symmetric(
        horizontal: Dimens.lg,
        vertical: Dimens.sm,
      ),
      child: Row(
        children: [
          Icon(Icons.bluetooth_outlined, size: 16, color: c.warn),
          const SizedBox(width: Dimens.sm),
          Expanded(
            child: Text(
              s.bluetoothWarning,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: c.warn),
            ),
          ),
        ],
      ),
    );
  }
}

/// Android 电池优化豁免轻提示条：仅在 Android 且未加白名单时显示，可关闭。
class _BatteryExemptionBanner extends StatefulWidget {
  const _BatteryExemptionBanner();

  @override
  State<_BatteryExemptionBanner> createState() =>
      _BatteryExemptionBannerState();
}

class _BatteryExemptionBannerState extends State<_BatteryExemptionBanner> {
  bool _needsHint = false;
  bool _dismissed = false;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid && !isFlutterTestRun) {
      unawaited(_check());
    }
  }

  Future<void> _check() async {
    final ignoring = await isIgnoringBatteryOptimizations();
    if (!mounted) return;
    setState(() => _needsHint = !ignoring);
  }

  @override
  Widget build(BuildContext context) {
    if (!_needsHint || _dismissed) return const SizedBox.shrink();
    final c = context.palette;
    final s = context.watch<SettingsController>().strings;
    return Container(
      key: receiverBatteryBannerKey,
      width: double.infinity,
      decoration: BoxDecoration(
        color: c.warnBg,
        border: Border(
          bottom: BorderSide(color: c.warn.withValues(alpha: 0.25)),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: Dimens.lg, vertical: 6),
      child: Row(
        children: [
          Icon(Icons.battery_alert_outlined, size: 16, color: c.warn),
          const SizedBox(width: Dimens.sm),
          Expanded(
            child: Text(
              s.batteryExemptHint,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: c.warn),
            ),
          ),
          TextButton(
            onPressed: () {
              unawaited(openBatteryOptimizationSettings());
            },
            style: TextButton.styleFrom(foregroundColor: c.warn),
            child: Text(s.batteryExemptAction),
          ),
          IconButton(
            onPressed: () => setState(() => _dismissed = true),
            tooltip: s.close,
            icon: Icon(Icons.close, size: 15, color: c.warn),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.icon,
    required this.title,
    required this.hint,
  });

  final IconData icon;
  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: c.surfaceHover,
            borderRadius: BorderRadius.circular(Dimens.radiusLg),
          ),
          child: Icon(icon, size: 20, color: c.textTertiary),
        ),
        const SizedBox(height: Dimens.md),
        Text(title, style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(
          hint,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: c.textTertiary),
          textAlign: TextAlign.center,
        ),
      ],
    );
  }
}

/// 合并后的单源设备 + 混音卡：左侧勾选准入，右侧直白徽章（DTX 静音省电 / 卡顿次数），
/// 中间实时电平条与折线图，底部静音按钮与增益滑块。
class _MergedSourceCard extends StatelessWidget {
  const _MergedSourceCard({
    required this.source,
    required this.host,
    required this.targetMs,
    required this.maxGapMs,
    required this.avgGapMs,
    required this.checked,
    required this.checkEnabled,
    required this.onCheckChanged,
  });

  final SourceSnapshot source;
  final String host;
  final double targetMs;
  final double maxGapMs;
  final double avgGapMs;
  final bool checked;
  final bool checkEnabled;
  final ValueChanged<bool> onCheckChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final bridge = context.read<HarmonicBusBridge>();
    final s = context.watch<SettingsController>().strings;
    final isDtxSilent =
        source.dtxSilent ||
        (!source.muted && source.levelDbfs <= _dtxSilentDbfs);

    final subtitleParts = <String>[
      if (host.isNotEmpty) host,
      if (isDtxSilent) s.dtxKeepaliveHint,
    ];

    return HbCard(
      padding: const EdgeInsets.all(Dimens.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              HbCheckbox(
                key: Key('receiver.sender.${source.name}'),
                value: checked,
                semanticLabel: source.name,
                onChanged: checkEnabled ? onCheckChanged : null,
              ),
              const SizedBox(width: Dimens.xs),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      source.name,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontSize: TokText.titleSmall,
                        fontWeight: FontWeight.w700,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (subtitleParts.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitleParts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          fontSize: TokText.labelSmall,
                          color: isDtxSilent ? c.info : c.textTertiary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: Dimens.sm),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (isDtxSilent)
                StatusBadge(label: s.dtxSilentBadge, tone: BadgeTone.info)
              else
                StatusBadge(
                  label: s.stutterCountFmt.replaceFirst(
                    '{n}',
                    '${source.underruns}',
                  ),
                  tone: source.underruns > 0
                      ? BadgeTone.warn
                      : BadgeTone.neutral,
                ),
              if (source.overruns > 0)
                StatusBadge(
                  label: s.overrunsFmt.replaceFirst(
                    '{n}',
                    '${source.overruns}',
                  ),
                  tone: BadgeTone.warn,
                ),
              _latencyBadge(s),
              _lossBadge(s),
              _bufferBadge(s),
            ],
          ),
          const SizedBox(height: Dimens.md),
          MetricsChart(
            streamId: source.streamId,
            targetMs: targetMs,
            maxGapMs: maxGapMs,
            avgGapMs: avgGapMs,
          ),
          const SizedBox(height: Dimens.md),
          LevelBar(dbfs: source.levelDbfs),
          const SizedBox(height: Dimens.md),
          Row(
            children: [
              MuteButton(
                muted: source.muted,
                tooltip: source.muted ? s.unmute : s.mute,
                onChanged: (m) => bridge.setSourceMute(source.streamId, m),
              ),
              const SizedBox(width: Dimens.sm),
              Expanded(
                child: DbSlider(
                  value: source.gainDb,
                  onChanged: (db) => bridge.setSourceGain(source.streamId, db),
                ),
              ),
              const SizedBox(width: Dimens.sm),
              SizedBox(
                width: 58,
                child: Text(
                  fmtDb(source.gainDb),
                  textAlign: TextAlign.right,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    fontSize: TokText.labelMedium,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: c.foreground,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  StatusBadge _latencyBadge(Strings s) {
    final ms = source.rttMs;
    final tone = ms <= 30
        ? BadgeTone.ok
        : ms <= 80
        ? BadgeTone.warn
        : BadgeTone.bad;
    return StatusBadge(label: '${s.latency} ${fmtMs(ms)}', tone: tone);
  }

  StatusBadge _lossBadge(Strings s) {
    final pct = source.lossPct;
    final tone = pct <= 0.5
        ? BadgeTone.ok
        : pct <= 2
        ? BadgeTone.warn
        : BadgeTone.bad;
    return StatusBadge(label: '${s.loss} ${fmtPct(pct)}', tone: tone);
  }

  StatusBadge _bufferBadge(Strings s) {
    if (targetMs <= 0) {
      return StatusBadge(
        label: '${s.buffer} ${fmtMs(source.bufferedMs)}',
        tone: BadgeTone.neutral,
      );
    }
    final deviation = (source.bufferedMs - targetMs).abs();
    final tone = deviation <= targetMs * 0.5
        ? BadgeTone.ok
        : deviation <= targetMs
        ? BadgeTone.warn
        : BadgeTone.bad;
    return StatusBadge(
      label: '${s.buffer} ${fmtMs(source.bufferedMs)}',
      tone: tone,
    );
  }
}

/// 已发现但尚未推流的采集端设备紧凑卡。
class _StandbySenderCard extends StatelessWidget {
  const _StandbySenderCard({
    required this.sender,
    required this.checked,
    required this.checkEnabled,
    required this.onCheckChanged,
  });

  final DiscoveredSender sender;
  final bool checked;
  final bool checkEnabled;
  final ValueChanged<bool> onCheckChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final s = context.watch<SettingsController>().strings;
    return HbCard(
      padding: const EdgeInsets.symmetric(
        horizontal: Dimens.md,
        vertical: Dimens.sm,
      ),
      child: Row(
        children: [
          HbCheckbox(
            key: Key('receiver.sender.${sender.name}'),
            value: checked,
            semanticLabel: sender.name,
            onChanged: checkEnabled ? onCheckChanged : null,
          ),
          const SizedBox(width: Dimens.xs),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  sender.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: sender.stale ? c.textTertiary : c.foreground,
                  ),
                ),
                Text(
                  sender.host,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    fontSize: TokText.labelSmall,
                    color: c.textTertiary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: Dimens.sm),
          StatusBadge(
            label: sender.stale ? s.deviceMaybeOffline : s.senderStandby,
            tone: BadgeTone.neutral,
          ),
        ],
      ),
    );
  }
}
