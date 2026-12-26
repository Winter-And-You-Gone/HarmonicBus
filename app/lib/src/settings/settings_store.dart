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
    this.autoReceiveOnLaunch,
    this.autoJitterMemoryMs,
    this.autoJitterMemorySavedAtMs,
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

  /// 启动 App 时自动启动接收端；null = false。
  final bool? autoReceiveOnLaunch;

  /// 自动档记忆的稳定目标缓冲水位（ms，范围 20–150）；仅自动档使用。
  final double? autoJitterMemoryMs;

  /// 自动档记忆水位的写入时间戳（epoch ms），用于 24h 过期淘汰。
  final int? autoJitterMemorySavedAtMs;
}

/// Abstraction for persisting sensitive settings (currently `groupPassword`).
///
/// The default path continues to use `shared_preferences` so existing installs
/// and tests work unchanged without adding unverified native plugins. A future
/// `flutter_secure_storage` adapter can implement this interface and be passed
/// to [SettingsStore], triggering one-shot migration out of plaintext prefs.
abstract class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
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
  const SettingsStore({this.secretStore});

  /// Optional dedicated store for secrets (`groupPassword`). When omitted,
  /// `groupPassword` stays in `shared_preferences` under [_kGroupPassword].
  final SecretStore? secretStore;

  static const _kDeviceName = 'settings.deviceName';
  static const _kJitterTier = 'settings.jitterTier';
  static const _kLocale = 'settings.locale';
  static const _kLastRole = 'settings.lastRole';
  static const _kGroupName = 'settings.groupName';
  static const _kGroupPassword = 'settings.groupPassword';
  static const _kCaptureDevice = 'settings.captureDevice';
  static const _kOutputDevice = 'settings.outputDevice';
  static const _kThemeMode = 'settings.themeMode';
  static const _kAutoReceiveOnLaunch = 'settings.autoReceiveOnLaunch';
  static const _kAutoJitterMemoryMs = 'settings.autoJitterMemoryMs';
  static const _kAutoJitterMemorySavedAtMs =
      'settings.autoJitterMemorySavedAtMs';

  Future<SettingsData> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final groupPassword = await _loadGroupPassword(prefs);
      return SettingsData(
        deviceName: prefs.getString(_kDeviceName),
        jitterTier: _parseJitterTier(prefs.getString(_kJitterTier)),
        locale: _parseLocale(prefs.getString(_kLocale)),
        lastRole: _parseRole(prefs.getString(_kLastRole)),
        groupName: prefs.getString(_kGroupName),
        groupPassword: groupPassword,
        captureDevice: prefs.getString(_kCaptureDevice),
        outputDevice: prefs.getString(_kOutputDevice),
        themeMode: _parseThemeMode(prefs.getString(_kThemeMode)),
        autoReceiveOnLaunch: prefs.getBool(_kAutoReceiveOnLaunch),
        autoJitterMemoryMs: prefs.getDouble(_kAutoJitterMemoryMs),
        autoJitterMemorySavedAtMs: prefs.getInt(_kAutoJitterMemorySavedAtMs),
      );
    } on Object catch (error) {
      debugPrint('SettingsStore: load failed: $error');
      return const SettingsData();
    }
  }

  Future<String?> _loadGroupPassword(SharedPreferences prefs) async {
    final store = secretStore;
    if (store == null) {
      return prefs.getString(_kGroupPassword);
    }
    final secret = await store.read(_kGroupPassword);
    if (secret != null) {
      return secret;
    }
    // One-shot migration: move legacy plaintext password into secretStore.
    final legacy = prefs.getString(_kGroupPassword);
    if (legacy != null && legacy.isNotEmpty) {
      await store.write(_kGroupPassword, legacy);
      await prefs.remove(_kGroupPassword);
      return legacy;
    }
    return null;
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
      final store = secretStore;
      if (store != null) {
        if (groupPassword == null || groupPassword.isEmpty) {
          await store.delete(_kGroupPassword);
        } else {
          await store.write(_kGroupPassword, groupPassword);
        }
        // Always clear legacy plaintext copy once a dedicated secret store is active.
        await prefs.remove(_kGroupPassword);
      } else if (groupPassword == null) {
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
      final autoReceive = data.autoReceiveOnLaunch;
      if (autoReceive == null) {
        await prefs.remove(_kAutoReceiveOnLaunch);
      } else {
        await prefs.setBool(_kAutoReceiveOnLaunch, autoReceive);
      }
    } on Object catch (error) {
      debugPrint('SettingsStore: save failed: $error');
    }
  }

  /// 单独落盘自动档记忆水位（节流写入，避免触碰密码等其他设置项）。
  Future<void> saveAutoJitterMemory({
    required double? targetMs,
    required int? savedAtMs,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (targetMs == null || savedAtMs == null) {
        await prefs.remove(_kAutoJitterMemoryMs);
        await prefs.remove(_kAutoJitterMemorySavedAtMs);
      } else {
        await prefs.setDouble(_kAutoJitterMemoryMs, targetMs);
        await prefs.setInt(_kAutoJitterMemorySavedAtMs, savedAtMs);
      }
    } on Object catch (error) {
      debugPrint('SettingsStore: saveAutoJitterMemory failed: $error');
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
