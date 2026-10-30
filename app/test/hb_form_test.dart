import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/theme/app_theme.dart';
import 'package:harmonic_bus/src/theme/generated/tokens.g.dart';
import 'package:harmonic_bus/src/widgets/hb_dropdown.dart';
import 'package:harmonic_bus/src/widgets/hb_field.dart';
import 'package:harmonic_bus/src/widgets/hb_select.dart';

/// ZCode 表单控件的观感（现场反馈"输入框和下拉框没有完全复刻"）：
///
/// 1. 聚焦 / 展开只加深描边，底色不变（源码：zai-light 的 input-focused == input）；
/// 2. 控件高度按 ZCode `size=lg`：桌面 32、触摸 48；
/// 3. 标签在框外上方独立一行，不压进 1px 描边的缺口；
/// 4. 下拉面板与触发器同宽、面板内边距 p-1、选项之间 gap-0.5；
/// 5. 下拉箭头是 1px 折线自绘，展开不旋转；
/// 6. 打开时高亮落在已选项上（radix 行为），选中项本身没有底色只有勾。
void main() {
  Widget host(Widget child) => MaterialApp(
    // flutter_test 默认平台是 android（触摸档 48 高）；下拉框的像素级规格
    // 是桌面档，所以这里显式声明 windows。
    theme: AppTheme.light(platform: TargetPlatform.windows),
    home: Scaffold(
      body: Center(child: SizedBox(width: 320, child: child)),
    ),
  );

  Widget dropdown({String? value, ValueChanged<String>? onChanged}) =>
      HbDropdown<String>(
        label: '采集设备',
        value: value ?? 'a',
        items: const [
          HbDropdownItem(value: 'a', label: '扬声器 A'),
          HbDropdownItem(value: 'b', label: '扬声器 B'),
          HbDropdownItem(value: 'c', label: '耳机 C'),
        ],
        onChanged: onChanged ?? (_) {},
      );

  /// 触发器是 HbSelect 子树里的第一个 AnimatedContainer（选项的在 Overlay 里）。
  BoxDecoration triggerDecoration(WidgetTester tester) {
    final container = tester.widget<AnimatedContainer>(
      find
          .descendant(
            of: find.byType(HbSelect<String>),
            matching: find.byType(AnimatedContainer),
          )
          .first,
    );
    return container.decoration! as BoxDecoration;
  }

  double triggerHeight(WidgetTester tester) => tester
      .getSize(
        find
            .descendant(
              of: find.byType(HbSelect<String>),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      )
      .height;

  /// 输入框的外框（自绘）：HbTextField 子树里唯一的 AnimatedContainer。
  AnimatedContainer inputBox(WidgetTester tester) =>
      tester.widget<AnimatedContainer>(
        find
            .descendant(
              of: find.byType(HbTextField),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );

  BoxDecoration inputDecoration(WidgetTester tester) =>
      inputBox(tester).decoration! as BoxDecoration;

  Color inputBorderColor(WidgetTester tester) =>
      (inputDecoration(tester).border! as Border).top.color;

  Future<void> hoverAt(WidgetTester tester, Offset target) async {
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await tester.pump();
    await mouse.moveTo(target);
    await tester.pumpAndSettle();
  }

  testWidgets('输入框：聚焦只加深描边，底色始终纯白（源码口径）', (tester) async {
    await tester.pumpWidget(host(const HbTextField(label: '群组名称')));
    expect(inputDecoration(tester).color, AppColor.input);
    expect(inputBorderColor(tester), AppColor.border);
    expect(AppColor.input, const Color(0xFFFFFFFF));

    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    // 源码事实：zai-light 的 input-focused 就是 input 本身，聚焦不改底色，
    // 只把描边换成 border-hover（#0d0d0d26）。
    expect(AppColor.inputFocused, AppColor.input);
    expect(inputDecoration(tester).color, AppColor.input);
    expect(inputBorderColor(tester), AppColor.borderHover);

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(inputDecoration(tester).color, AppColor.input);
    expect(inputBorderColor(tester), AppColor.border);
  });

  testWidgets('输入框：鼠标悬停描边加深（ZCode hover:border-input-border-hover）', (
    tester,
  ) async {
    await tester.pumpWidget(host(const HbTextField(label: '设备名')));
    expect(inputBorderColor(tester), AppColor.border);

    // 旧实现走 InputDecorationTheme，没有 hover 状态位，悬停毫无反馈；
    // 现在和下拉框共用 hbControlBorderColor，两者行为一致。
    await hoverAt(tester, tester.getCenter(find.byType(TextField)));
    expect(inputBorderColor(tester), AppColor.borderHover);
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
      // 高度由外层自绘框决定（TextField 本身只是行内文本），所以量外框。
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
    expect(desktop, closeTo(TokControl.fieldHeight, 1));
    expect(mobile, closeTo(TokControl.fieldHeightMobile, 1));
    expect(desktop, 32);
    expect(mobile, 48);
  });

  testWidgets('标签在框外上方：不与输入框本体重叠', (tester) async {
    await tester.pumpWidget(host(const HbTextField(label: '采集设备')));
    final labelRect = tester.getRect(find.text('采集设备'));
    final boxRect = tester.getRect(
      find
          .descendant(
            of: find.byType(HbTextField),
            matching: find.byType(AnimatedContainer),
          )
          .first,
    );
    expect(labelRect.bottom, lessThanOrEqualTo(boxRect.top + 1));
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.decoration?.labelText, isNull);
  });

  testWidgets('下拉触发器：高度/圆角/描边/底色全部走令牌，且不用 InputDecorator', (tester) async {
    await tester.pumpWidget(host(dropdown()));
    await tester.pumpAndSettle();

    // 自绘触发器：不再复用一个会二次分配内边距的 InputDecorator。
    expect(
      find.descendant(
        of: find.byType(HbSelect<String>),
        matching: find.byType(InputDecorator),
      ),
      findsNothing,
    );
    expect(triggerHeight(tester), TokControl.fieldHeight);
    expect(triggerHeight(tester), 32);

    final decoration = triggerDecoration(tester);
    expect(decoration.color, AppColor.input);
    expect(
      (decoration.borderRadius! as BorderRadius).topLeft.x,
      TokControl.radius,
    );
    expect((decoration.border! as Border).top.width, 1);
    expect((decoration.border! as Border).top.color, AppColor.border);
  });

  testWidgets('下拉面板与触发器同宽，项宽 = 触发器等宽减面板 p-1', (tester) async {
    await tester.pumpWidget(host(dropdown()));
    final triggerWidth = tester.getSize(find.byType(HbSelect<String>)).width;
    expect(triggerWidth, 320);

    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();

    final tiles = tester.widgetList<HbSelectItemTile>(
      find.byType(HbSelectItemTile),
    );
    expect(tiles.length, 3);
    for (final tile in tiles) {
      expect(tile.selected, isA<bool>());
    }
    final tileWidth = tester.getSize(find.byType(HbSelectItemTile).first).width;
    // CSS 是 border-box：面板宽度＝触发器宽度，内容区还要再扣掉两侧各 1px
    // 描边和 p-1 的 4px 内边距，所以选项宽 = 320 − (4+1)×2。
    expect(
      tileWidth,
      closeTo(triggerWidth - (TokSelect.panelPad + 1) * 2, 0.01),
    );
    expect(tileWidth, lessThan(triggerWidth));
  });

  testWidgets('item-aligned：选中项的顶边与触发器顶边对齐（前两项露在触发器上方）', (tester) async {
    // 选中第三项 'c'，展开后 'c' 应该正好压在触发器那一行上。
    await tester.pumpWidget(host(dropdown(value: 'c')));
    final triggerRect = tester.getRect(
      find
          .descendant(
            of: find.byType(HbSelect<String>),
            matching: find.byType(AnimatedContainer),
          )
          .first,
    );

    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();

    final tiles = find.byType(HbSelectItemTile);
    final selectedRect = tester.getRect(tiles.at(2));
    // 允许 1px 抗锯齿/描边误差。
    expect(
      selectedRect.top,
      closeTo(triggerRect.top, 1.0),
      reason: '选中项顶边应压在触发器顶边上，实际 ${selectedRect.top} vs ${triggerRect.top}',
    );
    // 前两项必须整体在触发器上方（这就是 item-aligned 的观感）。
    final firstRect = tester.getRect(tiles.at(0));
    expect(firstRect.bottom, lessThanOrEqualTo(triggerRect.top + 1));
  });

  testWidgets('展开时没有预置高亮；悬停后才出现灰块，选中项始终只有勾', (tester) async {
    await tester.pumpWidget(host(dropdown(value: 'b')));
    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();

    // 展开即无高亮：item-aligned 的面板盖住触发器，若预置高亮，选中项那一行
    // 会正好压在触发器上，看起来像"输入框自己变灰了"。
    var tiles = tester.widgetList<HbSelectItemTile>(
      find.byType(HbSelectItemTile),
    );
    expect(tiles.where((tile) => tile.highlighted), isEmpty);
    expect(tiles.elementAt(1).selected, isTrue);
    expect(find.byType(HbCheckIcon), findsOneWidget, reason: '选中项只有勾');

    // 鼠标移到第一项：高亮出现在第一项，选中项仍然没有底色，但勾还在。
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await tester.pump();
    await mouse.moveTo(tester.getCenter(find.byType(HbSelectItemTile).first));
    await tester.pumpAndSettle();

    tiles = tester.widgetList<HbSelectItemTile>(find.byType(HbSelectItemTile));
    expect(tiles.elementAt(0).highlighted, isTrue);
    expect(tiles.elementAt(1).highlighted, isFalse);
    expect(tiles.elementAt(1).selected, isTrue);
    expect(find.byType(HbCheckIcon), findsOneWidget, reason: '选中项只有勾，没有底色');
  });

  testWidgets('鼠标在两项之间移动：任何一帧都只能有一行高亮（回归：相邻两行同灰）', (tester) async {
    await tester.pumpWidget(host(dropdown(value: 'a')));
    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await tester.pump();

    int highlightedCount() => tester
        .widgetList<HbSelectItemTile>(find.byType(HbSelectItemTile))
        .where((tile) => tile.highlighted)
        .length;

    // 逐项移动，并且每一步都只 pump 一帧（而不是 settle）——旧实现用
    // 80ms 的 AnimatedContainer 做底色渐变，过渡期间"上一行在淡出、下一行在
    // 淡入"，一帧内会同时出现两条灰底。这里就是要抓住那种中间态。
    for (var index = 0; index < 3; index++) {
      await mouse.moveTo(
        tester.getCenter(find.byType(HbSelectItemTile).at(index)),
      );
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        highlightedCount(),
        1,
        reason: '第 $index 项：高亮行必须恰好一条，实际 $highlightedCount()',
      );
      // 底色也必须只有一处是 menuHover。
      final grey = tester
          .widgetList<Container>(find.byType(Container))
          .where(
            (container) =>
                container.decoration is BoxDecoration &&
                (container.decoration! as BoxDecoration).color ==
                    AppColor.menuHover,
          )
          .length;
      expect(grey, 1, reason: '第 $index 项：同一帧里只能有一块灰底，实际 $grey');
    }
  });

  testWidgets('桌面交互：再次点击收起、Esc 收起、点击外部收起', (tester) async {
    await tester.pumpWidget(host(dropdown()));

    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();
    expect(find.byType(HbSelectItemTile), findsWidgets);

    // 再次点击触发器 → 收起。
    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();
    expect(find.byType(HbSelectItemTile), findsNothing);

    // Esc 收起。
    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(HbSelectItemTile), findsNothing);

    // 点击面板之外收起。
    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byType(HbSelectItemTile), findsNothing);
  });

  testWidgets('键盘：方向键移动高亮，Enter 确认并回写值', (tester) async {
    String? picked;
    await tester.pumpWidget(
      host(dropdown(value: 'a', onChanged: (value) => picked = value)),
    );

    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();
    // 展开时无高亮（_highlight = -1），第一次 ↓ 落到第 1 项 'a'，
    // 第二次 ↓ 到 'b'，第三次 ↓ 到 'c'。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(picked, 'c');
    expect(find.byType(HbSelectItemTile), findsNothing);
  });

  testWidgets('第一次按 ↓ 落在第一项（展开态无预置高亮）', (tester) async {
    String? picked;
    await tester.pumpWidget(
      host(dropdown(value: 'c', onChanged: (value) => picked = value)),
    );

    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(picked, 'a');
  });

  testWidgets('闭合态没有 Material 投影；展开阴影来自自绘 BoxShadow', (tester) async {
    await tester.pumpWidget(host(dropdown()));
    await tester.pumpAndSettle();

    final closedRaised = tester
        .widgetList<Material>(find.byType(Material))
        .where((material) => material.elevation > 0)
        .toList();
    expect(closedRaised, isEmpty, reason: '闭合态不应存在 elevation > 0 的 Material');

    await tester.tap(find.byType(HbSelect<String>));
    await tester.pumpAndSettle();

    // 展开后仍然没有靠 elevation 撑起来的 Material：ZCode 的 shadow-md 是
    // CSS 双层投影，用 BoxShadow 画，Material 的 elevation 画不出那个收边。
    final openRaised = tester
        .widgetList<Material>(find.byType(Material))
        .where((material) => material.elevation > 0)
        .toList();
    expect(openRaised, isEmpty);

    final panel = tester.widget<Container>(
      find
          .ancestor(
            of: find.byType(HbSelectItemTile).first,
            matching: find.byType(Container),
          )
          .last,
    );
    final shadows = (panel.decoration! as BoxDecoration).boxShadow!;
    expect(shadows.length, 2, reason: 'shadow-md 是两层');
    expect(shadows.first.offset.dy, TokSelect.shadowOffsetY);
    expect(shadows.first.blurRadius, TokSelect.shadowBlur);
    expect(shadows.first.spreadRadius, TokSelect.shadowSpread);
  });
}
