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
  }) =>
      SettingsController._(bridge, store);

  SettingsController._(this._bridge, this._store);

  /// Device name used when the user cleared the field.
  static const defaultDeviceName = 'HarmonicBus';

  final HarmonicBusBridge _bridge;
  final SettingsStore _store;

  String _deviceName = defaultDeviceName;
  JitterTier _jitterTier = JitterTier.wifi;
  AppLocale _locale = AppLocale.zh;
  AppRole? _lastRole;
  String _groupName = '';
  String _groupPassword = '';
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
    _lastRole = data.lastRole;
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
    );
    _saveChain = _saveChain.then((_) => _store.save(data)).catchError((Object error) {
      debugPrint('SettingsController: save failed: $error');
    });
  }
}
