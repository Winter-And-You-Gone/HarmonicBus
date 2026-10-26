import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';

/// Role the user last opened. Persisted so a restart can land on the same
/// page instead of the role chooser (the receiver/capture choice is stable
/// per device in practice).
enum AppRole { capture, receive }

/// Persisted settings payload. Every field is nullable so a partial or
/// corrupt store still yields usable defaults instead of failing startup.
class SettingsData {
  const SettingsData({
    this.deviceName,
    this.jitterTier,
    this.locale,
    this.lastRole,
  });

  final String? deviceName;
  final JitterTier? jitterTier;
  final AppLocale? locale;
  final AppRole? lastRole;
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

  Future<SettingsData> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return SettingsData(
        deviceName: prefs.getString(_kDeviceName),
        jitterTier: _parseJitterTier(prefs.getString(_kJitterTier)),
        locale: _parseLocale(prefs.getString(_kLocale)),
        lastRole: _parseRole(prefs.getString(_kLastRole)),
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
    } on Object catch (error) {
      debugPrint('SettingsStore: save failed: $error');
    }
  }

  static JitterTier? _parseJitterTier(String? raw) => switch (raw) {
        'wired' => JitterTier.wired,
        'wifi' => JitterTier.wifi,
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
}
