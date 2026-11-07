import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../bridge/api.dart';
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

/// 接收端混音台：每源电平/增益/静音与延迟·丢包·水位·欠载徽章。
///
/// 2026-11-01 起**常开**：进入页面即自动开始接收，不再需要先点「开始接收」。
/// 设备列表在上方（接收端设备列表），勾选谁就收谁的音频。仍然保留停止/开始
/// 按钮，因为用户可能需要临时掐断全部接收（例如接电话）。
/// 接收端是否在进入页面时自动开始接收。
///
/// **2026-11-04 改为 false**：之前是常开（`true`），用户反馈「一打开就在接收」
/// 不符合预期——它会静默占住 UDP 46001、并在用户没准备好时
/// 就开始收音频。现在需要用户点一下「开始接收」。
///
/// 保留这个开关而不直接删掉自动启动逻辑：test 里有需要常开的用例，
/// 且将来若要做「记住上次的启动意愿」也从这里走。
bool receiverAutoStartDefault = false;

/// lutter test 会在编译期注入 FLUTTER_TEST=true（--dart-define）。
/// 这是唯一对所有测试文件都生效的判定方式，不依赖任何测试夹具。
bool get isFlutterTestRun =>
    WidgetsBinding.instance.runtimeType.toString().contains('Test');

/// 设备列表的轮询间隔。测试里设为 null 关闭轮询：Timer.periodic 会让
/// pumpAndSettle 永远等不到静止（每 2 秒一次 setState）。
Duration? get receiverDevicePollInterval =>
    isFlutterTestRun ? null : const Duration(seconds: 2);

class ReceiverPage extends StatefulWidget {
  const ReceiverPage({super.key, this.autoStart = true});

  /// True = 进入页面即开始接收（常开）。生产恒为 true；测试可传 false，
  /// 以保持旧的「先停着、由用例显式启动」语义。
  final bool autoStart;

  static const routeName = '/receiver';

  @override
  State<ReceiverPage> createState() => _ReceiverPageState();
}

class _ReceiverPageState extends State<ReceiverPage> {
  /// 自动启动只尝试一次：失败时不要每帧重试（用户会看到错误提示并可手动重试）。
  bool _autoStartTried = false;

