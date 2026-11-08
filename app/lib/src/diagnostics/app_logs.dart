import 'dart:io';

import 'package:flutter/foundation.dart';

import '../bridge/platform_channel.dart';

/// 应用日志：**写在软件自己的目录下**，Windows 是安装目录、Android 是应用私有目录。
///
/// 设计要点：
/// * **保留最近一天**：按天一个文件 `app-YYYY-MM-DD.log`，启动时与跨天时
///   把 24 小时之前的文件删掉，磁盘占用有上界；
/// * **目录优先级**：
///   - Windows：`Platform.resolvedExecutable` 的父目录（安装目录），对绿色版
///     （T:\HarmonicBus）和安装版都成立；装到 Program Files 时目录可能不可写，
///     这时退到 `%LOCALAPPDATA%\HarmonicBus\logs`。
///   - Android：`/sdcard/Android/data/<包名>/files/logs`（**外部私有目录**）——
///     App 无需权限即可写，且 adb pull / USB 文件传输能直接读，现场取证
///     不用 root、不用 debug 包；卸载即清理。外部存储不可用时退回应用内部
///     `files/logs`，再次是 `<cache>/logs`。
/// * **同步追加**：每秒一行，直接 append 不需要维持打开的文件句柄，进程被杀
///   也不会留下半截缓冲。
class AppLogs {
  AppLogs._();

  static const String _prefix = 'app-';
  static const String _suffix = '.log';

  /// 会写进日志目录的文件名前缀。除了本类的按天日志（`app-`），还有
  /// MetricsRecorder 落在同目录的每会话 CSV（`receiver-*.csv`，见
  /// bridge/metrics_log.dart）与可写性探针（`write-probe`，崩溃时可能残留）。
  /// 新增往这个目录写文件的代码必须把前缀加进来，否则 24h 清理兜不住，
  /// 磁盘占用会无界增长（2026-11-08 现场：CSV 永不清理）。
  static const List<String> _prunePrefixes = <String>[
    'app-',
    'receiver-',
    'write-probe',
  ];

  /// 保留窗口：只留最近一天。
  static const Duration retention = Duration(hours: 24);

  static Directory? _dir;
  static String? _dayKey;
  static bool _fallback = false;
  static bool _firstWriteConfirmed = false;

  /// Android 私有 files 目录（由 [init] 从平台通道取回；取不到为 null）。
  static String? _androidFilesDir;

  /// 启动时调用一次：Android 先问原生要 `files` 目录，再解析并建立日志目录，
  /// 顺手清掉超过 24 小时的旧文件。失败静默（日志绝不能影响主流程）。
  static Future<void> init() async {
    if (Platform.isAndroid) {
      try {
        _androidFilesDir = await androidFilesDir();
      } on Object catch (error) {
        debugPrint('AppLogs: androidFilesDir failed: $error');
      }
    }
    final dir = directory();
    if (dir != null) _prune(dir, DateTime.now());
    // 现场排查用：日志实际写到哪、是否退到了次选目录。
    debugPrint(
      'AppLogs: dir=${dir?.path} fallback=$_fallback '
      'file=${currentFilePath()}',
    );
  }

  /// 日志目录；拿不到可用目录时返回 null（调用方应静默降级）。
  static Directory? directory() {
    final cached = _dir;
    if (cached != null) return cached;
    _dir = _resolveDirectory();
    return _dir;
  }

