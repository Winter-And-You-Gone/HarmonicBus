import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/src/theme/app_theme.dart';
import 'package:harmonic_bus/src/widgets/hb_dropdown.dart';
import 'package:harmonic_bus/src/widgets/hb_field.dart';

/// ZCode 表单控件的两个关键观感（现场反馈"输入框和下拉框没有完全复刻"）：
///
/// 1. 聚焦 / 展开时底色转 `neutral-50`（#fafafa），不是一直纯白；
/// 2. 下拉箭头是 1px 折线自绘，菜单项高亮整行铺满、不自带圆角。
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

  testWidgets('输入框：未聚焦纯白，聚焦转 #fafafa，失焦回纯白', (tester) async {
    await tester.pumpWidget(host(const HbTextField(label: '群组名称')));
    expect(fillOf(tester), AppColor.input);
    expect(AppColor.input, const Color(0xFFFFFFFF));

    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(fillOf(tester), AppColor.inputFocused);
    expect(AppColor.inputFocused, const Color(0xFFFAFAFA));

    // 失焦（点空白处）回到未激活态。
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(fillOf(tester), AppColor.input);
  });

  testWidgets('下拉框：闭合纯白，展开转 #fafafa，选中后回纯白', (tester) async {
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
    expect(fillOf(tester), AppColor.inputFocused);

    await tester.tap(find.text('扬声器 B'));
    await tester.pumpAndSettle();
    expect(value, 'b');
    expect(fillOf(tester), AppColor.input);
  });

  test('菜单项高亮整行铺满：项本身不带圆角（面板才有）', () {
    final theme = AppTheme.light();
    final shape = theme.menuButtonTheme.style?.shape?.resolve({});
    expect(shape, isA<RoundedRectangleBorder>());
    expect((shape! as RoundedRectangleBorder).borderRadius, BorderRadius.zero);
  });
}