  @override
  void initState() {
    super.initState();
    // 常开：首帧后启动。放在 post-frame 里是因为要读 Provider。
    if (widget.autoStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _autoStart());
    }
  }

  Future<void> _autoStart() async {
    if (_autoStartTried || !mounted) return;
    _autoStartTried = true;
    final bridge = context.read<HarmonicBusBridge>();
    final settings = context.read<SettingsController>();
    // 已经在跑（例如从别的页面切回来）就不要重复启动。
    if (bridge.receiverRunning) return;
    try {
      await bridge.startReceiver(
        deviceName: settings.effectiveDeviceName,
        jitterTier: settings.jitterTier,
        group: settings.effectiveGroupName,
        password: settings.groupPassword,
        outputDevice: settings.outputDevice,
      );
    } on Object catch (error) {
      // 自动启动失败不弹窗打断用户；快照仍是 stopped，用户可手动点开始。
      debugPrint('ReceiverPage: auto start failed: $error');
    }
  }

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
            // 设备列表（2026-11-01）：接收端常开，先把"谁可以发给我"摆出来。
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                Dimens.lg,
                Dimens.lg,
                Dimens.lg,
                0,
              ),
              sliver: SliverToBoxAdapter(
                child: _DeviceListCard(sessionRunning: rs.running),
              ),
            ),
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
    // 自适应时展示引擎当前选中的值（取各源实测均值，
    // 没有源时退回起烋）；固定档仍用设定值。
    final autoTier = settings.jitterTier == JitterTier.auto;
    final liveTargets = widget.snapshot.sources
        .map((x) => x.targetMs)
        .where((x) => x > 0);
    // 自适应档且已有源：用引擎实时值；
    // 自适应档尚未开始 / 尚无源：用起烋值 20（与 Rust AUTO_START_MS 一致）；
    // 固定档：用设定值。
    final double targetMs;
    if (autoTier) {
      targetMs = liveTargets.isNotEmpty
          ? liveTargets.reduce((a, b) => a + b) / liveTargets.length
          : (running ? widget.snapshot.jitterTargetMs : 20.0);
    } else {
      targetMs = widget.snapshot.jitterTargetMs;
    }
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
              // 三档分段控件需要更宽的下限：压窄会变成
              // 「有…」「Wi-…」「稳…」（用户 2026-11-04 截图）。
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
                        // 自适应档把它当前选中的毫秒直接标出来，
                        // 否则用户看不出“自动”到底选了多少。
                        label: s.autoTier,
                        subLabel: autoTier
                            ? '${targetMs.toStringAsFixed(0)} ms'
                            : null,
                        selected: settings.jitterTier == JitterTier.auto,
                      ),
                    ),
                    ButtonSegment(
                      value: JitterTier.wired,
                      label: HbSegmentChip(
                        label: s.wired,
                        subLabel: '15 ms',
                        selected: settings.jitterTier == JitterTier.wired,
                      ),
                    ),
                    ButtonSegment(
                      value: JitterTier.wifi,
                      label: HbSegmentChip(
                        label: s.wifi,
                        subLabel: '40 ms',
                        selected: settings.jitterTier == JitterTier.wifi,
                      ),
                    ),
                    ButtonSegment(
                      value: JitterTier.stable,
                      label: HbSegmentChip(
                        label: s.stable,
                        subLabel: '85 ms',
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

/// 接收端设备列表（2026-11-01）。
///
/// 接收端常开：进入页面即开始监听，这里展示"谁可以发给我"，每台设备可单独
/// 勾选，另有一个「全部接收」开关放行所有已知与之后新出现的设备。
///
/// 勾选状态按**设备名**持久化，改名即失效（用户裁定）。勾选=允许它接入；
/// 勾上的同时会对它发邀请（接收端主动叫它连过来），否则设备自己不知道要连。
class _DeviceListCard extends StatefulWidget {
  const _DeviceListCard({required this.sessionRunning});

  /// 会话是否在跑：只有跑起来才需要轮询设备列表。
  final bool sessionRunning;

  @override
  State<_DeviceListCard> createState() => _DeviceListCardState();
}

class _DeviceListCardState extends State<_DeviceListCard> {
  static const _store = SenderSelectionStore();

  List<DiscoveredSender> _senders = const [];
  bool _acceptAll = true;
  Set<String> _selected = {};
  Set<String> _invite = {};
  Timer? _poll;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadPrefs());
    _syncPolling();
  }

  @override
  void didUpdateWidget(_DeviceListCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 会话启动/停止时才切换轮询：没有会话就没有列表可刷，也避免在 widget
    // 测试里留下 pending 定时器。
    if (oldWidget.sessionRunning != widget.sessionRunning) _syncPolling();
  }

  void _syncPolling() {
    final interval = receiverDevicePollInterval;
    if (widget.sessionRunning && interval != null) {
      _poll ??= Timer.periodic(interval, (_) => _refresh());
    } else {
      _poll?.cancel();
      _poll = null;
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _loadPrefs() async {
    final saved = await _store.load();
    if (!mounted) return;
    setState(() {
      _acceptAll = saved.acceptAll;
      _selected = saved.selected.toSet();
      _invite = saved.invite.toSet();
      _loaded = true;
    });
    await _refresh();
  }

  Future<void> _refresh() async {
    final bridge = context.read<HarmonicBusBridge>();
    List<DiscoveredSender> senders;
    try {
      senders = await bridge.receiverSenders();
    } on Object {
      senders = const [];
    }
    if (!mounted) return;
    setState(() => _senders = senders);
    await _apply(bridge);
  }

  /// 把当前勾选推给 Rust：准入策略 + 邀请目标。
  Future<void> _apply(HarmonicBusBridge bridge) async {
    // 只有当前真的在播报的设备才能被邀请（离线设备先勾着，等它回来）。
    final live = _senders.where((s) => !s.stale).map((s) => s.name).toSet();
    final invite = _invite.where(live.contains).toList();
    try {
      await bridge.setReceiverSelection(
        acceptAll: _acceptAll,
        names: _selected.toList(),
        invite: invite,
      );
    } on Object {
      // 会话还没起来时调用会被忽略，下一轮再推。
    }
  }

  Future<void> _toggleAcceptAll(bool value) async {
    setState(() => _acceptAll = value);
    await _store.saveAcceptAll(value);
    if (!mounted) return;
    await _apply(context.read<HarmonicBusBridge>());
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
    await _apply(context.read<HarmonicBusBridge>());
  }

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final s = context.watch<SettingsController>().strings;
    return HbCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  s.receiverDevicesTitle,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              // 全部接收：一键放行所有已知与之后新出现的设备。
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    s.receiverAcceptAll,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(width: Dimens.sm),
                  Switch(
                    key: const Key('receiver.acceptAll'),
                    value: _acceptAll,
                    onChanged: _loaded ? _toggleAcceptAll : null,
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: Dimens.xs),
          if (_senders.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: Dimens.sm),
              child: Text(
                s.receiverNoSenders,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: c.textTertiary),
              ),
            )
          else
            for (final sender in _senders)
              _SenderRow(
                sender: sender,
                // 全部接收时勾选框统一显示为开（实际准入由 acceptAll 决定）。
                checked: _acceptAll || _selected.contains(sender.name),
                enabled: !_acceptAll && _loaded,
                onChanged: (v) => _toggleDevice(sender.name, v),
              ),
        ],
      ),
    );
  }
}

class _SenderRow extends StatelessWidget {
  const _SenderRow({
    required this.sender,
    required this.checked,
    required this.enabled,
    required this.onChanged,
  });

  final DiscoveredSender sender;
  final bool checked;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final s = context.watch<SettingsController>().strings;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Checkbox(
            key: Key('receiver.sender.${sender.name}'),
            value: checked,
            onChanged: enabled ? (v) => onChanged(v ?? false) : null,
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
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
                  sender.stale
                      ? '${sender.host} · ${s.deviceMaybeOffline}'
                      : sender.host,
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
    );
  }
}
