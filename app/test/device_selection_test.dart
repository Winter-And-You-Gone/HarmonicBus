import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/receiver_page.dart';
import 'package:harmonic_bus/src/pages/sender_page.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:harmonic_bus/src/theme/app_theme.dart';
import 'package:harmonic_bus/src/theme/generated/tokens.g.dart';
import 'package:harmonic_bus/src/widgets/hb_dropdown.dart';
import 'package:harmonic_bus/src/widgets/hb_select.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

/// 设备选择与字体统一：主题字体族/字重层级、设备名双入口同步、采集/播放
/// 设备下拉框的枚举、持久化与运行中禁用。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('AppTheme', () {
    test('字体族对齐 ZCode 的渲染：拉丁半粗 + 中文常规', () {
      final theme = AppTheme.light();
      // ZCode 正文是 CSS font-medium(500)：Chromium 在 Windows 上把 500 解析
      // 成 Segoe UI Semibold（拉丁半粗），中文因雅黑无 500 字面回退 Regular。
      // Flutter 做不到（实测 w500→400、w600→中文 Bold），所以主族直接用独立
      // 的 Semibold 族名 + 字重 400，得到同样的混合渲染。
      expect(AppTheme.fontFamily, 'Segoe UI Semibold');
      // 加粗档换回真正的 Segoe UI，避免在单字面的 Semibold 上合成加粗。
      expect(AppTheme.fontFamilyStrong, 'Segoe UI');
      // 回退链第一顺位是 Segoe UI 常规：万一系统没把 Semibold 暴露成独立族名，
      // 拉丁降级成常规，而不是掉进雅黑的拉丁字形。
      expect(AppTheme.fontFamilyFallback.first, 'Segoe UI');
      expect(AppTheme.fontFamilyFallback, contains('Microsoft YaHei UI'));
      expect(AppTheme.fontFamilyFallback, contains('Microsoft YaHei'));
      // ThemeData.apply 会把 fontFamily 铺到每个 textTheme 样式上。
      expect(theme.textTheme.bodyMedium?.fontFamily, AppTheme.fontFamily);
      // 700 档用 strong 族（保证是真 Bold 而不是合成加粗）。
      expect(theme.textTheme.titleLarge?.fontFamily, AppTheme.fontFamilyStrong);
      expect(theme.textTheme.labelLarge?.fontFamily, AppTheme.fontFamily);
      // 回退族必须带上，否则汉字会落到引擎默认字体（宋体/思源）。
      expect(
        theme.textTheme.bodyMedium?.fontFamilyFallback,
        contains('Microsoft YaHei'),
      );
    });

    test('字重只有 400/700 两档（雅黑真实字面），不存在 w500/w600', () {
      final text = AppTheme.light().textTheme;
      // 标题（含卡片标题）粗体。
      expect(text.headlineSmall?.fontWeight, FontWeight.w700);
      expect(text.titleLarge?.fontWeight, FontWeight.w700);
      expect(text.titleMedium?.fontWeight, FontWeight.w700);
      expect(text.titleSmall?.fontWeight, FontWeight.w700);
      // 正文/标签/按钮常规。
      expect(text.labelLarge?.fontWeight, FontWeight.w400);
      expect(text.bodyLarge?.fontWeight, FontWeight.w400);
      expect(text.bodyMedium?.fontWeight, FontWeight.w400);
      expect(text.bodySmall?.fontWeight, FontWeight.w400);

      // 全量表只允许这两档，杜绝引擎把中间字重吸附到不同字面。
      final allowed = <FontWeight?>{FontWeight.w400, FontWeight.w700};
      for (final style in <TextStyle?>[
        text.displayLarge,
        text.displayMedium,
        text.displaySmall,
        text.headlineLarge,
        text.headlineMedium,
        text.headlineSmall,
        text.titleLarge,
        text.titleMedium,
        text.titleSmall,
        text.labelLarge,
        text.labelMedium,
        text.labelSmall,
        text.bodyLarge,
        text.bodyMedium,
        text.bodySmall,
      ]) {
        expect(
          allowed.contains(style?.fontWeight),
          isTrue,
          reason: 'unexpected weight: ${style?.fontWeight}',
        );
      }
    });

    test('AppBar 标题继承统一字体族（不自造 TextStyle 丢字体）', () {
      final theme = AppTheme.light();
      // 标题是 700 档，用 strong 族（真正的 Segoe UI Bold），
      // 主族是单字面的 Segoe UI Semibold，在它上面请求 700 会合成加粗。
      expect(
        theme.appBarTheme.titleTextStyle?.fontFamily,
        AppTheme.fontFamilyStrong,
      );
      expect(theme.appBarTheme.titleTextStyle?.fontWeight, FontWeight.w700);
    });

    test('等宽样式保留 monospace（缺字交给引擎默认回退）', () {
      expect(AppTheme.monoTextStyle.fontFamily, 'monospace');
      // 不再显式指定中文回退族：那会让日志里混入第二套字面。
      expect(AppTheme.monoTextStyle.fontFamilyFallback, isNull);
    });
  });

  group('HbDropdown / AudioDeviceDropdown', () {
    Future<void> pumpDropdown(
      WidgetTester tester, {
      required List<String> devices,
      required String? value,
      ValueChanged<String?>? onChanged,
      bool enabled = true,
    }) => tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: AudioDeviceDropdown(
            label: '采集设备',
            defaultLabel: '默认设备',
            devices: devices,
            value: value,
            enabled: enabled,
            onChanged: onChanged ?? (_) {},
          ),
        ),
      ),
    );

    testWidgets('首项恒为默认设备，选中项按值回显', (tester) async {
      await pumpDropdown(
        tester,
        devices: const ['扬声器 (Realtek)', '耳机'],
        value: '耳机',
      );
      expect(find.text('采集设备'), findsOneWidget);
      expect(find.text('耳机'), findsOneWidget);
      expect(find.text('扬声器 (Realtek)'), findsNothing); // 未展开的菜单不构建
    });

    testWidgets('选择设备回调值', (tester) async {
      String? picked = 'unset';
      await pumpDropdown(
        tester,
        devices: const ['扬声器 (Realtek)', '耳机'],
        value: null,
        onChanged: (v) => picked = v,
      );
      expect(find.text('默认设备'), findsOneWidget);

      await tester.tap(find.byType(HbDropdown<String?>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('耳机').last);
      await tester.pumpAndSettle();
      expect(picked, '耳机');
    });

    testWidgets('持久化设备已消失时回落到默认设备（不崩、不显示幽灵项）', (tester) async {
      await pumpDropdown(
        tester,
        devices: const ['扬声器 (Realtek)'],
        value: '已拔掉的 USB 声卡',
      );
      expect(find.text('默认设备'), findsOneWidget);
      expect(find.text('已拔掉的 USB 声卡'), findsNothing);
    });

    testWidgets('重名/空设备名被清洗（每项只出现一次）', (tester) async {
      await pumpDropdown(
        tester,
        devices: const ['扬声器', '扬声器', '  ', '耳机'],
        value: '扬声器',
      );
      await tester.tap(find.byType(HbDropdown<String?>));
      await tester.pumpAndSettle();
      expect(find.text('扬声器'), findsNWidgets(2)); // 锚点内 + 菜单项各一
      expect(find.text('耳机'), findsOneWidget);
      // 菜单项数量 = 默认设备 + 两个去重后的设备。
      expect(find.byType(HbSelectItemTile), findsNWidgets(3));
      await tester.tapAt(const Offset(400, 600)); // 关闭菜单
      await tester.pumpAndSettle();
    });

    testWidgets('disabled 时不可展开', (tester) async {
      await pumpDropdown(
        tester,
        devices: const ['扬声器'],
        value: null,
        enabled: false,
      );
      await tester.tap(find.byType(HbDropdown<String?>));
      await tester.pumpAndSettle();
      expect(find.byType(HbSelectItemTile), findsNothing, reason: '禁用时不应展开菜单');
    });

    testWidgets('触发器与输入框同源：高度/圆角/描边取自同一套控件令牌', (tester) async {
      // 桌面档位才有 32 高的规格（flutter_test 默认 android 触摸档是 48）。
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(platform: TargetPlatform.windows),
          home: Scaffold(
            body: AudioDeviceDropdown(
              label: '采集设备',
              defaultLabel: '默认设备',
              devices: const ['扬声器'],
              value: '扬声器',
              onChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final container = tester.widget<AnimatedContainer>(
        find
            .descendant(
              of: find.byType(AudioDeviceDropdown),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );
      final decoration = container.decoration! as BoxDecoration;
      // 下拉框不再复用 InputDecorator（它会二次分配内边距，pl-3/pr-2 永远
      // 对不上），改为和输入框共用 tokens 里的高度/圆角/描边。
      expect(
        tester
            .getSize(
              find
                  .descendant(
                    of: find.byType(AudioDeviceDropdown),
                    matching: find.byType(AnimatedContainer),
                  )
                  .first,
            )
            .height,
        TokControl.fieldHeight,
      );
      expect(
        (decoration.borderRadius! as BorderRadius).topLeft.x,
        TokControl.radius,
      );
      expect((decoration.border! as Border).top.color, AppColor.border);
    });
  });

  testWidgets('采集设备/播放设备可跨控制器恢复，空白折叠为默认设备', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final first = SettingsController(bridge: bridge);
    addTearDown(first.dispose);
    await first.load();
    expect(first.captureDevice, isNull);
    expect(first.outputDevice, isNull);

    first.captureDevice = '扬声器 (Realtek)';
    first.outputDevice = '耳机';
    await first.flush();

    final restored = SettingsController(bridge: bridge);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.captureDevice, '扬声器 (Realtek)');
    expect(restored.outputDevice, '耳机');

    restored.captureDevice = '   ';
    expect(restored.captureDevice, isNull, reason: '空白设备名等价于默认设备');
  });

  testWidgets('设备下拉的持久化值被拔掉后回落到默认设备', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    settings.captureDevice = '旧声卡';
    settings.outputDevice = '旧音箱';

    settings.reconcileCaptureDevice(const ['扬声器']);
    settings.reconcileOutputDevice(const ['扬声器']);
    expect(settings.captureDevice, isNull);
    expect(settings.outputDevice, isNull);

    // 枚举失败（空列表）不能清掉用户选择。
    settings.captureDevice = '扬声器';
    settings.reconcileCaptureDevice(const []);
    expect(settings.captureDevice, '扬声器');
    settings.reconcileCaptureDevice(const ['扬声器']);
    expect(settings.captureDevice, '扬声器');
  });

  testWidgets('采集端「本机」卡：设备名与设置页双向同步', (tester) async {
    final bridge = _DeviceBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));

    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    expect(find.byKey(senderRuntimeFoldKey), findsOneWidget);
    expect(find.byKey(deviceNameFieldKey), findsOneWidget);

    await tester.enterText(find.byKey(deviceNameFieldKey), '客厅 PC');
    await tester.pump();
    expect(settings.deviceName, '客厅 PC');

    // 设置页改同一字段：采集页回填。
    settings.deviceName = '书房 PC';
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(deviceNameFieldKey)).controller?.text,
      '书房 PC',
    );
  });

  testWidgets('设置页改设备名 → 采集端页回填（同一持久化值）', (tester) async {
    final bridge = _DeviceBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));

    await tester.tap(find.byKey(navSettingsKey));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '书房 PC');
    await tester.pump();
    expect(settings.deviceName, '书房 PC');

    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(deviceNameFieldKey)).controller?.text,
      '书房 PC',
    );
  });

  testWidgets('采集端开始发送时把设备名与采集设备传给桥', (tester) async {
    final bridge = _DeviceBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    settings.deviceName = '客厅 PC';
    settings.captureDevice = '扬声器 (Realtek)';
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));

    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(find.byKey(manualHostFieldKey), '192.168.1.20');
    await tester.pump();
    await tester.ensureVisible(find.text('开始发送'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始发送'));
    await tester.pump();

    expect(bridge.senderCalls.single.deviceName, '客厅 PC');
    // 非 Windows 没有枚举入口，采集设备恒为 null（安卓由系统屏幕采集决定）。
    expect(
      bridge.senderCalls.single.captureDevice,
      Platform.isWindows ? '扬声器 (Realtek)' : isNull,
    );
    if (!Platform.isWindows) {
      expect(find.text('安卓端由系统屏幕采集决定，无法选择设备'), findsOneWidget);
    }

    await tester.tap(find.text('停止发送'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
  });

  testWidgets('接收端运行设置：播放设备下拉框并随启动传给桥', (tester) async {
    final bridge = _DeviceBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));

    await tester.tap(find.byKey(navReceiveKey));
    await tester.pumpAndSettle();

    if (Platform.isWindows) {
      expect(find.byKey(receiverOutputDeviceFieldKey), findsOneWidget);
      expect(find.text('默认设备'), findsWidgets);
      await tester.tap(find.byKey(receiverOutputDeviceFieldKey));
      await tester.pumpAndSettle();
      await tester.tap(find.text('耳机 (USB)').last);
      await tester.pumpAndSettle();
      expect(settings.outputDevice, '耳机 (USB)');
    } else {
      expect(find.byKey(receiverOutputDeviceFieldKey), findsNothing);
      expect(find.text('安卓端由系统屏幕采集决定，无法选择设备'), findsOneWidget);
    }

    await tester.tap(find.text('启动接收'));
    await tester.pump();
    expect(
      bridge.receiverCalls.single.outputDevice,
      Platform.isWindows ? '耳机 (USB)' : isNull,
    );

    // 运行中仍可切换（2026-10-29）：运行设置默认折叠，展开后仍可切换播放设备。
    if (Platform.isWindows) {
      await tester.ensureVisible(find.byKey(receiverRuntimeFoldKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(receiverRuntimeFoldKey));
      await tester.pumpAndSettle();
      // 运行中仍能展开菜单 = 该控件没有被禁用。
      await tester.ensureVisible(find.byKey(receiverOutputDeviceFieldKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(receiverOutputDeviceFieldKey));
      await tester.pumpAndSettle();
      expect(
        find.byType(HbSelectItemTile),
        findsWidgets,
        reason: '运行中应允许切换播放设备',
      );
      // 切换时必须真的调用运行中切换接口，而不只是改设置。
      await tester.tap(find.text('默认设备').last);
      await tester.pumpAndSettle();
      expect(bridge.lastSwitchedOutputDevice, isNull, reason: '默认设备应传 null');
      expect(settings.outputDevice, isNull);
    }

    await tester.ensureVisible(find.text('停止接收'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('停止接收'));
    await tester.pump();
  });

  testWidgets('采集端：设备名运行中禁用，采集设备运行中可切换', (tester) async {
    final bridge = _DeviceBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));

    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动输入'));
    await tester.pump();
    await tester.enterText(find.byKey(manualHostFieldKey), '192.168.1.20');
    await tester.pump();
    await tester.ensureVisible(find.text('开始发送'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始发送'));
    await tester.pump();

    // 运行中运行设置默认收起；展开后验证设备名已禁用。
    await tester.ensureVisible(find.byKey(senderRuntimeFoldKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(senderRuntimeFoldKey));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(deviceNameFieldKey)).enabled,
      isFalse,
      reason: '设备名在握手时已发出，运行中改名无意义，保持禁用',
    );
    if (Platform.isWindows) {
      // 采集设备在首屏电平卡内，运行中可直接切换。
      await tester.ensureVisible(find.byKey(captureDeviceFieldKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(captureDeviceFieldKey));
      await tester.pumpAndSettle();
      expect(
        find.byType(HbSelectItemTile),
        findsWidgets,
        reason: '运行中应允许切换采集设备',
      );
      await tester.tap(find.text('耳机 (USB)').last);
      await tester.pumpAndSettle();
      expect(bridge.lastSwitchedCaptureDevice, '耳机 (USB)');
      expect(settings.captureDevice, '耳机 (USB)');
    }

    await tester.ensureVisible(find.text('停止发送'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('停止发送'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byKey(deviceNameFieldKey)).enabled,
      isTrue,
    );
  });

  testWidgets('采集端：未运行时切换采集设备——落盘 + 明确提示「下次生效」', (tester) async {
    // 用户反馈“选了没生效”：未运行时只落盘，界面上只有标签换字、听起来也没变化，
    // 很容易以为点了没反应。这里守住两件事：值确实存下来了，并且给出可见反馈。
    final bridge = _DeviceBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    useDesktopSurface(tester);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();

    if (!Platform.isWindows) return;

    expect(settings.captureDevice, isNull, reason: '初始为系统默认设备');
    await tester.tap(find.byKey(captureDeviceFieldKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('耳机 (USB)').last);
    await tester.pumpAndSettle();

    expect(settings.captureDevice, '耳机 (USB)');
    expect(
      find.textContaining('下次开始'),
      findsOneWidget,
      reason: '未运行时必须明确告知「下次开始才生效」',
    );
  });
}

/// 固定设备列表 + 记录启动参数的桥（模拟 WASAPI 端点枚举）。
class _DeviceBridge extends MockBridge {
  static const devices = <String>['扬声器 (Realtek)', '耳机 (USB)'];

  final senderCalls = <({String deviceName, String? captureDevice})>[];
  final receiverCalls = <({String deviceName, String? outputDevice})>[];

  @override
  Future<List<String>> listAudioDevices() async =>
      List<String>.unmodifiable(devices);

  @override
  Future<void> startSender({
    required String host,
    required String deviceName,
    String group = '',
    String password = '',
    String? captureDevice,
  }) {
    senderCalls.add((deviceName: deviceName, captureDevice: captureDevice));
    return super.startSender(
      host: host,
      deviceName: deviceName,
      group: group,
      password: password,
      captureDevice: captureDevice,
    );
  }

  @override
  Future<void> startReceiver({
    required String deviceName,
    required JitterTier jitterTier,
    String group = '',
    String password = '',
    String? outputDevice,
    double? autoSeedMs,
  }) {
    receiverCalls.add((deviceName: deviceName, outputDevice: outputDevice));
    return super.startReceiver(
      deviceName: deviceName,
      jitterTier: jitterTier,
      group: group,
      password: password,
      outputDevice: outputDevice,
      autoSeedMs: autoSeedMs,
    );
  }
}
