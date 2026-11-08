import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/diagnostics/app_logs.dart';

void main() {
  group('AppLogs', () {
    test('日志目录在软件安装目录下（不是 C 盘的用户目录）', () {
      final dir = AppLogs.directory();
      if (dir == null) {
        // 非 Windows 或都不可写时允许返回 null。
        return;
      }
      if (!AppLogs.usingFallbackDirectory) {
        final exeDir = File(Platform.resolvedExecutable).parent.path;
        expect(
          dir.path.toLowerCase().startsWith(exeDir.toLowerCase()),
          isTrue,
          reason: '首选应当是 exe 所在目录下的 logs\\，实际 ${dir.path}',
        );
      }
      // 文件名形如 app-YYYY-MM-DD.log
      final file = AppLogs.currentFilePath();
      expect(file, isNotNull);
      expect(
        RegExp(r'app-\d{4}-\d{2}-\d{2}\.log$').hasMatch(file!),
        isTrue,
        reason: '实际 $file',
      );
    });

    test('追加一行会落到当天的文件里，且带时间戳前缀', () {
      final dir = AppLogs.directory();
      if (dir == null) return;
      final file = AppLogs.currentFilePath()!;
      final before = File(file).existsSync()
          ? File(file).readAsLinesSync().length
          : 0;
      AppLogs.add('probe-line-${DateTime.now().microsecondsSinceEpoch}');
      final lines = File(file).readAsLinesSync();
      expect(lines.length, greaterThan(before));
      expect(lines.last, contains('probe-line-'));
      // YYYY-MM-DD HH:mm:ss.SSS 前缀
      expect(
        RegExp(r'^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} ')
            .hasMatch(lines.last),
        isTrue,
        reason: '实际 ${lines.last}',
      );
    });

    test('只保留最近一天：24 小时前的日志会被清掉', () {
      final tmp = Directory.systemTemp.createTempSync('hb-logs-test');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final old = File('${tmp.path}${Platform.pathSeparator}app-2020-01-01.log')
        ..writeAsStringSync('old');
      final fresh = File(
        '${tmp.path}${Platform.pathSeparator}app-2020-01-02.log',
      )..writeAsStringSync('fresh');
      // 把 old 的修改时间改到 25 小时前。
      old.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 25)),
      );

      AppLogs.prune(tmp, DateTime.now());

      expect(old.existsSync(), isFalse, reason: '超过 24 小时的应被删除');
      expect(fresh.existsSync(), isTrue, reason: '一天内的必须保留');
    });

    test('非本应用的日志文件不会被误删', () {
      final tmp = Directory.systemTemp.createTempSync('hb-logs-test2');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final other = File('${tmp.path}${Platform.pathSeparator}notes.txt')
        ..writeAsStringSync('keep me');
      other.setLastModifiedSync(
        DateTime.now().subtract(const Duration(days: 10)),
      );
      AppLogs.prune(tmp, DateTime.now());
      expect(other.existsSync(), isTrue);
    });

    test('超 24 小时的指标 CSV（receiver-*.csv）一并清理', () {
      final tmp = Directory.systemTemp.createTempSync('hb-logs-test3');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final staleCsv = File(
        '${tmp.path}${Platform.pathSeparator}receiver-20260101-000000.csv',
      )..writeAsStringSync('timestamp,elapsed_s\n');
      final freshCsv = File(
        '${tmp.path}${Platform.pathSeparator}receiver-20260102-000000.csv',
      )..writeAsStringSync('timestamp,elapsed_s\n');
      staleCsv.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 25)),
      );

      AppLogs.prune(tmp, DateTime.now());

      expect(staleCsv.existsSync(), isFalse, reason: '旧 CSV 必须被清理');
      expect(freshCsv.existsSync(), isTrue, reason: '一天内的 CSV 必须保留');
    });
  });
}
