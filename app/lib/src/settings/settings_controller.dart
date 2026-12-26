import 'package:flutter/foundation.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';
import 'settings_store.dart';

export 'settings_store.dart' show AppRole;

/// App settings, persisted through [SettingsStore] and loaded before the
/// first frame (`main` awaits [load]).
///
/// Jitter changes are pushed to the bridge immediately via
/// `setJitterTargetNow`; the engine stores the value and applies it when the
/// next receiver session starts (a running session keeps its watermark).
class SettingsController extends ChangeNotifier {
  factory SettingsController({
    required HarmonicBusBridge bridge,
    SettingsStore store = const SettingsStore(),
  }) => SettingsController._(bridge, store);

  SettingsController._(this._bridge, this._store);

  /// Device name used when the user cleared the field.
  static const defaultDeviceName = 'HarmonicBus';

  final HarmonicBusBridge _bridge;
  final SettingsStore _store;

  String _deviceName = defaultDeviceName;
  // 默认自适应档。
  //
  // 早期之所以不敢默认，是 2026-11-04 实测到 overruns 百万级、
  // underruns 同时增长。后来查清楚：**根本原因不在自适应**，
  // 而是鸿蒙 OHAudio 延迟模式传了错误枚举值（NORMAL=0 当成 LOW），
  // 导致播放回调一次要 92.9ms，比缓冲还长。修正后回调降到 5ms，
  // 真机验证：目标 20ms、水位 25–35ms、欠载 45 秒仅 +1。
  //
  // 自适应在这条 Wi-Fi 链路上选 ~20ms，比固定 40ms 省一半延迟而稳定性相当。
  JitterTier _jitterTier = JitterTier.auto;
  AppLocale _locale = AppLocale.zh;
  AppRole? _lastRole;
  String _groupName = '';
  String _groupPassword = '';
  String? _captureDevice;
  String? _outputDevice;
  AppThemeMode _themeMode = AppThemeMode.system;
  bool _autoReceiveOnLaunch = false;
  bool _loaded = false;

  /// Serializes writes so the last edit always wins even if the platform
  /// store completes out of order.
  Future<void> _saveChain = Future<void>.value();

  String get deviceName => _deviceName;

  /// Trimmed name with a non-empty fallback for bridge calls.
  String get effectiveDeviceName {
    final trimmed = _deviceName.trim();
    return trimmed.isEmpty ? defaultDeviceName : trimmed;
  }

  JitterTier get jitterTier => _jitterTier;
  AppLocale get locale => _locale;
  AppRole? get lastRole => _lastRole;

  /// 当前群组名（空串 = 默认群组）。
  String get groupName => _groupName;

  /// 群组口令（空串 = 群组不设密码）。
  String get groupPassword => _groupPassword;

  /// Trimmed group name for bridge calls ("" = 默认群组).
  String get effectiveGroupName => _groupName.trim();

  /// 采集源设备友好名；null = 系统默认设备（仅 Windows 有枚举入口）。
  String? get captureDevice => _captureDevice;

  /// 播放设备友好名；null = 系统默认设备（仅 Windows 有枚举入口）。
  String? get outputDevice => _outputDevice;

  /// 主题模式（默认跟随系统）。
  AppThemeMode get themeMode => _themeMode;

  /// 启动 App 时自动启动接收端（默认关闭，不破坏既有测试与预期）。
  bool get autoReceiveOnLaunch => _autoReceiveOnLaunch;

  Strings get strings => Strings.of(_locale);

