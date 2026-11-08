import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../diagnostics/app_logs.dart';

import 'api.dart';

/// 接收端指标记录器：把 1 Hz 的每源统计落盘，便于事后看 RTT/水位/欠载的波动。
///
/// * Windows：写独立的 CSV（`receiver-YYYYMMDD-HHmmss.csv`，同 AppLogs 目录）。
/// * Android 等移动端：没有 CSV 消费方，改为**每秒一行文本**追加到 AppLogs 的
///   按天日志里（同样只保留最近 24 小时），与发送端诊断行同一份文件，便于一起抓。
///
/// 任何平台创建/写入失败都静默降级为 no-op，绝不影响音频主流程。
/// （2026-11-08 补：此前只在 Windows 启用，安卓接收端完全没有指标记录。）
class MetricsRecorder {
  MetricsRecorder._(this.path, this._sink, {this._logMode = false});

  /// 当前日志文件路径；no-op 实例为 null。
  final String? path;

  /// 追加写句柄。用 `writeAsStringSync(append: true)` 而不是 `IOSink`：
  /// IOSink 有缓冲且 `flush()` 不可并发（会抛 "StreamSink is bound to a
  /// stream"），现场表现为会话运行期间文件只有表头。1 Hz 同步追加一行
  /// （几十字节）的开销可忽略，换来的是"随时可抓"。
  final File? _sink;
  final DateTime _started = DateTime.now();
  bool _failed = false;

  /// 启动记录器；Windows 之外返回 no-op。目录可用 [logDirectory] 查询。
  /// 日志模式：没有 CSV 文件句柄，record() 往 AppLogs 写一行文本。
  final bool _logMode;

  static MetricsRecorder start({Directory? directory}) {
    if (!Platform.isWindows && directory == null) {
      // 移动端：走 AppLogs（按天文件，24h 保留）。
      AppLogs.add(
        'rx metrics start (columns: src name rtt jitter buf loss under over '
        'drift lvl gapMax gapAvg)',
      );
      return MetricsRecorder._(null, null, logMode: true);
    }
    try {
      final dir = directory ?? logDirectory();
      if (dir == null) return MetricsRecorder._(null, null);
      dir.createSync(recursive: true);
      final now = DateTime.now();
      final stamp =
          '${now.year.toString().padLeft(4, '0')}'
          '${now.month.toString().padLeft(2, '0')}'
          '${now.day.toString().padLeft(2, '0')}-'
          '${now.hour.toString().padLeft(2, '0')}'
          '${now.minute.toString().padLeft(2, '0')}'
          '${now.second.toString().padLeft(2, '0')}';
      final file = File(
        '${dir.path}${Platform.pathSeparator}receiver-$stamp.csv',
      );
      file.writeAsStringSync(
        'timestamp,elapsed_s,stream_id,name,rtt_ms,jitter_ms,buffered_ms,'
        'loss_pct,underruns,overruns,drift_ppm,level_dbfs,max_gap_ms,'
        'avg_gap_ms\n',
        flush: true,
      );
      return MetricsRecorder._(file.path, file);
    } on Object catch (error) {
      debugPrint('MetricsRecorder: disabled ($error)');
      return MetricsRecorder._(null, null);
    }
  }

  /// 日志目录（Windows：%LOCALAPPDATA%\HarmonicBus\logs）；不可用时 null。
  /// 指标 CSV 与诊断日志同目录：软件安装目录下的 logs\（不落 C 盘）。
  static Directory? logDirectory() => AppLogs.directory();

  /// 记录一帧接收端快照（每源一行）。文件错误后自动停用。
  void record(ReceiverSnapshot snapshot) {
    if (_logMode) {
      _recordToLog(snapshot);
      return;
    }
    final sink = _sink;
    if (sink == null || _failed) return;
    try {
      final now = DateTime.now();
      final elapsed = now.difference(_started).inMilliseconds / 1000.0;
      final buf = StringBuffer();
      for (final s in snapshot.sources) {
        buf.writeln(
          '${now.toIso8601String()},${elapsed.toStringAsFixed(1)},'
          '${s.streamId},"${s.name.replaceAll('"', '""')}",'
          '${s.rttMs.toStringAsFixed(2)},${s.jitterMs.toStringAsFixed(2)},'
          '${s.bufferedMs.toStringAsFixed(2)},${s.lossPct.toStringAsFixed(3)},'
          '${s.underruns},${s.overruns},${s.driftPpm.toStringAsFixed(1)},'
          '${s.levelDbfs.toStringAsFixed(2)},'
          '${snapshot.maxArrivalGapMs.toStringAsFixed(1)},'
          '${snapshot.avgArrivalGapMs.toStringAsFixed(1)}',
        );
      }
      if (buf.isEmpty) return;
      // 同步追加 + flush：会话运行期间随时可抓（不需要先停止接收）。
      // 用 File 而不是 IOSink —— 后者有缓冲，且 flush() 不可并发。
      sink.writeAsStringSync(
        buf.toString(),
        mode: FileMode.append,
        flush: true,
      );
    } on Object catch (error) {
      _failed = true;
      debugPrint('MetricsRecorder: write failed, disabled ($error)');
    }
  }

  /// 移动端每秒一行的文本格式（纯函数，便于单测）。
  ///
  /// 字段顺序固定，`src=` 前缀便于 grep；名字里的引号转义为 ''。
  static String formatLogLine(SourceSnapshot s, ReceiverSnapshot snapshot) =>
      'rx src=${s.streamId} "${s.name.replaceAll('"', '""')}" '
      'rtt=${s.rttMs.toStringAsFixed(1)} '
      'jitter=${s.jitterMs.toStringAsFixed(1)} '
      'buf=${s.bufferedMs.toStringAsFixed(1)} '
      'loss=${s.lossPct.toStringAsFixed(2)} '
      // muted 必须记：接收端电平是**增益前**测的，被静音时 lvl 仍正常，
      // 没有这个字段就无法区分"没声音"是静音还是没数据（2026-11-08 排查）。
      'muted=${s.muted} '
      'under=${s.underruns} over=${s.overruns} '
      'drift=${s.driftPpm.toStringAsFixed(0)} '
      'lvl=${s.levelDbfs.toStringAsFixed(1)} '
      'gapMax=${snapshot.maxArrivalGapMs.toStringAsFixed(0)} '
      'gapAvg=${snapshot.avgArrivalGapMs.toStringAsFixed(1)} '
      // 区分「网络断档」与「我们自己的接收线程被卡住」：ping 干净而 gapMax 大
      // 时，看这个值——大就是宿主侧出队延迟（2026-11-08 排查）。
      'ingress=${snapshot.maxIngressMs.toStringAsFixed(1)}';

  /// 移动端：每秒一行写进 AppLogs（`src=` 前缀便于 grep）。
  void _recordToLog(ReceiverSnapshot snapshot) {
    if (_failed) return;
    try {
      for (final s in snapshot.sources) {
        AppLogs.add(formatLogLine(s, snapshot));
      }
    } on Object catch (error) {
      _failed = true;
      debugPrint('MetricsRecorder: log mode failed, disabled ($error)');
    }
  }

  /// 关闭文件；幂等。同步追加模式下没有需要收尾的缓冲。
  Future<void> stop() async {
    // 每行写入时已 flush 落盘，无需额外收尾。
  }
}
