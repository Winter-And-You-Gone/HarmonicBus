import 'package:flutter_test/flutter_test.dart';
import 'package:harmonic_bus/main.dart';
import 'package:harmonic_bus/src/bridge/mock_bridge.dart';
import 'package:harmonic_bus/src/pages/shell_page.dart';

void main() {
  testWidgets('应用冒烟：根组件以 MockBridge 渲染单壳侧栏', (tester) async {
    final bridge = MockBridge();
    addTearDown(bridge.dispose);
    await tester.pumpWidget(HarmonicBusApp(bridge: bridge));
    expect(find.text('HarmonicBus'), findsOneWidget);
    expect(find.byKey(navCaptureKey), findsOneWidget);
    expect(find.byKey(navReceiveKey), findsOneWidget);
    expect(find.byKey(navSettingsKey), findsOneWidget);
    expect(find.byKey(shellContentTitleKey), findsOneWidget);
  });
}