  static Directory? _resolveDirectory() {
    final sep = Platform.pathSeparator;
    final candidates = <Directory>[];
    if (Platform.isWindows) {
      try {
        final exe = File(Platform.resolvedExecutable);
        final dir = exe.parent;
        candidates.add(Directory('${dir.path}${sep}logs'));
      } on Object {
        // 忽略：继续尝试下一候选。
      }
      final local = Platform.environment['LOCALAPPDATA'];
      if (local != null && local.isNotEmpty) {
        candidates.add(Directory('$local${sep}HarmonicBus${sep}logs'));
      }
    } else if (Platform.isAndroid) {
      // Android：优先原生给的 files 目录（持久私有目录），其次是
      // `Directory.systemTemp`（应用 cache）的父目录下的 files，
      // 最后退回 cache/logs。cache 可能被系统随时清掉，所以排在最后。
      final filesDir = _androidFilesDir;
      if (filesDir != null && filesDir.isNotEmpty) {
        candidates.add(Directory('$filesDir${sep}logs'));
      }
      try {
        final cache = Directory.systemTemp;
        final dataDir = cache.parent;
        candidates.add(Directory('${dataDir.path}${sep}files${sep}logs'));
      } on Object {
        // 忽略：继续尝试下一候选。
      }
      try {
        candidates.add(Directory('${Directory.systemTemp.path}${sep}logs'));
      } on Object {
        // 忽略：全部失败就当没有可用目录。
      }
    } else {
      // 其余平台（Linux/macOS/iOS）当前不在交付范围内。
      return null;
    }
    for (var i = 0; i < candidates.length; i++) {
      final candidate = candidates[i];
      try {
        candidate.createSync(recursive: true);
        // 真写一次验证可写：Program Files 下 createSync 可能"成功"但写入失败。
        final probe = File('${candidate.path}$sep.write-probe');
        probe.writeAsStringSync('ok');
        probe.deleteSync();
        _fallback = i > 0;
        return candidate;
      } on Object catch (error) {
        debugPrint('AppLogs: ${candidate.path} unusable: $error');
      }
    }
    return null;
  }

  /// 当前日志文件路径（`logs\app-YYYY-MM-DD.log`）。
  static String? currentFilePath() {
    final dir = directory();
    if (dir == null) return null;
    return '${dir.path}${Platform.pathSeparator}$_prefix${_dayStamp()}'
        '$_suffix';
  }

  /// 追加一行（自动带 `YYYY-MM-DD HH:mm:ss.SSS` 时间戳）。
  static void add(String message) {
    final dir = directory();
    if (dir == null) return;
    final now = DateTime.now();
    final day = _dayKeyOf(now);
    if (day != _dayKey) {
      _dayKey = day;
      _prune(dir, now);
    }
    final line =
        '${_stamp(now)} $message'
        '${Platform.lineTerminator}';
    try {
      File('${dir.path}${Platform.pathSeparator}$_prefix$day$_suffix')
          .writeAsStringSync(line, mode: FileMode.append, flush: true);
      if (!_firstWriteConfirmed) {
        _firstWriteConfirmed = true;
        // 只打一次：确认日志真的落盘了（Android 私有目录外部读不到，
        // 现场排查时这一行是"日志在用"的唯一证据）。
        debugPrint('AppLogs: first line written to ${currentFilePath()}');
      }
    } on Object catch (error) {
      // 写失败就停用，避免每秒抛一次。
      debugPrint('AppLogs: write failed, logging disabled: $error');
      _dir = null;
    }
  }

  /// 删掉超过 [retention] 的文件。公开出来便于测试与跨天调用。
  @visibleForTesting
  static void prune(Directory dir, DateTime now) => _prune(dir, now);

  static void _prune(Directory dir, DateTime now) {
    try {
      for (final entity in dir.listSync()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (!_prunePrefixes.any(name.startsWith)) continue;
        try {
          final age = now.difference(entity.statSync().modified);
          if (age > retention) entity.deleteSync();
        } on Object {
          // 单个文件删不掉不影响其它。
        }
      }
    } on Object catch (error) {
      debugPrint('AppLogs: prune failed: $error');
    }
  }

  /// 供界面显示：是否退到了次选目录（Windows 的 LOCALAPPDATA / Android 的 cache）。
  static bool get usingFallbackDirectory => _fallback;

  static String _dayKeyOf(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-'
      '${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';

  static String _dayStamp() => _dayKeyOf(DateTime.now());

  static String _stamp(DateTime t) {
    final day = _dayKeyOf(t);
    final hh = t.hour.toString().padLeft(2, '0');
    final mm = t.minute.toString().padLeft(2, '0');
    final ss = t.second.toString().padLeft(2, '0');
    final ms = t.millisecond.toString().padLeft(3, '0');
    return '$day $hh:$mm:$ss.$ms';
  }
}
