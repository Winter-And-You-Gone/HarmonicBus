import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';

/// Role the user last opened. Persisted so a restart can land on the same
/// page instead of the role chooser (the receiver/capture choice is stable
/// per device in practice).
enum AppRole { capture, receive }

/// 主题模式：跟随系统 / 强制浅色 / 强制暗色。持久化的是枚举名，不存 int——
/// 以后插入新值不会把旧配置读错。
enum AppThemeMode { system, light, dark }

/// Persisted settings payload. Every field is nullable so a partial or
/// corrupt store still yields usable defaults instead of failing startup.
class SettingsData {
  const SettingsData({
    this.deviceName,
    this.jitterTier,
    this.locale,
    this.lastRole,
    this.groupName,
    this.groupPassword,
    this.captureDevice,
    this.outputDevice,
    this.themeMode,
  });

  final String? deviceName;
  final JitterTier? jitterTier;
  final AppLocale? locale;
  final AppRole? lastRole;

  /// 群组名；null/空 = 默认群组。
  final String? groupName;

  /// 群组口令；null/空 = 群组不设密码。只用于计算应答，不上网传输。
  final String? groupPassword;

  /// 采集源设备友好名；null/空 = 系统默认设备（仅 Windows 可选）。
  final String? captureDevice;

  /// 播放设备友好名；null/空 = 系统默认设备（仅 Windows 可选）。
  final String? outputDevice;

  /// 主题模式；null = 跟随系统。
  final AppThemeMode? themeMode;
}

/// Settings persistence boundary.
///
/// `shared_preferences` is used instead of a hand-rolled JSON file: it is the
/// official federated plugin, already supports both targets this app ships
/// (Windows registry-backed file, Android SharedPreferences XML), and its
/// in-memory test double lets widget tests exercise the real controller path
/// without touching disk. All failures degrade to defaults — settings must
/// never prevent the app from starting.
class SettingsStore {
  const SettingsStore();

  static const _kDeviceName = 'settings.deviceName';
  static const _kJitterTier = 'settings.jitterTier';
  static const _kLocale = 'settings.locale';
  static const _kLastRole = 'settings.lastRole';
  static const _kGroupName = 'settings.groupName';
  static const _kGroupPassword = 'settings.groupPassword';
  static const _kCaptureDevice = 'settings.captureDevice';
  static const _kOutputDevice = 'settings.outputDevice';
  static const _kThemeMode = 'settings.themeMode';

  Future<SettingsData> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return SettingsData(
        deviceName: prefs.getString(_kDeviceName),
        jitterTier: _parseJitterTier(prefs.getString(_kJitterTier)),
        locale: _parseLocale(prefs.getString(_kLocale)),
        lastRole: _parseRole(prefs.getString(_kLastRole)),
        groupName: prefs.getString(_kGroupName),
        groupPassword: prefs.getString(_kGroupPassword),
        captureDevice: prefs.getString(_kCaptureDevice),
        outputDevice: prefs.getString(_kOutputDevice),
        themeMode: _parseThemeMode(prefs.getString(_kThemeMode)),
      );
    } on Object catch (error) {
      debugPrint('SettingsStore: load failed: $error');
      return const SettingsData();
    }
  }

  Future<void> save(SettingsData data) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final deviceName = data.deviceName;
      if (deviceName == null) {
        await prefs.remove(_kDeviceName);
      } else {
        await prefs.setString(_kDeviceName, deviceName);
      }
      final jitterTier = data.jitterTier;
      if (jitterTier == null) {
        await prefs.remove(_kJitterTier);
      } else {
        await prefs.setString(_kJitterTier, jitterTier.name);
      }
      final locale = data.locale;
      if (locale == null) {
        await prefs.remove(_kLocale);
      } else {
        await prefs.setString(_kLocale, locale.name);
      }
      final lastRole = data.lastRole;
      if (lastRole == null) {
        await prefs.remove(_kLastRole);
      } else {
        await prefs.setString(_kLastRole, lastRole.name);
      }
      final groupName = data.groupName;
      if (groupName == null) {
        await prefs.remove(_kGroupName);
      } else {
        await prefs.setString(_kGroupName, groupName);
      }
      final groupPassword = data.groupPassword;
      if (groupPassword == null) {
        await prefs.remove(_kGroupPassword);
      } else {
        await prefs.setString(_kGroupPassword, groupPassword);
      }
      final themeMode = data.themeMode;
      if (themeMode == null) {
        await prefs.remove(_kThemeMode);
      } else {
        await prefs.setString(_kThemeMode, themeMode.name);
      }
      final captureDevice = data.captureDevice;
      if (captureDevice == null) {
        await prefs.remove(_kCaptureDevice);
      } else {
        await prefs.setString(_kCaptureDevice, captureDevice);
      }
      final outputDevice = data.outputDevice;
      if (outputDevice == null) {
        await prefs.remove(_kOutputDevice);
      } else {
        await prefs.setString(_kOutputDevice, outputDevice);
      }
    } on Object catch (error) {
      debugPrint('SettingsStore: save failed: $error');
    }
  }

  static JitterTier? _parseJitterTier(String? raw) => switch (raw) {
    'auto' => JitterTier.auto,
    'wired' => JitterTier.wired,
    'wifi' => JitterTier.wifi,
    'stable' => JitterTier.stable,
    _ => null,
  };

  static AppLocale? _parseLocale(String? raw) => switch (raw) {
    'zh' => AppLocale.zh,
    'en' => AppLocale.en,
    _ => null,
  };

  static AppRole? _parseRole(String? raw) => switch (raw) {
    'capture' => AppRole.capture,
    'receive' => AppRole.receive,
    _ => null,
  };

  static AppThemeMode? _parseThemeMode(String? raw) => switch (raw) {
    'system' => AppThemeMode.system,
    'light' => AppThemeMode.light,
    'dark' => AppThemeMode.dark,
    _ => null,
  };
}
