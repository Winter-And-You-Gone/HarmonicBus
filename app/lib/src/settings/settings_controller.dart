import 'package:flutter/foundation.dart';

import '../bridge/api.dart';
import '../l10n/strings.dart';

/// 会话内设置（未持久化到磁盘；接 RealBridge 后随宿主配置存储一起做）。
class SettingsController extends ChangeNotifier {
  SettingsController();

  String _deviceName = 'HarmonicBus';
  JitterTier _jitterTier = JitterTier.wifi;
  AppLocale _locale = AppLocale.zh;

  String get deviceName => _deviceName;
  JitterTier get jitterTier => _jitterTier;
  AppLocale get locale => _locale;

  Strings get strings => Strings.of(_locale);

  set deviceName(String value) {
    if (value == _deviceName) return;
    _deviceName = value;
    notifyListeners();
  }

  set jitterTier(JitterTier value) {
    if (value == _jitterTier) return;
    _jitterTier = value;
    notifyListeners();
  }

  set locale(AppLocale value) {
    if (value == _locale) return;
    _locale = value;
    notifyListeners();
  }
}