  /// Loads persisted settings (idempotent). Failures/timeouts keep defaults;
  /// settings must never prevent the first frame.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final data = await _store.load().timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        debugPrint('SettingsController: load timed out; using defaults');
        return const SettingsData();
      },
    );
    final deviceName = data.deviceName;
    if (deviceName != null && deviceName.trim().isNotEmpty) {
      _deviceName = deviceName.trim();
    }
    if (data.jitterTier != null) _jitterTier = data.jitterTier!;
    if (data.locale != null) _locale = data.locale!;
    final groupName = data.groupName;
    if (groupName != null) _groupName = groupName;
    final groupPassword = data.groupPassword;
    if (groupPassword != null) _groupPassword = groupPassword;
    _captureDevice = _normalizeDevice(data.captureDevice);
    _outputDevice = _normalizeDevice(data.outputDevice);
    _lastRole = data.lastRole;
    if (data.themeMode != null) _themeMode = data.themeMode!;
    if (data.autoReceiveOnLaunch != null) {
      _autoReceiveOnLaunch = data.autoReceiveOnLaunch!;
    }
    _applyJitterTarget();
    notifyListeners();
  }

  set deviceName(String value) {
    if (value == _deviceName) return;
    _deviceName = value;
    notifyListeners();
    _scheduleSave();
  }

  set jitterTier(JitterTier value) {
    if (value == _jitterTier) return;
    _jitterTier = value;
    _applyJitterTarget();
    notifyListeners();
    _scheduleSave();
  }

  set locale(AppLocale value) {
    if (value == _locale) return;
    _locale = value;
    notifyListeners();
    _scheduleSave();
  }

  set themeMode(AppThemeMode value) {
    if (value == _themeMode) return;
    _themeMode = value;
    notifyListeners();
    _scheduleSave();
  }

  set autoReceiveOnLaunch(bool value) {
    if (value == _autoReceiveOnLaunch) return;
    _autoReceiveOnLaunch = value;
    notifyListeners();
    _scheduleSave();
  }

  set lastRole(AppRole? value) {
    if (value == _lastRole) return;
    _lastRole = value;
    notifyListeners();
    _scheduleSave();
  }

  set groupName(String value) {
    if (value == _groupName) return;
    _groupName = value;
    notifyListeners();
    _scheduleSave();
  }

  set groupPassword(String value) {
    if (value == _groupPassword) return;
    _groupPassword = value;
    notifyListeners();
    _scheduleSave();
  }

  /// 供 TextField.onChanged 直接引用（发送页内联口令输入）。
  void setGroupPassword(String value) => groupPassword = value;

  /// 采集设备；null/空白 = 系统默认设备。
  set captureDevice(String? value) {
    final device = _normalizeDevice(value);
    if (device == _captureDevice) return;
    _captureDevice = device;
    notifyListeners();
    _scheduleSave();
  }

  /// 播放设备；null/空白 = 系统默认设备。
  set outputDevice(String? value) {
    final device = _normalizeDevice(value);
    if (device == _outputDevice) return;
    _outputDevice = device;
    notifyListeners();
    _scheduleSave();
  }

  /// 供 Dropdown.onChanged 直接引用。
  void setCaptureDevice(String? value) => captureDevice = value;

  /// 供 Dropdown.onChanged 直接引用。
  void setOutputDevice(String? value) => outputDevice = value;

  /// 持久化的采集设备已不在枚举结果里（拔掉/改名）：回落到默认设备，
  /// 否则启动会拿着一个底层不认识的友好名失败。[devices] 为空说明本次
  /// 枚举没成功，此时不动用户选择。
  void reconcileCaptureDevice(List<String> devices) =>
      _reconcileDevice(devices, () => _captureDevice, (v) => captureDevice = v);

  /// 播放设备版本的 [reconcileCaptureDevice]。
  void reconcileOutputDevice(List<String> devices) =>
      _reconcileDevice(devices, () => _outputDevice, (v) => outputDevice = v);

  static void _reconcileDevice(
    List<String> devices,
    String? Function() read,
    void Function(String?) write,
  ) {
    final current = read();
    if (current == null || devices.isEmpty || devices.contains(current)) return;
    write(null);
  }

  /// Awaits all scheduled writes (tests / graceful shutdown).
  Future<void> flush() => _saveChain;

  void _applyJitterTarget() {
    try {
      _bridge.setJitterTargetNow(_jitterTier.targetMs);
    } on Object catch (error) {
      // Settings must stay usable even if the native bridge is unavailable.
      debugPrint('SettingsController: setJitterTargetNow failed: $error');
    }
  }

  void _scheduleSave() {
    final data = SettingsData(
      deviceName: _deviceName,
      jitterTier: _jitterTier,
      locale: _locale,
      lastRole: _lastRole,
      groupName: _groupName,
      groupPassword: _groupPassword,
      captureDevice: _captureDevice,
      outputDevice: _outputDevice,
      themeMode: _themeMode,
      autoReceiveOnLaunch: _autoReceiveOnLaunch,
    );
    _saveChain = _saveChain.then((_) => _store.save(data)).catchError((
      Object error,
    ) {
      debugPrint('SettingsController: save failed: $error');
    });
  }

  /// 空白设备名没有意义：统一折叠成 null（= 系统默认设备）。
  static String? _normalizeDevice(String? raw) {
    final trimmed = raw?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }
}
