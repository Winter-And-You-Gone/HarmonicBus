import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/diagnostics/diagnostics_log.dart';

void main() {
  test('环形缓冲保留最新行并可清空', () {
    final log = DiagnosticsLog.instance..clear();
    for (var i = 0; i < 300; i++) {
      log.add('line $i');
    }
    expect(log.lines.length, 240);
    expect(log.lines.last, contains('line 299'));
    expect(log.lines.first, contains('line 60'));
    expect(log.tail(2).split('\n').length, 2);
    log.clear();
    expect(log.lines, isEmpty);
    expect(log.tail(5), isEmpty);
  });

  test('每行带时间戳前缀', () {
    final log = DiagnosticsLog.instance..clear();
    log.add('hello');
    expect(
      log.lines.single,
      matches(RegExp(r'^\d{2}:\d{2}:\d{2}\.\d{3} hello$')),
    );
  });
}
