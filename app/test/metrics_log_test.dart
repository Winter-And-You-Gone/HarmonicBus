import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/metrics_log.dart';

void main() {
  test('MetricsRecorder 写 CSV 表头与每源行', () async {
    final dir = await Directory.systemTemp.createTemp('hb_metrics_');
    addTearDown(() => dir.delete(recursive: true));

    final recorder = MetricsRecorder.start(directory: dir);
    expect(recorder.path, isNotNull);
    recorder.record(
      const ReceiverSnapshot(
        running: true,
        jitterTargetMs: 40,
        sources: [
          SourceSnapshot(
            streamId: 1,
            name: '客厅 PC',
            gainDb: 0,
            muted: false,
            levelDbfs: -12.5,
            bufferedMs: 40.2,
            jitterMs: 2.1,
            rttMs: 5.5,
            lossPct: 0.1,
            underruns: 2,
            overruns: 3,
            driftPpm: -12.0,
          ),
        ],
      ),
    );
    await recorder.stop();

    final text = await File(recorder.path!).readAsString();
    expect(
      text,
      contains(
        'timestamp,elapsed_s,stream_id,name,rtt_ms,jitter_ms,'
        'buffered_ms,loss_pct,underruns,overruns,drift_ppm,level_dbfs,'
        'max_gap_ms,avg_gap_ms',
      ),
    );
    expect(
      text,
      contains('1,"客厅 PC",5.50,2.10,40.20,0.100,2,3,-12.0,-12.50,0.0,0.0'),
    );
  });

  test('记录器失败时静默降级（不存在的目录）', () async {
    final recorder = MetricsRecorder.start(
      directory: Directory('Z:/definitely-not-a-real-path/hb'),
    );
    expect(recorder.path, isNull);
    // record/stop 均为 no-op，不应抛异常。
    recorder.record(ReceiverSnapshot.idle);
    await recorder.stop();
  });

  test('运行期间不 stop 也能读到已写入的行（IOSink 需显式 flush）', () async {
    final dir = await Directory.systemTemp.createTemp('hb_metrics_flush_');
    addTearDown(() => dir.delete(recursive: true));

    final recorder = MetricsRecorder.start(directory: dir);
    expect(recorder.path, isNotNull);
    recorder.record(
      const ReceiverSnapshot(
        running: true,
        jitterTargetMs: 40,
        sources: [
          SourceSnapshot(
            streamId: 7,
            name: '客厅 PC',
            gainDb: 0,
            muted: false,
            levelDbfs: -10,
            bufferedMs: 40,
            jitterMs: 2,
            rttMs: 5,
            lossPct: 0,
            underruns: 0,
            overruns: 0,
            driftPpm: 0,
          ),
        ],
      ),
    );
    // 模拟"会话仍在运行、用户去抓日志"：此时文件里必须已有数据行，
    // 不能只有表头（现场拿到过 135 字节空文件）。
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final text = await File(recorder.path!).readAsString();
    expect(text.split('\n').length, greaterThanOrEqualTo(3), reason: text);
    expect(text, contains('"客厅 PC"'));
    await recorder.stop();
  });
}
