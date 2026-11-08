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
  test('移动端日志行格式：字段齐全且可 grep', () {
    // 安卓/HarmonyOS 没有 CSV 消费方，接收端每秒写一行文本进 AppLogs。
    // 这里锁住字段顺序与格式，避免以后改坏导致现场抓不到关键指标。
    const source = SourceSnapshot(
      streamId: 2,
      name: '客厅 "PC"',
      gainDb: 0,
      muted: false,
      levelDbfs: -25.4,
      bufferedMs: 21.7,
      jitterMs: 8.2,
      rttMs: 4.5,
      lossPct: 0.12,
      underruns: 1,
      overruns: 0,
      driftPpm: -18.0,
    );
    const snapshot = ReceiverSnapshot(
      running: true,
      jitterTargetMs: 40,
      sources: [source],
      maxArrivalGapMs: 37,
      avgArrivalGapMs: 8.6,
    );

    final line = MetricsRecorder.formatLogLine(source, snapshot);
    expect(line.startsWith('rx src=2 '), isTrue, reason: line);
    expect(line, contains('rtt=4.5'));
    expect(line, contains('jitter=8.2'));
    expect(line, contains('buf=21.7'));
    expect(line, contains('loss=0.12'));
    // 静音状态必须落盘：电平是增益前测的，被静音时看不出异常
    expect(line, contains('muted=false'));
    expect(line, contains('under=1'));
    expect(line, contains('over=0'));
    expect(line, contains('drift=-18'));
    expect(line, contains('lvl=-25.4'));
    expect(line, contains('gapMax=37'));
    expect(line, contains('gapAvg=8.6'));
    expect(line, contains('ingress='));
    // 名字里的引号要转义，避免污染日志解析
    expect(line, contains('"""'));
  });
}
