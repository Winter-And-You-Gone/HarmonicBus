import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/l10n/strings.dart';
import 'package:harmonic_bus/src/settings/sender_selection_store.dart';
import 'package:harmonic_bus/src/util/start_error.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 接收端设备列表（2026-11-01）的纯逻辑部分。
///
/// 页面级交互（勾选/全部接收）依赖整棵 App 树与真实定时器，放在手工联调
/// （docs/manual-test-checklist.md M-47…M-52）验证；这里锁住最容易回归的两块：
/// 持久化语义与「被接收端拒收」的文案映射。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('持久化：勾选按设备名保存，读回一致', () async {
    final store = SenderSelectionStore();
    await store.saveAcceptAll(false);
    await store.saveSelected({'X200Pro', '旧手机'});
    await store.saveInvite({'X200Pro'});

    final loaded = await store.load();
    expect(loaded.acceptAll, isFalse);
    expect(loaded.selected, {'X200Pro', '旧手机'});
    expect(loaded.invite, {'X200Pro'});
  });

  test('改名即失效：旧名字在集合里，新名字自然不命中', () async {
    final store = SenderSelectionStore();
    await store.saveSelected({'X200Pro'});

    final loaded = await store.load();
    expect(loaded.selected.contains('X200Pro'), isTrue);
    // 设备改名后是另一个键 —— 不需要额外清理逻辑，旧的勾选自动不生效。
    expect(loaded.selected.contains('X200Pro-2'), isFalse);
  });

  test('未保存过时默认「全部接收」，名单为空', () async {
    final loaded = await const SenderSelectionStore().load();
    expect(loaded.acceptAll, isTrue);
    expect(loaded.selected, isEmpty);
    expect(loaded.invite, isEmpty);
  });

  test('被接收端拒收（not-selected）给出可操作的原因，而不是笼统失败', () {
    final s = Strings.of(AppLocale.zh);
    expect(
      describeBridgeError(s, Exception('Busy: not-selected'), receiver: false),
      s.receiverNotSelected,
    );
  });

  test('not-selected 是精确 token：拼写变体不得被当成同一个原因', () {
    final s = Strings.of(AppLocale.zh);
    expect(
      describeBridgeError(
        s,
        Exception('busy reason=notSelected'),
        receiver: false,
      ),
      isNot(s.receiverNotSelected),
    );
  });
}
