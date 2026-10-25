import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';

void main() {
  testWidgets('应用冒烟：根组件以 MockBridge 正常渲染首页', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge));
    expect(find.text('HarmonicBus'), findsOneWidget);
    expect(find.text('选择角色'), findsOneWidget);
  });
}
