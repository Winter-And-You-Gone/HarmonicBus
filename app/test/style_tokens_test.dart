import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/theme/app_theme.dart';
import 'package:harmonic_bus/src/theme/generated/tokens.g.dart';
import 'package:harmonic_bus/src/theme/metrics.dart';
import 'package:harmonic_bus/src/widgets/hb_dropdown.dart';
import 'package:harmonic_bus/src/widgets/hb_field.dart';

/// 样式单一来源：令牌 → 主题 → 组件。这些断言的作用是让"同一种控件长得
/// 不一样"（输入框 vs 下拉框、桌面 vs 手机）在测试里就失败，而不是靠肉眼。
void main() {
  group('令牌唯一来源', () {
    test('生成令牌与 ui-contract/tokens.json 的关键值一致', () {
      // 抽查跨端最关键的一组数字：改 tokens.json 后忘了重新生成，这里会挂。
      expect(TokColor.background, const Color(0xFFF8F8F8));
      expect(TokColor.sidebar, const Color(0xFFF0F0F0));
      expect(TokColor.foreground, const Color(0xFF262626));
      expect(TokColor.brandButton, const Color(0xFF000000));
      expect(TokColor.accent, const Color(0xFFEBF4FF));
      expect(TokDimens.radiusMd, 6);
      expect(TokDimens.radiusLg, 8);
      expect(TokControl.fieldHeight, 32);
      expect(TokControl.fieldHeightMobile, 48);
      expect(TokControl.tapTargetMin, 48);
      expect(TokSelect.panelRadius, 8);
      expect(TokText.bodyMedium, 14);
      expect(TokWeight.regular, 400);
      expect(TokWeight.strong, 700);
    });

    test('AppColor / Dimens 是生成令牌的别名（不再各自写死）', () {
      expect(AppColor.background, TokColor.background);
      expect(AppColor.border, TokColor.border);
      expect(AppColor.warn, TokColor.warn);
      expect(Dimens.radiusMd, TokDimens.radiusMd);
      expect(Dimens.controlHeight, TokControl.buttonHeight);
      expect(Dimens.titleBarHeight, TokControl.titleBarHeight);
    });
  });

  group('输入框随平台放大（安卓端偏小的根治）', () {
    test('触摸平台 48 高 + 字号 15；桌面 32 高 + 字号 14', () {
      final desktop = AppTheme.light(platform: TargetPlatform.windows);
      final mobile = AppTheme.light(platform: TargetPlatform.android);

      expect(desktop.inputDecorationTheme.constraints?.minHeight, 32);
      expect(mobile.inputDecorationTheme.constraints?.minHeight, 48);
      expect(mobile.inputDecorationTheme.contentPadding, isNotNull);
      expect(
        (mobile.inputDecorationTheme.hintStyle?.fontSize ?? 0) >
            (desktop.inputDecorationTheme.hintStyle?.fontSize ?? 0),
        isTrue,
      );
      // 按钮同一套档位：桌面 32（size=lg），触摸平台 48（触摸目标）。
      expect(
        desktop.filledButtonTheme.style?.minimumSize?.resolve({})?.height,
        32,
      );
      expect(
        mobile.filledButtonTheme.style?.minimumSize?.resolve({})?.height,
        48,
      );
    });

    testWidgets('渲染高度：桌面 ≈38、安卓 ≈48', (tester) async {
      Future<double> heightFor(TargetPlatform platform) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(platform: platform),
            home: Scaffold(
              body: Center(
                child: SizedBox(width: 240, child: HbTextField(label: '设备名')),
              ),
            ),
          ),
        );
        // 主题切换是 200ms 的 AnimatedTheme：不 settle 会读到上一个平台。
        await tester.pumpAndSettle();
        // 量输入框本体：HbTextField 外面还挂了标签行（框外标签）。
        return tester.getSize(find.byType(TextField)).height;
      }

      final desktop = await heightFor(TargetPlatform.windows);
      final mobile = await heightFor(TargetPlatform.android);
      expect(desktop, closeTo(32, 2), reason: '桌面输入框应约 32 高，实际 $desktop');
      expect(mobile, closeTo(48, 2), reason: '安卓输入框应约 48 高，实际 $mobile');
      expect(mobile - desktop, greaterThanOrEqualTo(8));
    });

    testWidgets('下拉框闭合态与输入框同高（同一份 InputDecoration）', (tester) async {
      Future<Size> pumpBoth(TargetPlatform platform) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(platform: platform),
            home: Scaffold(
              body: Column(
                children: [
                  SizedBox(
                    width: 240,
                    child: HbTextField(
                      fieldKey: const Key('field'),
                      label: '设备名',
                    ),
                  ),
                  SizedBox(
                    width: 240,
                    child: AudioDeviceDropdown(
                      fieldKey: const Key('select'),
                      label: '采集设备',
                      defaultLabel: '默认设备',
                      devices: const ['扬声器'],
                      value: null,
                      onChanged: (_) {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        return tester.getSize(find.byKey(const Key('select')));
      }

      final desktop = await pumpBoth(TargetPlatform.windows);
      expect(
        desktop.height,
        closeTo(32, 2),
        reason: '下拉框应与桌面输入框同高，实际 ${desktop.height}',
      );

      final mobile = await pumpBoth(TargetPlatform.android);
      expect(
        mobile.height,
        closeTo(48, 2),
        reason: '下拉框应与安卓输入框同高，实际 ${mobile.height}',
      );
    });
  });

  group('HbMetrics 是控件尺寸的唯一入口', () {
    testWidgets('触摸/桌面档位来自 ThemeData.platform', (tester) async {
      late HbMetrics desktop;
      late HbMetrics mobile;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(platform: TargetPlatform.android),
          home: Builder(
            builder: (context) {
              mobile = HbMetrics.of(context);
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(platform: TargetPlatform.windows),
          home: Builder(
            builder: (context) {
              desktop = HbMetrics.of(context);
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(mobile.touch, isTrue);
      expect(mobile.fieldHeight, TokControl.fieldHeightMobile);
      expect(desktop.touch, isFalse);
      expect(desktop.fieldHeight, TokControl.fieldHeight);
      // 触摸目标不小于 44：后续新增控件不会把这条踩回去。
      expect(mobile.tapTarget, greaterThanOrEqualTo(44));
    });
  });
}
