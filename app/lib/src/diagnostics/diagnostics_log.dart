import 'dart:async';

import 'app_logs.dart';

/// 内存诊断日志（不落盘）：采集端每秒一行关键指标，供现场截图/复制。
///
/// `dt` 是距上一行的时间间隔：正常约 1.00s；若整行明显变长（>1.2s），
/// 说明 Dart 定时器被系统冻结/限流（ROM 后台冻结），而不是网络抖动。
/// 环形缓冲固定容量，超过后丢最旧的行；进程退出即清空。
class DiagnosticsLog {
  DiagnosticsLog._();

  static final DiagnosticsLog instance = DiagnosticsLog._();

  static const int _capacity = 240;
  final List<String> _lines = [];
  final StreamController<List<String>> _ctrl =
      StreamController<List<String>>.broadcast();
  DateTime? _lastAt;

  /// 当前全部行（最旧 → 最新）的只读快照流。
  Stream<List<String>> get stream => _ctrl.stream;

  List<String> get lines => List<String>.unmodifiable(_lines);

  /// 追加一行；自动加 `HH:mm:ss.S dt=..` 前缀。
  void add(String message) {
    final now = DateTime.now();
    final dt = _lastAt == null
        ? 0.0
        : now.difference(_lastAt!).inMilliseconds / 1000.0;
    _lastAt = now;
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    final ms = now.millisecond.toString().padLeft(3, '0');
    final gap = dt == 0.0 ? '' : ' dt=${dt.toStringAsFixed(2)}';
    final slow = dt > 1.2 ? ' !!GAP' : '';
    final line = '$hh:$mm:$ss.$ms$gap$slow $message';
    _lines.add(line);
    // 桌面端同时落盘：写在软件安装目录的 logs\ 下，只保留最近一天。
    // 写失败由 AppLogs 内部静默停用，不影响这里的内存日志。
    AppLogs.add(line);
    if (_lines.length > _capacity) {
      _lines.removeRange(0, _lines.length - _capacity);
    }
    if (!_ctrl.isClosed) _ctrl.add(List<String>.unmodifiable(_lines));
  }

  void clear() {
    _lines.clear();
    _lastAt = null;
    if (!_ctrl.isClosed) _ctrl.add(const []);
  }

  /// 最近 [n] 行，拼成可直接复制的文本。
  String tail(int n) {
    final start = _lines.length > n ? _lines.length - n : 0;
    return _lines.sublist(start).join('\n');
  }
}
