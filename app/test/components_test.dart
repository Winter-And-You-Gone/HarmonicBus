import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/l10n/strings.dart';
import 'package:harmonic_bus/src/theme/app_theme.dart';
import 'package:harmonic_bus/src/theme/palette.dart';
import 'package:harmonic_bus/src/theme/generated/tokens.g.dart';
import 'package:harmonic_bus/src/util/format.dart';
import 'package:harmonic_bus/src/widgets/db_slider.dart';
import 'package:harmonic_bus/src/widgets/hb_card.dart';
import 'package:harmonic_bus/src/widgets/level_bar.dart';
import 'package:harmonic_bus/src/widgets/mute_button.dart';
import 'package:harmonic_bus/src/widgets/status_badge.dart';

void main() {
  group('LevelBar', () {
    testWidgets('初始即目标值；目标变化后 20fps 平滑收敛；峰值不小于当前值', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: LevelBar(dbfs: -12))),
      );
      final state = tester.state<LevelBarState>(find.byType(LevelBar));
      // -12 dBFS → (−12+60)/60 = 0.8
      expect(state.fraction, closeTo(0.8, 0.01));

      // 目标降为 -36 dBFS → 0.4；释放慢，逐帧收敛（含峰值保持约 1s 后缓降）。
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: LevelBar(dbfs: -36))),
      );
      expect(state.fraction, closeTo(0.8, 0.02)); // 50ms 内未刷新仍接近旧值
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(state.fraction, closeTo(0.4, 0.05));
      expect(state.peak, greaterThanOrEqualTo(state.fraction - 0.001));
    });

    testWidgets('静底（-60）不触发持续重绘（可 pumpAndSettle）', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: LevelBar(dbfs: -60))),
      );
      await tester.pumpAndSettle();
      final state = tester.state<LevelBarState>(find.byType(LevelBar));
      expect(state.fraction, 0.0);
    });
  });

  group('DbSlider', () {
    testWidgets('范围/步进符合 UI 契约，拖动向右回调增益', (tester) async {
      double? last;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DbSlider(value: 0, onChanged: (v) => last = v)),
        ),
      );
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect(slider.min, minGainDb);
      expect(slider.max, maxGainDb);
      expect(slider.divisions, 72);

      await tester.dragFrom(
        tester.getCenter(find.byType(Slider)),
        const Offset(400, 0),
      );
      await tester.pump();
      expect(last, isNotNull);
      expect(last!, greaterThan(6));
      expect(last!, lessThanOrEqualTo(maxGainDb));
    });

    test('fmtDb 格式：下限、0、正数', () {
      expect(fmtDb(-60), '-60 dB');
      expect(fmtDb(-70), '-60 dB'); // 越界钳位
      expect(fmtDb(0), '0 dB');
      expect(fmtDb(6), '+6 dB');
    });
  });

  group('StatusBadge', () {
    test('五种 tone 语义色互不相同（随主题解析）', () {
      for (final palette in [HbPalette.light, HbPalette.dark]) {
        final colors = BadgeTone.values
            .map((tone) => tone.color(palette))
            .toSet();
        expect(colors.length, BadgeTone.values.length);
      }
    });

    testWidgets('渲染标签与圆点', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: StatusBadge(label: '已连接', tone: BadgeTone.ok),
          ),
        ),
      );
      expect(find.text('已连接'), findsOneWidget);
    });
  });

  group('MuteButton', () {
    testWidgets('点击切换静音回调', (tester) async {
      bool? last;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MuteButton(muted: false, onChanged: (m) => last = m),
          ),
        ),
      );
      await tester.tap(find.byType(IconButton));
      expect(last, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MuteButton(muted: true, onChanged: (m) => last = m),
          ),
        ),
      );
      await tester.tap(find.byType(IconButton));
      expect(last, isFalse);
    });
  });

  group('HbCard', () {
    testWidgets('onTap 回调', (tester) async {
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HbCard(onTap: () => tapped = true, child: const Text('card')),
          ),
        ),
      );
      await tester.tap(find.text('card'));
      expect(tapped, isTrue);
    });
  });

  test('linkStateLabel 映射', () {
    const s = Strings.en;
    expect(linkStateLabel(s, SenderLinkState.idle), s.linkIdle);
    expect(linkStateLabel(s, SenderLinkState.connected), s.linkConnected);
  });

  group('ZCode 设计令牌', () {
    test('浅色主题：中性灰阶、主按钮黑底、无圆角胶囊', () {
      final theme = AppTheme.light();
      expect(theme.scaffoldBackgroundColor, AppColor.background);
      expect(theme.colorScheme.primary, AppColor.foreground);
      // ZCode 浅色主题不用品牌蓝做按钮底色；蓝只做强调/信息。
      expect(theme.colorScheme.primary, isNot(AppColor.brand));
      expect(AppColor.background, const Color(0xFFF8F8F8));
      expect(AppColor.sidebar, const Color(0xFFF0F0F0));
      expect(AppColor.foreground, const Color(0xFF262626));
      // 圆角尺度必须是 2/4/6/8/12，不能回到 Material 的 20+ 胶囊。
      expect(Dimens.radiusXl, 12);
      expect(Dimens.radiusMd, 6);
    });

    test('组件尺寸：按 ZCode 源码——设置行控件 36 高、下拉项 min-h 28、标题栏 38 高', () {
      expect(Dimens.controlHeight, 32);
      expect(Dimens.titleBarHeight, 38);
      expect(TokControl.fieldHeight, 36);
      expect(TokSelect.itemMinHeight, 28);
    });

    test('语义色：成功绿/警告橙/失败红互不相同且不等于品牌色', () {
      for (final palette in [HbPalette.light, HbPalette.dark]) {
        expect(palette.ok, isNot(palette.warn));
        expect(palette.warn, isNot(palette.bad));
        expect(palette.ok, isNot(palette.brand));
      }
    });
  });
}
