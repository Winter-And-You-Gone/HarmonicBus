import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/l10n/strings.dart';
import 'package:harmonic_bus/src/util/start_error.dart';

/// 启动失败 → 人话映射（端口/设备/地址/平台/兜底）。
void main() {
  test('接收端：控制端口、音频端口、输出设备', () {
    expect(
      describeBridgeError(
        Strings.zh,
        Exception('bind control TCP 0.0.0.0:46000: Address already in use'),
        receiver: true,
      ),
      Strings.zh.errControlPortBusy,
    );
    expect(
      describeBridgeError(
        Strings.zh,
        Exception('bind audio UDP 0.0.0.0:46001: os error 10048'),
        receiver: true,
      ),
      Strings.zh.errAudioPortBusy,
    );
    expect(
      describeBridgeError(
        Strings.zh,
        Exception('open default output: WASAPI backend error: no device'),
        receiver: true,
      ),
      Strings.zh.errNoOutputDevice,
    );
    expect(
      describeBridgeError(
        Strings.zh,
        Exception(
          'open default output: unsupported device mix format: 6ch 44100 Hz 24-bit',
        ),
        receiver: true,
      ),
      Strings.zh.errAudioFormat,
    );
  });

  test('采集端：地址错误、采集失败', () {
    expect(
      describeBridgeError(
        Strings.zh,
        Exception('peer address 192.168.1.x did not resolve'),
        receiver: false,
      ),
      Strings.zh.errSenderHost,
    );
    expect(
      describeBridgeError(
        Strings.zh,
        Exception('start loopback capture: audio device unavailable'),
        receiver: false,
      ),
      Strings.zh.errCapture,
    );
  });

  test('平台不支持与未知错误兜底（区分启动/停止）', () {
    expect(
      describeBridgeError(
        Strings.zh,
        Exception('WASAPI loopback capture is Windows-only'),
        receiver: false,
      ),
      Strings.zh.errUnsupported,
    );
    expect(
      describeBridgeError(
        Strings.en,
        Exception('something odd happened'),
        receiver: true,
      ),
      Strings.en.errStartFailedFmt.replaceFirst(
        '{detail}',
        'Exception: something odd happened',
      ),
    );
    expect(
      describeBridgeError(
        Strings.en,
        Exception('something odd happened'),
        receiver: true,
        stopping: true,
      ),
      Strings.en.errStopFailedFmt.replaceFirst(
        '{detail}',
        'Exception: something odd happened',
      ),
    );
  });

  test('Android 输出格式与停止失败路径', () {
    // hb_audio_android 的 Display 文案（crates/hb_audio_android/src/lib.rs:82）。
    expect(
      describeBridgeError(
        Strings.zh,
        Exception(
          'open default output: unsupported output format: 8ch 48000 Hz 16-bit',
        ),
        receiver: true,
      ),
      Strings.zh.errAudioFormat,
    );
    // 停止失败不应被误认成启动失败文案。
    expect(
      describeBridgeError(
        Strings.zh,
        Exception('stop receiver: worker join timed out'),
        receiver: true,
        stopping: true,
      ),
      startsWith('停止失败：'),
    );
  });

  test('接收端设备类错误只匹配具体上下文，不吞掉无关 "output device" 文本', () {
    // 旧实现用裸 'output device' 匹配，会把这条无关错误也说成"没找到输出设备"。
    final mapped = describeBridgeError(
      Strings.zh,
      Exception('snapshot stream serialization failed for output device stats'),
      receiver: true,
    );
    expect(mapped, isNot(Strings.zh.errNoOutputDevice));
    expect(mapped, startsWith('启动失败：'));
  });

  test('详情只取首行并截断超长文本', () {
    final message = describeBridgeError(
      Strings.zh,
      Exception('first line\nsecond line'),
      receiver: true,
    );
    expect(message, contains('first line'));
    expect(message, isNot(contains('second line')));
  });

  test('not-selected 必带第二行操作提示（zh/en，其余映射不带）', () {
    for (final s in [Strings.zh, Strings.en]) {
      expect(
        bridgeErrorHint(s, Exception('Busy: not-selected'), receiver: false),
        s.receiverNotSelectedHint,
      );
      // 其余错误（含 stopping / receiver 方向）没有第二行提示。
      expect(bridgeErrorHint(s, Exception('boom'), receiver: false), isNull);
      expect(
        bridgeErrorHint(
          s,
          Exception('Busy: not-selected'),
          receiver: false,
          stopping: true,
        ),
        isNull,
      );
      expect(
        bridgeErrorHint(s, Exception('Busy: not-selected'), receiver: true),
        isNull,
      );
    }
  });

  testWidgets('展示层拼接：receiverNotSelected 的 SnackBar 文案带 hint 第二行', (
    tester,
  ) async {
    // showBridgeError 需要 Messenger；用 widget 测试装载一个 Scaffold。
    final s = Strings.zh;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              return TextButton(
                onPressed: () => showBridgeError(
                  context,
                  s,
                  Exception('Busy: not-selected'),
                  receiver: false,
                ),
                child: const Text('go'),
              );
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pump(); // SnackBar 浮现动画开始
    final snackBarText = tester.widget<Text>(
      find
          .descendant(of: find.byType(SnackBar), matching: find.byType(Text))
          .first,
    );
    final captured = snackBarText.data;
    expect(captured, isNotNull);
    expect(captured, contains(s.receiverNotSelected));
    expect(captured, contains(s.receiverNotSelectedHint));
    expect(captured, contains('\n'));
  });
}
