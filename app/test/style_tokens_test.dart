import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/theme/app_theme.dart';
import 'package:harmonic_bus/src/theme/palette.dart';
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

      // 输入框规格已从 InputDecorationTheme 搬到 HbTextField 自绘外框，
      // 数值仍只在 tokens 里：桌面 32/14、触摸 48/15。
      // （渲染级断言在 hb_form_test 的「控件高度：桌面 32、触摸 48」里。）
      expect(TokControl.fieldHeight, 32);
      expect(TokControl.fieldHeightMobile, 48);
      expect(TokControl.fieldFont, 14);
      expect(TokControl.fieldFontMobile, 15);
      expect(TokControl.radius, 8);
      // 主题里不应再配置任何输入框边框：那份 enabledBorder 会被 TextField
      // 优先采用，在自绘外框里再画一圈内嵌圆角矩形。
      expect(desktop.inputDecorationTheme.border, isNull);
      expect(desktop.inputDecorationTheme.enabledBorder, isNull);
      expect(desktop.inputDecorationTheme.focusedBorder, isNull);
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

    testWidgets('渲染高度：桌面 32、安卓 48', (tester) async {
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
        // 高度由自绘外框（AnimatedContainer）决定；内部的 TextField 只是
        // 行内文本，高度≈17，不能再拿它当"输入框高度"。
        return tester
            .getSize(
              find
                  .descendant(
                    of: find.byType(HbTextField),
                    matching: find.byType(AnimatedContainer),
                  )
                  .first,
            )
            .height;
      }

      final desktop = await heightFor(TargetPlatform.windows);
      final mobile = await heightFor(TargetPlatform.android);
      expect(desktop, closeTo(32, 2), reason: '桌面输入框应约 32 高，实际 $desktop');
      expect(mobile, closeTo(48, 2), reason: '安卓输入框应约 48 高，实际 $mobile');
      expect(mobile - desktop, greaterThanOrEqualTo(8));
    });

    testWidgets('下拉框闭合态与输入框同高（同一套 hbControlDecoration）', (tester) async {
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

  test('设置行版式令牌与 ZCode SettingsRow 一致', () {
    // ZCode: grid-cols-[minmax(0,1fr)_192px] gap-4 px-4 py-3
    expect(TokSettings.controlWidth, 192);
    expect(TokSettings.controlWidthWide, 280);
    expect(TokSettings.rowPadX, 16);
    expect(TokSettings.rowPadY, 12);
    expect(TokSettings.columnGap, 16);
  });

  test('组件主题里自建的 TextStyle 必须带 CJK 回退（否则中文显示成方块）', () {
    // 回归：日志目录按钮曾整串显示 tofu，因为 textButtonTheme 的 TextStyle
    // 没有 fontFamilyFallback，而组件主题里的样式不继承 ThemeData 级回退。
    const style = AppTheme.baseTextStyle;
    expect(style.fontFamily, AppTheme.fontFamily);
    expect(style.fontFamilyFallback, contains('Microsoft YaHei'));
    final button = AppTheme.light(platform: TargetPlatform.windows)
        .textButtonTheme
        .style
        ?.textStyle
        ?.resolve({});
    expect(button?.fontFamilyFallback, contains('Microsoft YaHei'));
  });

  test('分组标题在卡片外：标题字号 16、行标题 14（ZCode 实拍量得）', () {
    // 2x 截图量：分组标题墨迹高 31px ≈ 16px 字号；描述 28px ≈ 14px。
    expect(TokText.headlineMedium, 16);
    expect(TokText.bodyMedium, 14);
  });

  test('列表选中底色用中性 selected，不用 accent（暗色 accent 是海军蓝）', () {
    // accent 是「强调色」（浅色 #EBF4FF / 暗色 #001D3D），拿它当列表选中底色
    // 在暗色下会渲染成一块深海军蓝，观感突兀。列表选中一律用中性 selected。
    expect(HbPalette.light.selected, isNot(HbPalette.light.accent));
    expect(HbPalette.dark.selected, isNot(HbPalette.dark.accent));
    // 中性：R=G=B（没有色相偏移）。
    for (final p in [HbPalette.light.selected, HbPalette.dark.selected]) {
      final argb = p.toARGB32();
      final r = (argb >> 16) & 0xFF;
      final g = (argb >> 8) & 0xFF;
      final b = argb & 0xFF;
      expect(r, g, reason: '选中底色不应带蓝色偏移');
      expect(g, b, reason: '选中底色不应带蓝色偏移');
    }
  });

  test('侧栏几何对齐 ZCode 设置页实拍（2x 截图量得）', () {
    // 截图量得（逻辑值）：栏宽 270、项 9..246（237 宽）、高 32、行距 36、
    // 圆角 12、图标墨迹 14（x 20..34）、文字 left 43。
    expect(TokControl.sidebarWidth, 270);
    expect(TokNav.itemHeight, 32);
    expect(TokNav.itemGap, 4);
    expect(TokNav.radius, 12);
    expect(TokNav.listPadLeft, 9);
    expect(TokNav.itemPadLeft, 10);
    // 图标盒是 16（lucide `size-4`），不是量到的墨迹 14：lucide 图标在 24
    // 视口内自身留白约 1/12，14 的墨迹对应 16 的盒子。第一版把盒子设成 14，
    // 结果整个侧栏的图标偏小一圈。
    expect(TokNav.iconSize, 16);
    expect(TokNav.iconGap, 8);
    expect(TokNav.labelFont, 14);
    // 文字起点恒等式：列表左距 + 项内左距 + 图标盒 + 图标间距 = 43
    // 9 + 10 + 16 + 8 = 43 ✓（盒 16、墨迹 14，两侧各留 1）
    final textLeft =
        TokNav.listPadLeft +
        TokNav.itemPadLeft +
        TokNav.iconSize +
        TokNav.iconGap;
    expect(textLeft, 43);
    // 项宽 = 270 - 左 9 - 右 24 = 237 ✓
    expect(
      TokControl.sidebarWidth - TokNav.listPadLeft - TokNav.listPadRight,
      237,
    );
  });

  test('暗色侧栏比内容区亮一档（ZCode 设置页：侧栏 #2B2B2B / 内容 #161616）', () {
    expect(HbPalette.dark.sidebar, const Color(0xFF2B2B2B));
    expect(HbPalette.dark.background, const Color(0xFF161616));
    expect(
      HbPalette.dark.sidebar.computeLuminance(),
      greaterThan(HbPalette.dark.background.computeLuminance()),
    );
  });
}
