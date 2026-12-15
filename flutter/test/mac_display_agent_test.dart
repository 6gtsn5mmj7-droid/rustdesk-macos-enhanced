import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/mac_display_agent.dart';

void main() {
  testWidgets('only an idle assistant offers quit and restart stays local', (
    tester,
  ) async {
    final actions = <String>[];
    Future<void> display(String status) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 300,
            child: MacDisplayAgentControls(
              status: status,
              onAction: actions.add,
            ),
          ),
        ),
      ),
    );
    for (final status in ['active', 'recovering']) {
      await display(status);
      await tester.tap(find.text('退出显示助手'));
      expect(actions, isEmpty);
    }
    await display('running');
    await tester.tap(find.text('预设虚拟屏配对…'));
    await tester.tap(find.text('退出显示助手'));
    await display('stopped');
    await tester.tap(find.text('启动显示助手'));
    expect(actions, ['settings', 'quit', 'start']);
    await display('waiting');
    expect(find.text('启动显示助手'), findsNothing);
    expect(find.textContaining('后台服务'), findsOneWidget);
    await display('upgrade');
    await tester.tap(find.text('更新显示助手'));
    expect(actions.last, 'install');
    expect(tester.takeException(), isNull);
  });
}
