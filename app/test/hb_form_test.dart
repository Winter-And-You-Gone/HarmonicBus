import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/theme/app_theme.dart';
import 'package:harmonic_bus/src/theme/generated/tokens.g.dart';
import 'package:harmonic_bus/src/widgets/hb_dropdown.dart';
import 'package:harmonic_bus/src/widgets/hb_field.dart';

/// ZCode 表单控件的观感（现场反馈"输入框和下拉框没有完全复刻"）：
///
/// 1. 聚焦 / 展开只加深描边，底色不变（源码：zai-light 的 input-focused == input）；
/// 2. 控件高度按 ZCode `size=lg`：桌面 32、触摸 48；
/// 3. 标签在框外上方独立一行，不压进 1px 描边的缺口；
/// 4. 下拉面板与锚点同宽；高亮块左右内缩 + 圆角，不贯穿面板；
/// 5. 下拉箭头是 1px 折线自绘。
void main() {
  Widget host(Widget child) => MaterialApp(
    theme: AppTheme.light(),
    home: Scaffold(
      body: Center(child: SizedBox(width: 320, child: child)),
    ),
  );

  Color? fillOf(WidgetTester tester) => tester
      .widget<InputDecorator>(find.byType(InputDecorator))
      .decoration
      .fillColor;

  testWidgets('输入框：聚焦只加深描边，底色始终纯白（源码口径）', (tester) async {
    await tester.pumpWidget(host(const HbTextField(label: '群组名称')));
    expect(fillOf(tester), AppColor.input);
    expect(AppColor.input, const Color(0xFFFFFFFF));

    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    // 源码事实：Zai Light 的 input-focused 就是 input 本身，不做底色变化。
    expect(AppColor.inputFocused, AppColor.input);
    expect(fillOf(tester), AppColor.input);

    // 失焦（点空白处）回到未激活态。
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(fillOf(tester), AppColor.input);
  });

  testWidgets('下拉框：闭合纯白，展开也不改底色，选中后仍纯白', (tester) async {
    String? value;
    await tester.pumpWidget(
      host(
        HbDropdown<String>(
          label: '采集设备',
          value: 'a',
          items: const [
            HbDropdownItem(value: 'a', label: '扬声器 A'),
            HbDropdownItem(value: 'b', label: '扬声器 B'),
          ],
          onChanged: (v) => value = v,
        ),
      ),
    );
    expect(fillOf(tester), AppColor.input);

    await tester.tap(find.byType(InkWell).first);
    await tester.pumpAndSettle();
    // ZCode 源码：zai-light 里 `--color-input-focused` 等于 `--color-input`，
    // 即展开/聚焦**不改底色**，反馈只有描边加深（v1.5.1 的 #fafafa 是误读
    // @theme 默认值，v1.5.4 按源码纠正）。
    expect(AppColor.inputFocused, AppColor.input);
    expect(fillOf(tester), AppColor.input);

    await tester.tap(find.text('扬声器 B'));
    await tester.pumpAndSettle();
    expect(value, 'b');
    expect(fillOf(tester), AppColor.input);
  });

  testWidgets('控件高度：桌面 32、触摸 48（ZCode size=lg = h-8）', (tester) async {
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
      await tester.pumpAndSettle();
      return tester.getSize(find.byType(TextField)).height;
    }

    final desktop = await heightFor(TargetPlatform.windows);
    final mobile = await heightFor(TargetPlatform.android);
    expect(desktop, closeTo(TokControl.fieldHeight, 1));
    expect(mobile, closeTo(TokControl.fieldHeightMobile, 1));
    // 源码口径：桌面 32（input size=lg），触摸平台放大到 48。
    expect(desktop, 32);
    expect(mobile, 48);
  });

  testWidgets('标签在框外上方：不与输入框本体重叠', (tester) async {
    await tester.pumpWidget(host(const HbTextField(label: '采集设备')));
    final labelRect = tester.getRect(find.text('采集设备'));
    final fieldRect = tester.getRect(find.byType(TextField));
    // 标签整体在输入框上方（允许 1px 抗锯齿误差）。
    expect(labelRect.bottom, lessThanOrEqualTo(fieldRect.top + 1));
    // 且不在 InputDecoration 里（那里会压到描边上）。
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.decoration?.labelText, isNull);
  });

  testWidgets('下拉面板与锚点同宽', (tester) async {
    await tester.pumpWidget(
      host(
        HbDropdown<String>(
          label: '采集设备',
          value: 'a',
          items: const [
            HbDropdownItem(value: 'a', label: '扬声器 A'),
            HbDropdownItem(value: 'b', label: '一个特别特别长的设备名字用来撑宽面板'),
          ],
          onChanged: (_) {},
        ),
      ),
    );
    final anchorWidth = tester.getSize(find.byType(InputDecorator)).width;
    await tester.tap(find.byType(InkWell).first);
    await tester.pumpAndSettle();
    // 面板宽度＝锚点宽度（不随长选项撑宽）；项宽再左右各减面板内边距 p-1
    // ——ZCode 的"高亮块不贯穿"来自 SelectContent 的 p-1，而不是选项自带 inset。
    final item = tester.getSize(find.byType(MenuItemButton).first);
    expect(
      item.width,
      closeTo(anchorWidth - TokSelect.menuPadX * 2, 1),
      reason: '项宽应为锚点宽减去面板左右内边距',
    );
    expect(item.width, lessThan(anchorWidth));
  });

  testWidgets('选中项没有底色（ZCode 实测只有勾），灰底只用于悬停', (tester) async {
    await tester.pumpWidget(
      host(
        HbDropdown<String>(
          label: '采集设备',
          value: 'a',
          items: const [
            HbDropdownItem(value: 'a', label: '扬声器 A'),
            HbDropdownItem(value: 'b', label: '扬声器 B'),
          ],
          onChanged: (_) {},
        ),
      ),
    );
    await tester.tap(find.byType(InkWell).first);
    await tester.pumpAndSettle();

    // 选中项（第一项）背景必须透明：ZCode 的选中反馈是右侧勾，不是浅蓝底。
    final buttons = tester.widgetList<MenuItemButton>(
      find.byType(MenuItemButton),
    );
    expect(buttons.length, 2);
    final selectedBg = buttons.first.style?.backgroundColor?.resolve({});
    expect(
      selectedBg == null || selectedBg == Colors.transparent,
      isTrue,
      reason: '选中项不应有底色，实际 $selectedBg',
    );
    // 且不能是品牌蓝系的浅蓝（历史错误）。
    expect(selectedBg, isNot(AppColor.accent));
  });

  testWidgets('闭合态下拉框：锚点必须是透明 Material，不引入投影', (tester) async {
    await tester.pumpWidget(
      host(
        HbDropdown<String>(
          label: '采集设备',
          value: 'a',
          items: const [HbDropdownItem(value: 'a', label: '扬声器 A')],
          onChanged: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 现场反馈"下拉框下方有阴影"：根因是 InkWell/InputDecorator 没有 Material
    // 祖先时，Flutter 会隐式插一个带 elevation 的 Material。锚点处必须是我们
    // 显式放的透明 Material，且整棵子树里不能出现 elevation > 0 的 Material。
    final anchorMaterial = tester.widget<Material>(
      find
          .ancestor(
            of: find.byType(InputDecorator),
            matching: find.byType(Material),
          )
          .first,
    );
    expect(anchorMaterial.type, MaterialType.transparency);
    expect(anchorMaterial.elevation, 0);

    // 闭合态不得有任何投影（v1.5.2 现场反馈的"灰块"）；面板阴影只在展开后出现，
    // 那条断言放到展开态用例里（ZCode SelectContent 本身就是 shadow-md）。
    final closedRaised = tester
        .widgetList<Material>(find.byType(Material))
        .where((m) => m.elevation > 0)
        .toList();
    expect(closedRaised, isEmpty, reason: '闭合态不应存在 elevation > 0 的 Material');

    await tester.tap(find.byType(InkWell).first);
    await tester.pumpAndSettle();
    final openRaised = tester
        .widgetList<Material>(find.byType(Material))
        .where((m) => m.elevation > 0)
        .toList();
    expect(openRaised, isNotEmpty, reason: '展开面板应有 ZCode 的 shadow-md 投影');
  });

  test('菜单项高亮：ZCode 规格是面板 p-1 留白 + 选项自身圆角，不贯穿面板', () {
    final theme = AppTheme.light();
    final shape = theme.menuButtonTheme.style?.shape?.resolve({});
    expect(shape, isA<RoundedRectangleBorder>());
    final radius = (shape! as RoundedRectangleBorder).borderRadius;
    expect(radius, BorderRadius.circular(TokSelect.itemRadius));
    expect(radius, isNot(BorderRadius.zero));
    // 高亮块不贴面板描边：留白由面板内边距提供。
    expect(TokSelect.menuPadX, greaterThan(0));
  });
}
