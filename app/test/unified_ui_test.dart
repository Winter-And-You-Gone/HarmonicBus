import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/l10n/strings.dart';
import 'package:harmonic_bus/src/pages/receiver_page.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:harmonic_bus/src/settings/settings_store.dart';
import 'package:harmonic_bus/src/widgets/db_slider.dart';
import 'package:harmonic_bus/src/widgets/hb_checkbox.dart';
import 'package:harmonic_bus/src/widgets/hb_switch.dart';
import 'package:harmonic_bus/src/widgets/mute_button.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_surface.dart';

/// Unified ZCode UI regression tests:
/// - Merged device + mixer card interactions (checkbox / mute / gain)
/// - Collapsible runtime settings (auto-collapse when running, manual toggle)
/// - 12-150 ms elastic jitter hint copy
/// - DTX silent power-save badge on Receiver and Sender
/// - Auto-receive on launch switch persistence
/// - Narrow (360px phone) and desktop rendering without overflow in light/dark
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('presetHint updated to 12–150 ms in both zh and en', () {
    expect(Strings.zh.presetHint, contains('12–150 ms'));
    expect(Strings.zh.presetHint, isNot(contains('12–60 ms')));
    expect(Strings.en.presetHint, contains('12–150 ms'));
  });

  testWidgets('接收端合并卡：勾选准入、静音、增益滑块与直白卡顿徽章', (tester) async {
    final bridge = _ControllableBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    useDesktopSurface(tester, height: 1000);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.pumpAndSettle();

    // Push a running snapshot with one active source that has 2 underruns.
    bridge.emitReceiver(
      const ReceiverSnapshot(
        running: true,
        jitterTargetMs: 25,
        sources: [
          SourceSnapshot(
            streamId: 1,
            name: 'Winter Desktop',
            gainDb: 0,
            muted: false,
            levelDbfs: -18,
            bufferedMs: 24,
            jitterMs: 3.2,
            targetMs: 25,
            rttMs: 6.5,
            lossPct: 0.2,
            underruns: 2,
            overruns: 0,
            driftPpm: 5,
            host: '192.168.5.10',
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump();

    // Single merged card: device name appears once, plain-language stutter badge shown.
    expect(find.text('Winter Desktop'), findsOneWidget);
    expect(find.text('卡顿 2 次'), findsOneWidget);
    expect(
      find.byKey(const Key('receiver.sender.Winter Desktop')),
      findsOneWidget,
    );

    // Turn off "全部接收" so individual checkbox becomes enabled, then uncheck.
    await tester.tap(find.byKey(const Key('receiver.acceptAll')));
    await tester.pump();
    final cb = tester.widget<HbCheckbox>(
      find.byKey(const Key('receiver.sender.Winter Desktop')),
    );
    expect(cb.onChanged, isNotNull);
    await tester.tap(find.byKey(const Key('receiver.sender.Winter Desktop')));
    await tester.pump();
    expect(bridge.lastSelection?.acceptAll, isFalse);
    expect(bridge.lastSelection?.names, contains('Winter Desktop'));

    // Mute and gain controls work on the merged card.
    await tester.tap(find.byType(MuteButton));
    await tester.pump();
    expect(bridge.lastMuteCall, (1, true));

    await tester.drag(find.byType(DbSlider), const Offset(80, 0));
    await tester.pump();
    expect(bridge.lastGainCall?.$1, 1);
  });

  testWidgets('DTX 静音省电徽章：接收端与采集端均显示蓝底「静音省电中」', (tester) async {
    final bridge = _ControllableBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    useDesktopSurface(tester, height: 1000);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.pumpAndSettle();

    // Receiver DTX silent source (level -120 dBFS, not muted).
    bridge.emitReceiver(
      const ReceiverSnapshot(
        running: true,
        jitterTargetMs: 20,
        sources: [
          SourceSnapshot(
            streamId: 9,
            name: 'Silent PC',
            gainDb: 0,
            muted: false,
            levelDbfs: -120,
            bufferedMs: 20,
            jitterMs: 1.0,
            targetMs: 20,
            rttMs: 4.0,
            lossPct: 0.0,
            underruns: 0,
            overruns: 0,
            driftPpm: 0,
            host: '192.168.5.11',
            dtxSilent: true,
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('静音省电中'), findsOneWidget);
    expect(find.textContaining('1 Hz 保活'), findsOneWidget);

    // Switch to Capture page and emit DTX silent sender snapshot.
    await tester.tap(find.byKey(navCaptureKey));
    await tester.pumpAndSettle();
    bridge.emitSender(
      const SenderSnapshot(
        running: true,
        link: SenderLinkState.connected,
        host: '192.168.5.22:46000',
        streamId: 9,
        rttMs: 4.5,
        sentPackets: 1200,
        levelDbfs: -120,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('静音省电中'), findsOneWidget);
    expect(find.text('1 Hz 保活'), findsWidgets);
  });

  testWidgets('启动时自动接收开关：切换并持久化', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();
    expect(settings.autoReceiveOnLaunch, isFalse);

    useDesktopSurface(tester, height: 1100);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge, settings: settings));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.byKey(receiverAutoStartKey));
    await tester.tap(find.byKey(receiverAutoStartKey));
    await tester.pump();
    expect(settings.autoReceiveOnLaunch, isTrue);

    await settings.flush();
    final restored = SettingsController(bridge: bridge);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.autoReceiveOnLaunch, isTrue);
  });

  testWidgets('窄屏 360px 与暗色/浅色主题：三页全部渲染无溢出', (tester) async {
    for (final mode in [AppThemeMode.dark, AppThemeMode.light]) {
      final bridge = MockBridge();
      addTearDown(bridge.dispose);
      final settings = SettingsController(bridge: bridge);
      addTearDown(settings.dispose);
      await settings.load();
      settings.themeMode = mode;

      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        HarmonicBusApp(
          bridge: bridge,
          settings: settings,
          layout: ShellLayout.bottomNav,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Receiver $mode overflow');

      await tester.tap(find.byKey(navCaptureKey));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Sender $mode overflow');

      await tester.tap(find.byKey(navSettingsKey));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Settings $mode overflow');
      expect(find.byType(HbSwitch), findsNWidgets(2));
    }
  });

  testWidgets('窄屏 360px 合并混音卡：标题行独占宽度不被卡顿与溢出胶囊挤压截断', (tester) async {
    final bridge = _ControllableBridge();
    addTearDown(bridge.dispose);
    final settings = SettingsController(bridge: bridge);
    addTearDown(settings.dispose);
    await settings.load();

    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      HarmonicBusApp(
        bridge: bridge,
        settings: settings,
        layout: ShellLayout.bottomNav,
      ),
    );
    await tester.pumpAndSettle();

    bridge.emitReceiver(
      const ReceiverSnapshot(
        running: true,
        jitterTargetMs: 25,
        sources: [
          SourceSnapshot(
            streamId: 1,
            name: 'Winter Desktop',
            gainDb: 0,
            muted: false,
            levelDbfs: -18,
            bufferedMs: 24,
            jitterMs: 3.2,
            targetMs: 25,
            rttMs: 6.5,
            lossPct: 0.0,
            underruns: 2,
            overruns: 2003,
            driftPpm: 5,
            host: '192.168.5.14',
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(tester.takeException(), isNull);
    final nameFinder = find.text('Winter Desktop');
    final hostFinder = find.text('192.168.5.14');
    final stutterFinder = find.text('卡顿 2 次');
    final overrunFinder = find.text('溢出 2003');

    expect(nameFinder, findsOneWidget);
    expect(hostFinder, findsOneWidget);
    expect(stutterFinder, findsOneWidget);
    expect(overrunFinder, findsOneWidget);

    // 标题与 IP 获得完整剩余宽度且不被截断为省略号。
    final nameBox = tester.renderObject<RenderParagraph>(nameFinder);
    final hostBox = tester.renderObject<RenderParagraph>(hostFinder);
    final titleColumnFinder = find.ancestor(
      of: nameFinder,
      matching: find.byType(Column),
    );
    expect(nameBox.didExceedMaxLines, isFalse);
    expect(hostBox.didExceedMaxLines, isFalse);
    expect(
      tester.getSize(titleColumnFinder.first).width,
      greaterThanOrEqualTo(240),
    );

    // 状态胶囊位于标题行下方 Wrap 内，不与设备名/IP 挤在同一行。
    final hostRect = tester.getRect(hostFinder);
    final stutterRect = tester.getRect(stutterFinder);
    final overrunRect = tester.getRect(overrunFinder);
    expect(stutterRect.top, greaterThan(hostRect.bottom));
    expect(overrunRect.top, greaterThan(hostRect.bottom));
  });
}

class _ControllableBridge extends MockBridge {
  final _rx = StreamController<ReceiverSnapshot>.broadcast();
  final _tx = StreamController<SenderSnapshot>.broadcast();

  (int, bool)? lastMuteCall;
  (int, double)? lastGainCall;

  @override
  Stream<ReceiverSnapshot> get receiverSnapshotStream => _rx.stream;

  @override
  Stream<SenderSnapshot> get senderSnapshotStream => _tx.stream;

  void emitReceiver(ReceiverSnapshot snap) => _rx.add(snap);

  void emitSender(SenderSnapshot snap) => _tx.add(snap);

  @override
  Future<void> setSourceMute(int streamId, bool muted) async {
    lastMuteCall = (streamId, muted);
  }

  @override
  Future<void> setSourceGain(int streamId, double gainDb) async {
    lastGainCall = (streamId, gainDb);
  }

  @override
  void dispose() {
    unawaited(_rx.close());
    unawaited(_tx.close());
    super.dispose();
  }
}
