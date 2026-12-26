import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/l10n/strings.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:harmonic_bus/src/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

/// 设置持久化：控制器读写、设置页落盘、角色记忆与抖动档即时写入。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('设备名/抖动档/语言/角色跨控制器恢复', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final first = SettingsController(bridge: bridge);
    addTearDown(first.dispose);
    await first.load();
    expect(first.deviceName, SettingsController.defaultDeviceName);
    expect(first.jitterTier, JitterTier.auto);
    expect(first.locale, AppLocale.zh);
    expect(first.lastRole, isNull);

    first.deviceName = '客厅电脑';
    first.jitterTier = JitterTier.wired;
    first.locale = AppLocale.en;
    first.lastRole = AppRole.receive;
    await first.flush();

    final second = SettingsController(bridge: bridge);
    addTearDown(second.dispose);
    await second.load();
    expect(second.deviceName, '客厅电脑');
    expect(second.effectiveDeviceName, '客厅电脑');
    expect(second.jitterTier, JitterTier.wired);
    expect(second.locale, AppLocale.en);
    expect(second.strings.mixerTitle, 'Receive · Mixer');
    expect(second.lastRole, AppRole.receive);
  });

  testWidgets('设备名清空时桥调用回退默认名', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final controller = SettingsController(bridge: bridge);
    addTearDown(controller.dispose);
    await controller.load();
    controller.deviceName = '   ';
    expect(
      controller.effectiveDeviceName,
      SettingsController.defaultDeviceName,
    );
  });

  test('启动失败界面语言：直接读持久化 locale（不依赖桥）', () async {
    SharedPreferences.setMockInitialValues({'settings.locale': 'en'});
    final data = await const SettingsStore().load();
    expect(data.locale, AppLocale.en);

    SharedPreferences.setMockInitialValues({});
    final empty = await const SettingsStore().load();
    expect(empty.locale, isNull); // main 回退中文
  });

  test('自适应档持久化为 auto：读回不丢档（不能掉回默认以外的档）', () async {
    SharedPreferences.setMockInitialValues({'settings.jitterTier': 'auto'});
    final data = await const SettingsStore().load();
    expect(data.jitterTier, JitterTier.auto);
  });

  testWidgets('设置页修改后落盘，重启控制器可恢复', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '书房 PC');
    await tester.tap(find.byKey(const Key('settings.language')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('English').last);
    await tester.pumpAndSettle();
    await settings.flush();

    final restored = SettingsController(bridge: bridge);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.deviceName, '书房 PC');
    expect(restored.locale, AppLocale.en);
    expect(restored.lastRole, isNull);
  });

  testWidgets('运行页切档写盘：重启控制器恢复档位', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();

    // 运行中禁用已由 pages_test 覆盖，这里只验持久化。
    await tester.tap(find.text('有线'));
    await tester.pump();
    await settings.flush();

    final restored = SettingsController(bridge: bridge);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.jitterTier, JitterTier.wired);
  });

  testWidgets('抖动档切换立即写入桥：下一次启动采用新目标水位', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    final events = <ReceiverSnapshot>[];
    final sub = bridge.receiverSnapshotStream.listen(events.add);
    addTearDown(sub.cancel);

    settings.jitterTier = JitterTier.wired;
    // 故意把档位参数写成 wifi：桥侧的一次性覆盖应优先（对齐 Rust 语义）。
    await bridge.startReceiver(deviceName: '测试机', jitterTier: JitterTier.wifi);
    await tester.pump();
    expect(events.last.jitterTargetMs, JitterTier.wired.targetMs);

    await bridge.stopReceiver();
    await tester.pump();
  });

  testWidgets('运行页切有线档后启动接收，顶部目标水位立即显示 15 ms', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));

    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('有线'));
    await tester.pump();
    // 未启动时顶部缓冲延迟也应跟随设置档位（不必等下一次启动）。
    expect(find.text('缓冲延迟 15 ms'), findsOneWidget);
    await tester.tap(find.text('启动接收'));
    await tester.pump();
    expect(find.text('缓冲延迟 15 ms'), findsOneWidget);
    await tester.tap(find.text('停止接收'));
    await tester.pump();
  });

  testWidgets('运行中切档：会话保持当前水位，停止后显示下一次启动的新档', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));

    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('启动接收'));
    await tester.pump();
    // 自适应档运行中展示的是**引擎回报的实时目标**（mock 模拟网络抖动），
    // 不再是起烋值 20——这正是自适应该有的行为。
    expect(
      find.textContaining('缓冲延迟 '),
      findsOneWidget,
      reason: '运行中应显示引擎实时目标',
    );

    // 运行中改档：会话保持当前水位（UI 侧档位禁用，
    // 这里绕过 UI 直接改控制器，验证引擎语义兜底不受禁用影响）。
    settings.jitterTier = JitterTier.wired;
    await tester.pump();
    expect(find.text('缓冲延迟 15 ms'), findsNothing);

    // 停止后回到「下一次启动将采用」的档位，而不是陈旧的 40 ms。
    await tester.tap(find.text('停止接收'));
    await tester.pump();
    expect(find.text('缓冲延迟 15 ms'), findsOneWidget);
  });

  testWidgets('上次角色持久化：重启落在接收端；无返回箭头，切页写回角色', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final first = SettingsController(bridge: bridge);
    addTearDown(first.dispose);
    await first.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: first));

    // 默认接收端（lastRole 仍为 null）；切换导航项才写回角色。
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();
    expect(find.text('接收端 · 混音台'), findsOneWidget);
    expect(first.lastRole, AppRole.receive);
    await first.flush();

    final restarted = SettingsController(bridge: bridge);
    addTearDown(restarted.dispose);
    await restarted.load();
    expect(restarted.lastRole, AppRole.receive);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      HarmonicBusApp(bridge: bridge, settings: restarted),
    );
    await tester.pumpAndSettle();
    expect(find.text('接收端 · 混音台'), findsOneWidget);
    // 单壳导航：没有 Navigator 栈，也就没有返回箭头/“选择角色”首页。
    expect(find.byType(BackButton), findsNothing);

    // 设置页不是角色：不覆盖记住的上次角色。
    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();
    expect(restarted.lastRole, AppRole.receive);

    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    expect(restarted.lastRole, AppRole.capture);
  });

  group('SecretStore abstraction and migration', () {
    test(
      'reads password from injected SecretStore over legacy prefs',
      () async {
        SharedPreferences.setMockInitialValues({
          'settings.groupPassword': 'legacy-value',
        });
        final secret = _MemorySecretStore({
          'settings.groupPassword': 'vault-pw',
        });
        final store = SettingsStore(secretStore: secret);
        final data = await store.load();
        expect(data.groupPassword, 'vault-pw');
      },
    );

    test(
      'migrates legacy plaintext password once and removes plaintext key',
      () async {
        SharedPreferences.setMockInitialValues({
          'settings.groupPassword': 'old-plaintext',
        });
        final secret = _MemorySecretStore({});
        final store = SettingsStore(secretStore: secret);

        final loaded = await store.load();
        expect(loaded.groupPassword, 'old-plaintext');
        expect(secret.data['settings.groupPassword'], 'old-plaintext');

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.containsKey('settings.groupPassword'), isFalse);
      },
    );

    test(
      'save writes password only to SecretStore and clears legacy key',
      () async {
        SharedPreferences.setMockInitialValues({
          'settings.groupPassword': 'old-plaintext',
        });
        final secret = _MemorySecretStore({});
        final store = SettingsStore(secretStore: secret);

        await store.save(const SettingsData(groupPassword: 'new-secret'));
        expect(secret.data['settings.groupPassword'], 'new-secret');

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.containsKey('settings.groupPassword'), isFalse);

        await store.save(const SettingsData(groupPassword: ''));
        expect(secret.data.containsKey('settings.groupPassword'), isFalse);
      },
    );
  });

  group('自动档冷启动缓冲记忆持久化', () {
    test('变化 ≥5ms 才节流落盘，停止 flush 落最后差值，重启后 24h 内复用', () async {
      SharedPreferences.setMockInitialValues({});
      var fakeNow = DateTime.utc(2026, 12, 27, 2, 0);
      final bridge = MockBridge();
      addTearDown(bridge.dispose);
      final ctrl = SettingsController(bridge: bridge, now: () => fakeNow);
      addTearDown(ctrl.dispose);
      await ctrl.load();

      expect(ctrl.effectiveAutoJitterSeedMs, isNull);

      // 小幅波动（<5ms）不写盘。
      ctrl.recordAutoJitterTarget(22.0);
      await ctrl.flush();
      var prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble('settings.autoJitterMemoryMs'), isNull);

      // 抬到 125ms（变化 >= 5ms）立刻节流落盘。
      ctrl.recordAutoJitterTarget(125.0);
      await ctrl.flush();
      expect(prefs.getDouble('settings.autoJitterMemoryMs'), 125.0);

      // 小幅变化 127ms 不立刻写盘，flushAutoJitterMemory 才落盘。
      ctrl.recordAutoJitterTarget(127.0);
      await ctrl.flush();
      expect(prefs.getDouble('settings.autoJitterMemoryMs'), 125.0);
      ctrl.flushAutoJitterMemory();
      await ctrl.flush();
      expect(prefs.getDouble('settings.autoJitterMemoryMs'), 127.0);

      // 重启加载（1 小时后，24h 有效期内）应复用 127ms。
      fakeNow = fakeNow.add(const Duration(hours: 1));
      final reloaded = SettingsController(bridge: bridge, now: () => fakeNow);
      addTearDown(reloaded.dispose);
      await reloaded.load();
      expect(reloaded.effectiveAutoJitterSeedMs, 127.0);

      // 超过 24h 后自动过期，回到默认冷启动。
      fakeNow = fakeNow.add(const Duration(hours: 25));
      expect(reloaded.effectiveAutoJitterSeedMs, isNull);
    });

    test('固定档（15/40/85）不受自动档记忆影响也不写入', () async {
      SharedPreferences.setMockInitialValues({});
      final bridge = MockBridge();
      addTearDown(bridge.dispose);
      final ctrl = SettingsController(bridge: bridge);
      addTearDown(ctrl.dispose);
      await ctrl.load();

      for (final tier in [
        JitterTier.wired,
        JitterTier.wifi,
        JitterTier.stable,
      ]) {
        ctrl.jitterTier = tier;
        ctrl.recordAutoJitterTarget(130.0);
        ctrl.flushAutoJitterMemory();
        await ctrl.flush();
        expect(ctrl.effectiveAutoJitterSeedMs, isNull);
      }
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble('settings.autoJitterMemoryMs'), isNull);
    });
  });

  testWidgets('设置页 360px 窄屏排版无溢出且左侧文字不被挤压成竖条', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);

    // 窄屏下下拉/输入行上下堆叠：副标题与控件各占宽敞整行，不再挤成 96px 竖条。
    final themeDescRect = tester.getRect(find.text(settings.strings.themeDesc));
    final themeCtrlRect = tester.getRect(
      find.byKey(const Key('settings.theme')),
    );
    expect(
      themeDescRect.width,
      greaterThan(180),
      reason: '360px 下外观副标题应占满舒展宽度，实际 ${themeDescRect.width}',
    );
    expect(
      themeCtrlRect.top,
      greaterThanOrEqualTo(themeDescRect.bottom),
      reason: '360px 下下拉框应位于标题/副标题下方',
    );

    // 开关行保持单行左右紧凑排布：标题不折成多行，开关贴右。
    final autoRxTitleRect = tester.getRect(
      find.text(settings.strings.autoReceiveOnLaunch),
    );
    final autoRxSwitchRect = tester.getRect(
      find.byKey(const Key('settings.autoReceiveOnLaunch')),
    );
    expect(autoRxTitleRect.width, greaterThan(90), reason: '开关行标题应有充裕宽度');
    expect(
      autoRxTitleRect.height,
      lessThan(28),
      reason: '「启动时自动接收」应保持单行，实际高 ${autoRxTitleRect.height}',
    );
    expect(
      autoRxSwitchRect.left,
      greaterThan(autoRxTitleRect.right),
      reason: '开关应保持在标题右侧',
    );
  });
}

class _MemorySecretStore implements SecretStore {
  _MemorySecretStore(this.data);

  final Map<String, String> data;

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> write(String key, String value) async {
    data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    data.remove(key);
  }
}
