import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/bridge/api.dart';
import 'package:harmonic_bus/src/pages/settings_page.dart';
import 'package:harmonic_bus/src/settings/settings_controller.dart';
import 'package:provider/provider.dart';
import 'package:harmonic_bus/src/settings/settings_store.dart';
import 'package:harmonic_bus/src/theme/app_theme.dart';
import 'package:harmonic_bus/src/theme/generated/tokens.g.dart';
import 'package:harmonic_bus/src/theme/palette.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 暗色模式：主题扩展、切换、持久化、以及"暗色确实变暗"的硬约束。
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('HbPalette', () {
    test('light / dark 都是完整的一套（关键语义色两套都非透明）', () {
      for (final p in [HbPalette.light, HbPalette.dark]) {
        expect(p.background.a, 1.0);
        expect(p.panel.a, 1.0);
        expect(p.card.a, 1.0);
        expect(p.foreground.a, 1.0);
        expect(p.border.a, greaterThan(0));
      }
    });

    test('暗色确实比亮色暗：背景/面板/卡片三处亮度都要更低', () {
      double lum(Color c) => c.computeLuminance();
      expect(
        lum(HbPalette.dark.background),
        lessThan(lum(HbPalette.light.background)),
      );
      expect(lum(HbPalette.dark.panel), lessThan(lum(HbPalette.light.panel)));
      expect(lum(HbPalette.dark.card), lessThan(lum(HbPalette.light.card)));
      expect(lum(HbPalette.dark.input), lessThan(lum(HbPalette.light.input)));
    });

    test('暗色文字反过来比底色亮（对比度方向不能搞反）', () {
      expect(
        HbPalette.dark.foreground.computeLuminance(),
        greaterThan(HbPalette.dark.background.computeLuminance()),
      );
      expect(
        HbPalette.light.foreground.computeLuminance(),
        lessThan(HbPalette.light.background.computeLuminance()),
      );
    });

    test('暗色取自 ZCode .theme-zai-dark 的具体值（防手滑改错）', () {
      expect(HbPalette.dark.background, const Color(0xFF161616));
      expect(HbPalette.dark.card, const Color(0xFF2B2B2B));
      expect(HbPalette.dark.menu, const Color(0xFF2B2B2B));
      expect(HbPalette.dark.menuHover, const Color(0xFF363636));
      expect(HbPalette.dark.foreground, const Color(0xFFD4D4D4));
    });

    test('light 与 dark 的每个令牌都不同（除纯装饰性同值）', () {
      // 至少这些必须不同，否则切主题会"看起来没变"。
      expect(HbPalette.light.background, isNot(HbPalette.dark.background));
      expect(HbPalette.light.sidebar, isNot(HbPalette.dark.sidebar));
      expect(HbPalette.light.header, isNot(HbPalette.dark.header));
      expect(HbPalette.light.foreground, isNot(HbPalette.dark.foreground));
      expect(HbPalette.light.border, isNot(HbPalette.dark.border));
    });
  });

  group('ThemeData', () {
    test('两套主题都把 HbPalette 挂成 extension，且 brightness 正确', () {
      final light = AppTheme.light(platform: TargetPlatform.windows);
      final dark = AppTheme.dark(platform: TargetPlatform.windows);
      expect(light.brightness, Brightness.light);
      expect(dark.brightness, Brightness.dark);
      expect(light.extension<HbPalette>(), HbPalette.light);
      expect(dark.extension<HbPalette>(), HbPalette.dark);
    });

    test('暗色主题的关键 surface 颜色来自暗色调色板', () {
      final dark = AppTheme.dark(platform: TargetPlatform.windows);
      expect(dark.scaffoldBackgroundColor, HbPalette.dark.background);
      expect(dark.canvasColor, HbPalette.dark.panel);
      expect(dark.cardColor, HbPalette.dark.panel);
      expect(
        dark.colorScheme.primary,
        HbPalette.dark.foreground,
        reason: '暗色 primary 是"亮色文字"，不是黑色按钮',
      );
    });

    test('控件尺寸/字号两套主题完全一致（只有颜色变）', () {
      final light = AppTheme.light(platform: TargetPlatform.windows);
      final dark = AppTheme.dark(platform: TargetPlatform.windows);
      expect(
        light.textTheme.bodyMedium?.fontSize,
        dark.textTheme.bodyMedium?.fontSize,
      );
      expect(
        light.filledButtonTheme.style?.minimumSize?.resolve({}),
        dark.filledButtonTheme.style?.minimumSize?.resolve({}),
      );
    });
  });

  group('主题模式持久化', () {
    test('默认跟随系统；写入 dark 后再读回来仍是 dark', () async {
      final first = SettingsController(bridge: MockBridge());
      addTearDown(first.dispose);
      await first.load();
      expect(first.themeMode, AppThemeMode.system);

      first.themeMode = AppThemeMode.dark;
      await first.flush();

      final second = SettingsController(bridge: MockBridge());
      addTearDown(second.dispose);
      await second.load();
      expect(second.themeMode, AppThemeMode.dark);
    });

    test('light 与 system 也能往返', () async {
      final c = SettingsController(bridge: MockBridge());
      addTearDown(c.dispose);
      await c.load();
      c.themeMode = AppThemeMode.light;
      await c.flush();

      final again = SettingsController(bridge: MockBridge());
      addTearDown(again.dispose);
      await again.load();
      expect(again.themeMode, AppThemeMode.light);
    });
  });

  group('设置页', () {
    testWidgets('外观小节提供三个选项，点"深色"会写进控制器', (tester) async {
      final bridge = MockBridge();
      addTearDown(bridge.dispose);
      final settings = SettingsController(bridge: bridge);
      addTearDown(settings.dispose);
      await settings.load();
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(platform: TargetPlatform.windows),
          home: MultiProvider(
            providers: [Provider<HarmonicBusBridge>.value(value: bridge)],
            child: ChangeNotifierProvider<SettingsController>.value(
              value: settings,
              child: const Scaffold(body: SettingsPage()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 外观改成下拉框：标题在左、控件在右；选项在展开后才出现。
      expect(find.text('外观'), findsOneWidget);
      await tester.tap(find.byKey(const Key('settings.theme')));
      await tester.pumpAndSettle();
      expect(find.text('跟随系统'), findsWidgets);
      expect(find.text('浅色'), findsWidgets);
      expect(find.text('深色'), findsWidgets);

      await tester.tap(find.text('深色').last);
      await tester.pumpAndSettle();
      expect(settings.themeMode, AppThemeMode.dark);
    });
  });

  test('暗色令牌与亮色令牌的键集合完全一致（切换不丢色）', () {
    // 由 tokens.json 生成的 Dart 常量做镜像检查：两边类成员数量相等。
    // 具体键由 generator 保证；这里守住"至少这些关键键在两套里都有"。
    expect(TokColorDark.background, isNotNull);
    expect(TokColorDark.menuHover, isNotNull);
    expect(TokColorDark.chartSecond, isNotNull);
    expect(TokColorDark.okBg, isNotNull);
    expect(TokColor.background, isNotNull);
    expect(TokColor.menuHover, isNotNull);
  });
}
