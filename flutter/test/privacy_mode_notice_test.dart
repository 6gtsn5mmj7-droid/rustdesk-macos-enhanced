import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/privacy_mode_notice.dart';

void main() {
  testWidgets(
    'stationary pointer and keyboard stay on the canvas until auto-dismiss',
    (tester) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      final visible = ValueNotifier(false);
      addTearDown(visible.dispose);
      double? y;
      var exits = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                Positioned.fill(
                  child: MouseRegion(
                    onEnter: (e) => y = e.localPosition.dy,
                    onHover: (e) => y = e.localPosition.dy,
                    onExit: (_) => exits++,
                    child: TextField(focusNode: focus),
                  ),
                ),
                ValueListenableBuilder<bool>(
                  valueListenable: visible,
                  builder: (_, show, __) => show
                      ? PrivacyModeNotice(
                          pointerY: y,
                          message: 'Privacy',
                          closeLabel: 'Close',
                          onDismissed: () => visible.value = false,
                        )
                      : const SizedBox.shrink(),
                ),
              ],
            ),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(380, 70));
      await mouse.moveTo(const Offset(410, 95));
      expect(y, 95);
      visible.value = true;
      await tester.pump();
      expect(tester.getTopLeft(find.text('Privacy')).dy, greaterThan(95));
      expect(focus.hasFocus, isTrue);
      expect(exits, 0);
      await tester.enterText(find.byType(TextField), 'still typing');
      await tester.pump(const Duration(milliseconds: 2999));
      expect(find.text('Privacy'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('Privacy'), findsNothing);
      expect(find.text('still typing'), findsOneWidget);

      visible.value = true;
      await tester.pump();
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.text('Privacy'), findsNothing);
      await mouse.removePointer();
    },
  );
}
