import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/widgets/mac_resize_layer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/desktop/widgets/mac_display_wait.dart';
import 'package:flutter_hbb/models/mac_display_transition.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const current = Size(1440, 900);
  const target = Size(1728, 1084);

  testWidgets('leaving a ready tab disposes idle connection and resize layers',
      (tester) async {
    final size = ValueNotifier<Size?>(null);
    await tester.pumpWidget(MaterialApp(home: Stack(children: [
      const MacWaitFade(),
      MacResizeLayer(target: size, capture: () async => null, label: 'Resize'),
    ])));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'an early HDR frame requests one refresh when metadata catches up',
      (tester) async {
    final change = MacDisplayTransition();
    change.start(3, target, current);
    expect(change.needsRefresh(3, target), isFalse);
    change.frame(3, current);
    expect(change.needsRefresh(4, target), isFalse);
    expect(change.needsRefresh(3, current), isFalse);
    expect(change.needsRefresh(3, target), isTrue);
    expect(change.needsRefresh(3, target), isFalse);
    change.frame(3, target);
    await tester.pump(const Duration(milliseconds: 190));
    expect(change.pending, isFalse);
  });

  testWidgets(
      'one cover spans window changes, request debounce and decoder reset',
      (tester) async {
    final change = MacDisplayTransition();
    final shown = <Size?>[];
    change.visible.addListener(() => shown.add(change.visible.value));
    change.preview(3);
    expect(change.visible.value, Size.zero);
    change.preview(3, target);
    change.windowSettled();
    await tester.pump(const Duration(milliseconds: 740));
    expect(change.visible.value, target);
    change.frame(3, target); // no request has been sent yet
    change.start(3, target, current);
    change.frame(4, target);
    change.frame(3, current);
    change.selectionChanged([4, 3]);
    await tester.pump(const Duration(milliseconds: 300));
    expect(change.visible.value, target);
    change.frame(3, target);
    await tester.pump(const Duration(milliseconds: 130));
    change.frame(3, target);
    expect(change.visible.value, target);
    await tester.pump(const Duration(milliseconds: 50));
    expect(shown, [Size.zero, target, null]);
    expect(change.pending, isFalse);
  });

  testWidgets(
      'stop on failure, new selection or timeout and supersede old sizes',
      (tester) async {
    final change = MacDisplayTransition();
    change.start(3, current, current);
    expect(change.pending, isFalse);
    change.start(3, target, current);
    change.clear();
    await tester.pump(const Duration(seconds: 1));
    expect(change.visible.value, isNull);
    change.start(3, target, current);
    change.selectionChanged([4]);
    expect(change.pending, isFalse);
    change.start(3, target, current);
    await tester.pump(const Duration(seconds: 1));
    change.start(3, current, target);
    change.frame(3, target);
    await tester.pump(const Duration(seconds: 1));
    expect(change.visible.value, current);
    await tester.pump(const Duration(seconds: 7));
    expect(change.pending, isFalse);
    expect(change.visible.value, isNull);
  });

  testWidgets('connection state, cancel button and Escape remain available',
      (tester) async {
    var cancels = 0;
    Future<void> show(bool connected) => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: MacDisplayWait(
              title: 'Studio',
              currentStep: connected ? 3 : 0,
              status: connected ? 'Waiting for image' : 'Connecting',
              cancelLabel: 'Cancel',
              onCancel: () => cancels++,
            ),
          ),
        ));
    await show(false);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(cancels, 1);
    await show(true);
    expect(find.byIcon(Icons.check_circle_rounded), findsNWidgets(3));
    expect(find.text('Waiting for image'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    expect(cancels, 2);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('small windows and reduced motion keep size and status visible',
      (tester) async {
    tester.view.physicalSize = const Size(340, 220);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final theme in [ThemeData.light(), ThemeData.dark()]) {
      for (final pane in [
        MacDisplayWait(
          title: 'A long name ' * 20,
          status: 'Connecting',
          cancelLabel: 'Cancel',
          currentStep: 0,
          onCancel: () {},
        ),
        MacResizeLayer(
            target: ValueNotifier<Size?>(target),
            capture: () async => null,
            label: 'Adjusting display size'),
      ]) {
        await tester.pumpWidget(MaterialApp(
          theme: theme,
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: pane,
            ),
          ),
        ));
        await tester.pumpAndSettle();
        expect(tester.binding.transientCallbackCount, 0);
        expect(tester.takeException(), isNull);
        expect(
            find.text(pane is MacResizeLayer
                ? 'Adjusting display size'
                : 'Connecting'),
            findsOneWidget);
        if (pane is MacResizeLayer) {
          expect(find.text('1728 × 1084'), findsOneWidget);
        }
      }
    }
  });

  testWidgets('Escape cancels an overlay above an already focused video',
      (tester) async {
    final video = FocusNode();
    addTearDown(video.dispose);
    var cancelled = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: Focus(
        focusNode: video,
        autofocus: true,
        child: const SizedBox.expand(),
      )),
    ));
    await tester.pump();
    expect(video.hasPrimaryFocus, isTrue);
    final entry = OverlayEntry(
        builder: (_) => MacDisplayWait(
              title: 'Studio',
              status: 'Connecting',
              cancelLabel: 'Cancel',
              currentStep: 0,
              onCancel: () => cancelled = true,
            ));
    Overlay.of(tester.element(find.byType(Scaffold))).insert(entry);
    await tester.pump();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(cancelled, isTrue);
    entry.remove();
    await tester.pumpAndSettle();
  });
}
