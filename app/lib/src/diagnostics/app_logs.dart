import 'dart:io';

import 'package:flutter/foundation.dart';

/// 应用日志：**写在软件安装目录下**（`<exe 所在目录>\logs`），不落 C 盘。
///
/// 设计要点：
/// * **保留最近一天**：按天一个文件 `app-YYYY-MM-DD.log`，启动时与跨天时
///   把 24 小时之前的文件删掉，磁盘占用有上界；
/// * **安装目录优先**：`Platform.resolvedExecutable` 的父目录就是安装目录，
///   对绿色版（T:\HarmonicBus）和安装版都成立。装到 Program Files 时目录
///   可能不可写，这时退到 `%LOCALAPPDATA%\HarmonicBus\logs`，并在日志里
///   记一行说明——绝不因为写日志失败影响主流程；
/// * **同步追加**：每秒一行，直接 append 不需要维持打开的文件句柄，进程被杀
///   也不会留下半截缓冲。
class AppLogs {
  AppLogs._();

  static const String _prefix = 'app-';
  static const String _suffix = '.log';

  /// 保留窗口：只留最近一天。
  static const Duration retention = Duration(hours: 24);

  static Directory? _dir;
  static String? _dayKey;
  static bool _fallback = false;

  /// 日志目录；拿不到可用目录时返回 null（调用方应静默降级）。
  static Directory? directory() {
    final cached = _dir;
    if (cached != null) return cached;
    _dir = _resolveDirectory();
    return _dir;
  }

  static Directory? _resolveDirectory() {
    if (!Platform.isWindows) {
      // 非桌面平台没有"安装目录"概念，也不在本次需求范围内。
      return null;
    }
    final candidates = <Directory>[];
    try {
      final exe = File(Platform.resolvedExecutable);
      final dir = exe.parent;
      candidates.add(Directory('${dir.path}${Platform.pathSeparator}logs'));
    } on Object {
      // 忽略：继续尝试下一候选。
    }
    final local = Platform.environment['LOCALAPPDATA'];
    if (local != null && local.isNotEmpty) {
      candidates.add(
        Directory(
          '$local${Platform.pathSeparator}HarmonicBus'
          '${Platform.pathSeparator}logs',
        ),
      );
    }
    for (var i = 0; i < candidates.length; i++) {
      final candidate = candidates[i];
      try {
        candidate.createSync(recursive: true);
        // 真写一次验证可写：Program Files 下 createSync 可能"成功"但写入失败。
        final probe = File(
          '${candidate.path}${Platform.pathSeparator}.write-probe',
        );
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
        if (!name.startsWith(_prefix)) continue;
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

  /// 供界面显示：是否退到了 LOCALAPPDATA。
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
