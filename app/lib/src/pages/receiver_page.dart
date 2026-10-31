import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';
import '../settings/settings_controller.dart';
import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';
import '../util/format.dart';
import '../util/start_error.dart';
import '../widgets/db_slider.dart';
import '../widgets/hb_card.dart';
import '../widgets/hb_dropdown.dart';
import '../widgets/hb_field.dart';
import '../widgets/hb_settings_row.dart';
import '../widgets/hb_segmented.dart';
import '../widgets/level_bar.dart';
import '../widgets/metrics_chart.dart';
import '../widgets/mute_button.dart';
import '../widgets/status_badge.dart';

/// 接收端页抖动档位三档分段按钮（测试定位用）。
const receiverJitterSelectorKey = Key('receiver.jitter');

/// 接收端页群组名输入框。
const receiverGroupNameFieldKey = Key('receiver.groupName');

/// 接收端页群组口令输入框。
const receiverGroupPasswordFieldKey = Key('receiver.groupPassword');

/// 播放设备下拉框（仅 Windows 有枚举入口）。
const receiverOutputDeviceFieldKey = Key('receiver.outputDevice');

/// 接收端混音台：启停接收、每源电平/增益/静音与延迟·丢包·水位·欠载徽章。
class ReceiverPage extends StatelessWidget {
  const ReceiverPage({super.key});

  static const routeName = '/receiver';

