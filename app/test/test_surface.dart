import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 桌面窗口默认 1120x780（见 desktop_shell.dart 的 initDesktopHost）。
///
/// flutter_test 默认视口只有 800x600，页面里的列表会把下半部分内容推到
/// 视口外——`tap(find.text(...))` 不会自动滚动，于是"点不到"的失败与真实
/// 布局缺陷混在一起。按真实窗口尺寸布局，让触达不到的失败只剩真的缺陷。
/// [height] 默认 780（真实窗口）；个别用例（如接收端两路源同时在场、
/// 卡片又比较高的场景）可以调高，避免内容落到懒构建视口外导致 find 找不到。
void useDesktopSurface(WidgetTester tester, {double height = 780}) {
  tester.view.physicalSize = Size(1120, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}
