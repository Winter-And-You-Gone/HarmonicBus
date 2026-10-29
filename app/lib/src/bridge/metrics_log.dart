import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'api.dart';

/// 接收端指标记录器：把 1 Hz 的每源统计写成 CSV，便于事后看 RTT/水位/
/// 溢出/欠载的波动。仅 Windows 启用（Android 的现场信息由诊断面板覆盖）；
/// 其他平台或文件创建失败时静默降级为 no-op，绝不影响音频主流程。
///
/// 文件位置：`%LOCALAPPDATA%\HarmonicBus\logs\receiver-YYYYMMDD-HHmmss.csv`
class MetricsRecorder {
  MetricsRecorder._(this.path, this._sink);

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
  static MetricsRecorder start({Directory? directory}) {
    if (!Platform.isWindows && directory == null) {
      return MetricsRecorder._(null, null);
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
  static Directory? logDirectory() {
    if (!Platform.isWindows) return null;
    final base = Platform.environment['LOCALAPPDATA'];
    if (base == null || base.isEmpty) return null;
    return Directory(
      '$base${Platform.pathSeparator}HarmonicBus'
      '${Platform.pathSeparator}logs',
    );
  }

  /// 记录一帧接收端快照（每源一行）。文件错误后自动停用。
  void record(ReceiverSnapshot snapshot) {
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

  /// 关闭文件；幂等。同步追加模式下没有需要收尾的缓冲。
  Future<void> stop() async {
    // 每行写入时已 flush 落盘，无需额外收尾。
  }
}
