import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/widgets/mac_resize_layer.dart';
import 'package:flutter_hbb/models/mac_display_transition.dart';

ui.Image _picture(Color color) {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(color, BlendMode.src);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(640, 400);
  picture.dispose();
  return image;
}

void main() {
  const oldSize = Size(1728, 1084);
  const newSize = Size(1298, 710);

  testWidgets(
      'the previous desktop covers an empty decoder across resize and reversal',
      (tester) async {
    final change = MacDisplayTransition();
    final emptyDecoder = ValueNotifier(false);
    final pending = Completer<ui.Image>();
    var captures = 0;
    final still = _picture(Colors.blue);
    await tester.pumpWidget(MaterialApp(
      home: Stack(fit: StackFit.expand, children: [
        ValueListenableBuilder<bool>(
          valueListenable: emptyDecoder,
          builder: (_, blank, __) =>
              ColoredBox(color: blank ? Colors.black : Colors.blue),
        ),
        MacResizeLayer(
          target: change.visible,
          capture: () {
            captures++;
            return pending.future;
          },
          label: 'Adjusting',
        ),
      ]),
    ));
    change.preview(12);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    pending.complete(still);
    await tester.pump();
    await tester.pump();
    final card = find.byType(ClipRRect);
    expect(tester.getSize(card).width, closeTo(800, 1));
    change.preview(12, newSize);
    change.windowSettled();
    await tester.pump(const Duration(milliseconds: 380));
    expect(tester.getSize(card).width, closeTo(688, 1));
    expect(find.text('1298 × 710'), findsOneWidget);
    change.start(12, newSize, oldSize);
    emptyDecoder.value = true;
    await tester.pump(const Duration(milliseconds: 330));
    expect(
        tester
            .widgetList<RawImage>(find.byType(RawImage))
            .every((layer) => layer.image == still),
        isTrue);
    change.frame(12, newSize);
    await tester.pump(const Duration(milliseconds: 100));
    change.preview(12); // The user immediately presses the green button again.
    await tester.pump(const Duration(milliseconds: 300));
    expect(change.pending, isTrue);
    change.preview(12, oldSize);
    change.windowSettled();
    change.start(12, oldSize, newSize);
    emptyDecoder.value = false;
    change.frame(12, oldSize);
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.getSize(card).width, greaterThan(688));
    expect(captures, 1);
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsNothing);
    expect(still.debugDisposed, isTrue);
    emptyDecoder.dispose();
  });

  testWidgets(
      'a cancelled size preview discards late readback, even on a slow Space change',
      (tester) async {
    final change = MacDisplayTransition();
    final pending = Completer<ui.Image>();
    await tester.pumpWidget(MaterialApp(
      home: MacResizeLayer(
        target: change.visible,
        capture: () => pending.future,
        label: 'Adjusting',
      ),
    ));
    change.preview(12);
    change.preview(12, newSize);
    await tester.pump(const Duration(milliseconds: 800));
    change.cancelPreview();
    change.windowSettled();
    await tester.pump(const Duration(seconds: 1));
    expect(change.pending, isFalse);
    final lateImage = _picture(Colors.blue);
    pending.complete(lateImage);
    await tester.pump();
    expect(lateImage.debugDisposed, isTrue);
    expect(find.byType(RawImage), findsNothing);
    expect(find.byType(BackdropFilter), findsNothing);
  });
}
