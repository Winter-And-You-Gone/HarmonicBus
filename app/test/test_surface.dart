import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 桌面窗口默认 1120x780（见 desktop_shell.dart 的 initDesktopHost）。
///
/// flutter_test 默认视口只有 800x600，页面里的列表会把下半部分内容推到
/// 视口外——`tap(find.text(...))` 不会自动滚动，于是"点不到"的失败与真实
/// 布局缺陷混在一起。按真实窗口尺寸布局，让触达不到的失败只剩真的缺陷。
void useDesktopSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1120, 780);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}