  @override
  Widget build(BuildContext context) {
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    // 未启动时顶部“目标水位”跟随设置档位；启动后由快照携带会话实际目标。
    final initialSnapshot = ReceiverSnapshot(
      running: false,
      jitterTargetMs: settings.jitterTier.targetMs,
      sources: const [],
    );
    // 外壳（ShellPage）提供 Scaffold 与页面标题，这里只渲染内容。
    return StreamBuilder<ReceiverSnapshot>(
      stream: bridge.receiverSnapshotStream,
      initialData: initialSnapshot,
      builder: (context, snap) {
        final rs = snap.data!;
        // 运行设置区较高（尤其窄屏折行后），与源列表同处一个滚动面：
        // 设置区随列表滚走，不会把源卡片挤出视口。
        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: _BluetoothWarning(running: rs.running)),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                Dimens.lg,
                Dimens.lg,
                Dimens.lg,
                Dimens.md,
              ),
              sliver: SliverToBoxAdapter(child: _ReceiverHeader(snapshot: rs)),
            ),
            if (!rs.running)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _EmptyState(
                  icon: Icons.speaker_outlined,
                  title: s.idleNoReceiver,
                  hint: s.idleNoReceiverHint,
                ),
              )
            else if (rs.sources.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _EmptyState(
                  icon: Icons.graphic_eq_outlined,
                  title: s.waitingSources,
                  hint: s.waitingSourcesHint,
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(
                  Dimens.lg,
                  0,
                  Dimens.lg,
                  Dimens.lg,
                ),
                sliver: SliverList.separated(
                  itemCount: rs.sources.length,
                  separatorBuilder: (_, _) => const SizedBox(height: Dimens.md),
                  itemBuilder: (_, i) => _SourceCard(
                    source: rs.sources[i],
                    targetMs: rs.jitterTargetMs,
                    maxGapMs: rs.maxArrivalGapMs,
                    avgGapMs: rs.avgArrivalGapMs,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _ReceiverHeader extends StatefulWidget {
  const _ReceiverHeader({required this.snapshot});

  final ReceiverSnapshot snapshot;

  @override
  State<_ReceiverHeader> createState() => _ReceiverHeaderState();
}

class _ReceiverHeaderState extends State<_ReceiverHeader> {
  bool _busy = false;

  late final SettingsController _settings;
  late final TextEditingController _groupCtrl;
  late final TextEditingController _passwordCtrl;

  /// 可选的播放设备（Windows WASAPI 渲染端点）；枚举失败/非 Windows 为空。
  List<String> _audioDevices = const [];
  bool _audioDevicesLoaded = false;

  /// 正在重开播放设备：切换期间禁用下拉框，防止连点造成重复重开。
  bool _switchingDevice = false;

  /// 播放设备变更：先落持久化，运行中再让会话热切换（引擎不重建）。
  /// 切换失败时回滚选择并提示——不能留下"选了但没生效"的错觉。
  Future<void> _onOutputDeviceChanged(String? device) async {
    final bridge = context.read<HarmonicBusBridge>();
    final s = _settings.strings;
    final previous = _settings.outputDevice;
    _settings.setOutputDevice(device);
    // 未运行：只落盘。必须给明确反馈，否则看起来像"点了没生效"。
    if (!_widgetRuns) {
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

  /// 会话当前是否在运行（切换设备只在运行中有意义）。
  bool get _widgetRuns => widget.snapshot.running;

  @override
  void initState() {
    super.initState();
    _settings = context.read<SettingsController>();
    _groupCtrl = TextEditingController(text: _settings.groupName);
    _passwordCtrl = TextEditingController(text: _settings.groupPassword);
    _settings.addListener(_syncFromSettings);
    // 设备枚举只在 Windows 有意义：安卓接收混音走系统默认输出。
    if (Platform.isWindows) unawaited(_loadAudioDevices());
  }

  @override
  void dispose() {
    _settings.removeListener(_syncFromSettings);
    _groupCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  /// 枚举可选音频设备；失败降级为「只有默认设备」，不影响接收。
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

  /// 采集端页也可能改同一个持久化值：外部变化时回填输入框。
  void _syncFromSettings() {
    if (_groupCtrl.text != _settings.groupName) {
      _groupCtrl.text = _settings.groupName;
    }
    if (_passwordCtrl.text != _settings.groupPassword) {
      _passwordCtrl.text = _settings.groupPassword;
    }
  }

  Future<void> _toggle({required bool running}) async {
    if (_busy) return;
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.read<SettingsController>();
    final s = settings.strings;
    setState(() => _busy = true);
    try {
      if (running) {
        await bridge.stopReceiver();
      } else {
        await bridge.startReceiver(
          deviceName: settings.effectiveDeviceName,
          jitterTier: settings.jitterTier,
          group: settings.effectiveGroupName,
          password: settings.groupPassword,
          outputDevice: settings.outputDevice,
        );
      }
    } on Object catch (error) {
      // 引擎 start 失败时不会进入运行态；快照流保持/回到 stopped。
      if (!mounted) return;
      showBridgeError(context, s, error, receiver: true, stopping: running);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.watch<SettingsController>();
    final s = settings.strings;
    final running = widget.snapshot.running;
    final quality = _worstLinkQuality(bridge, widget.snapshot.sources);
    final targetMs = widget.snapshot.jitterTargetMs;
    final groupLabel = settings.effectiveGroupName.isEmpty
        ? s.defaultGroup
        : settings.effectiveGroupName;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // 状态卡：只放运行状态与链路质量，不再和运行设置挤在一张卡里。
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
                          label: running ? s.statusRunning : s.statusStopped,
                          tone: running ? BadgeTone.ok : BadgeTone.neutral,
                        ),
                        if (running)
                          StatusBadge(
                            label: quality == null
                                ? s.linkQualityWaiting
                                : s.linkQualityFmt.replaceFirst(
                                    '{q}',
                                    _qualityLabel(s, quality),
                                  ),
                            tone: _qualityTone(quality),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: Dimens.sm),
                  FilledButton.icon(
                    onPressed: _busy ? null : () => _toggle(running: running),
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
                    label: Text(running ? s.stopReceiver : s.startReceiver),
                  ),
                ],
              ),
              const SizedBox(height: Dimens.sm),
              // 只读摘要：当前水位与正在服务的群组（可编辑控件在下方，不重复）。
              Wrap(
                spacing: Dimens.md,
                runSpacing: 6,
                children: [
                  _RuntimeFact(
                    icon: Icons.waterfall_chart_outlined,
                    label: s.bufferTargetFmt.replaceFirst(
                      '{ms}',
                      targetMs.toStringAsFixed(0),
                    ),
                  ),
                  // 本接收端服务的群组：采集端必须属于同一群组才能入会。
                  _RuntimeFact(
                    icon: Icons.groups_outlined,
                    label:
                        '${s.group}: $groupLabel'
                        '${settings.groupPassword.isEmpty ? '' : ' · 🔒'}',
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: Dimens.md),
        // 运行设置单独成组：标题/描述在卡片外（ZCode 观感），一项一行。
        HbSettingsGroup(
          title: s.runtimeSettings,
          description: running
              ? s.jitterLockedHintFmt.replaceFirst(
                  '{ms}',
                  targetMs.toStringAsFixed(0),
                )
              : s.presetHint,
          children: [
            HbSettingsRow(
              isFirst: true,
              title: s.jitterTier,
              controlWidth: TokSettings.controlWidthWide,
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
                      value: JitterTier.wired,
                      label: HbSegmentChip(
                        label: '${s.wired} · 15',
                        selected: settings.jitterTier == JitterTier.wired,
                      ),
                    ),
                    ButtonSegment(
                      value: JitterTier.wifi,
                      label: HbSegmentChip(
                        label: '${s.wifi} · 40',
                        selected: settings.jitterTier == JitterTier.wifi,
                      ),
                    ),
                    ButtonSegment(
                      value: JitterTier.stable,
                      label: HbSegmentChip(
                        label: '${s.stable} · 85',
                        selected: settings.jitterTier == JitterTier.stable,
                      ),
                    ),
                  ],
                  selected: {settings.jitterTier},
                  // 引擎在会话构造期固定水位：运行中改档只影响下次启动，故禁用。
                  onSelectionChanged: running
                      ? null
                      : (selection) => settings.jitterTier = selection.first,
                ),
              ),
            ),
            HbSettingsRow(
              title: s.groupNameLabel,
              controlWidth: TokSettings.controlWidthWide,
              control: HbTextField(
                fieldKey: receiverGroupNameFieldKey,
                controller: _groupCtrl,
                // 会话已按启动时的群组建立连接，改名不会迁移运行中的会话。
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
            // 播放设备可在运行中切换：只重开播放 worker，会话/引擎不动。
            // 非 Windows 无枚举入口（系统输出由平台决定）。
            if (Platform.isWindows)
              HbSettingsRow(
                title: s.outputDevice,
                controlWidth: TokSettings.controlWidthWide,
                control: AudioDeviceDropdown(
                  fieldKey: receiverOutputDeviceFieldKey,
                  defaultLabel: s.defaultDevice,
                  devices: _audioDevices,
                  value: _settings.outputDevice,
                  enabled: _audioDevicesLoaded && !_switchingDevice,
                  onChanged: _onOutputDeviceChanged,
                ),
              )
            else
              HbSettingsRow(
                title: s.outputDevice,
                description: s.deviceUnsupported,
                controlWidth: TokSettings.controlWidthWide,
              ),
          ],
        ),
      ],
    );
  }

  /// 多源时取最差一档（保守展示），空源返回 null。
  LinkQuality? _worstLinkQuality(
    HarmonicBusBridge bridge,
    List<SourceSnapshot> sources,
  ) {
    LinkQuality? worst;
    for (final source in sources) {
      final quality = bridge.linkQuality(
        rttMs: source.rttMs,
        jitterMs: source.jitterMs,
        lossPct: source.lossPct,
      );
      if (worst == null || quality.index > worst.index) worst = quality;
    }
    return worst;
  }

  String _qualityLabel(Strings s, LinkQuality quality) => switch (quality) {
    LinkQuality.good => s.linkQualityGood,
    LinkQuality.fair => s.linkQualityFair,
    LinkQuality.poor => s.linkQualityPoor,
  };

  BadgeTone _qualityTone(LinkQuality? quality) => switch (quality) {
    null => BadgeTone.neutral,
    LinkQuality.good => BadgeTone.ok,
    LinkQuality.fair => BadgeTone.warn,
    LinkQuality.poor => BadgeTone.bad,
  };
}

/// 运行设置卡片里的只读事实行（图标 + 短文案）。长度上限防止超长群组名
/// 在窄屏撑破 Wrap（Wrap 给子项无界宽度，Row 不会自行换行）。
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
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: c.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

/// 默认输出为蓝牙时的延迟提醒。开页检查一次，每次启停（设备可能切换）
/// 再检查一次；检测失败静默隐藏，绝不阻塞混音台。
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
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Dimens.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: c.sidebar,
                borderRadius: BorderRadius.circular(Dimens.radiusMd),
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
        ),
      ),
    );
  }
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({
    required this.source,
    required this.targetMs,
    required this.maxGapMs,
    required this.avgGapMs,
  });

  final SourceSnapshot source;
  final double targetMs;
  final double maxGapMs;
  final double avgGapMs;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final bridge = context.read<HarmonicBusBridge>();
    final s = context.watch<SettingsController>().strings;
    return HbCard(
      padding: const EdgeInsets.all(Dimens.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  source.name,
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(fontSize: 14, fontWeight: FontWeight.w700),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: Dimens.sm),
              StatusBadge(
                label: s.underrunsFmt.replaceFirst(
                  '{n}',
                  '${source.underruns}',
                ),
                tone: source.underruns > 0 ? BadgeTone.warn : BadgeTone.neutral,
              ),
              if (source.overruns > 0) ...[
                const SizedBox(width: Dimens.sm),
                StatusBadge(
                  label: s.overrunsFmt.replaceFirst(
                    '{n}',
                    '${source.overruns}',
                  ),
                  tone: BadgeTone.warn,
                ),
              ],
            ],
          ),
          const SizedBox(height: Dimens.sm),
          Wrap(
            spacing: Dimens.sm,
            runSpacing: 6,
            children: [_latencyBadge(s), _lossBadge(s), _bufferBadge(s)],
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
                    fontSize: 13,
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

  /// 展示启发：RTT 只是端到端延迟的一环，阈值远小于端到端目标
  /// （wired ≤50ms / wifi ≤90ms，见 docs/latency-budget.md）。
  StatusBadge _latencyBadge(Strings s) {
    final ms = source.rttMs;
    final tone = ms <= 30
        ? BadgeTone.ok
        : ms <= 80
        ? BadgeTone.warn
        : BadgeTone.bad;
    return StatusBadge(label: '${s.latency} ${fmtMs(ms)}', tone: tone);
  }

  /// 与顶部链路徽章同口径：阈值取自 `hb_bridge::api::quality::link_quality`
  /// （loss 0.5 % / 2 % 分档），避免同一来源两个徽章结论相反。
  StatusBadge _lossBadge(Strings s) {
    final pct = source.lossPct;
    final tone = pct <= 0.5
        ? BadgeTone.ok
        : pct <= 2
        ? BadgeTone.warn
        : BadgeTone.bad;
    return StatusBadge(label: '${s.loss} ${fmtPct(pct)}', tone: tone);
  }

  /// 水位徽章：偏离抖动目标水位越远越差。
  StatusBadge _bufferBadge(Strings s) {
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
