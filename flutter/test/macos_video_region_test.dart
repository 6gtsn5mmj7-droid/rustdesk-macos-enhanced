import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/widgets/remote_input.dart';
import 'package:flutter_hbb/desktop/pages/macos_video_region.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _Keyboard extends Fake implements InputModel {
  final keys = <LogicalKeyboardKey>[];

  @override
  KeyEventResult handleKeyEvent(KeyEvent event) {
    if (event is KeyDownEvent) keys.add(event.logicalKey);
    return KeyEventResult.handled;
  }
}

void main() {
  testWidgets('letterbox, monitor gap, window chrome and controls are local',
      (tester) async {
    final owner = Object();
    final contextKey = GlobalKey();
    final keyboard = _Keyboard();
    var overVideo = false;
    await tester.pumpWidget(MaterialApp(
      home: RawKeyFocusScope(
        inputModel: keyboard,
        acceptsKeyEvent: () => overVideo,
        child: Stack(key: contextKey, children: [
          Positioned.fill(
            top: 44,
            child: MacVideoRegion(
              session: owner,
              images: const [
                Rect.fromLTWH(50, 20, 300, 200),
                Rect.fromLTWH(400, 20, 300, 240),
              ],
              child: MouseRegion(
                onEnter: (_) => overVideo = true,
                onExit: (_) => overVideo = false,
                child: const ColoredBox(color: Colors.black),
              ),
            ),
          ),
          const Positioned(
            top: 75,
            left: 60,
            width: 80,
            height: 40,
            child: ColoredBox(color: Colors.grey),
          ),
        ]),
      ),
    ));
    await tester.pump();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    final context = contextKey.currentContext!;
    for (final (point, inside) in const [
      (Offset(200, 100), true),
      (Offset(200, 15), false),
      (Offset(200, 50), false),
      (Offset(200, 64), true),
      (Offset(100, 80), false),
      (Offset(349, 90), true),
      (Offset(350, 90), false),
      (Offset(399, 100), false),
      (Offset(420, 300), true),
      (Offset(420, 320), false),
      (Offset(800, 260), false),
    ]) {
      await mouse.moveTo(point);
      await tester.pump();
      expect(overVideo, inside, reason: point.toString());
      expect(MacVideoRegion.contains(context, owner, point), inside);
      expect(MacVideoRegion.contains(context, Object(), point), isFalse);
      final before = keyboard.keys.length;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      expect(keyboard.keys.length, before + (inside ? 1 : 0));
    }
    await mouse.removePointer();
  });

  testWidgets(
      'stationary pointer is hit-tested after scrolling or a tab change',
      (tester) async {
    final first = Object();
    final second = Object();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    Future<void> display(Object owner) => tester.pumpWidget(MaterialApp(
          home: SingleChildScrollView(
            controller: scroll,
            child: MacVideoRegion(
              session: owner,
              images: const [Rect.fromLTWH(0, 500, 500, 500)],
              child: const SizedBox(
                height: 1100,
                child: ColoredBox(color: Colors.black),
              ),
            ),
          ),
        ));
    await display(first);
    final context = tester.element(find.byType(MacVideoRegion));
    const point = Offset(85, 100);
    expect(MacVideoRegion.contains(context, first, point), isFalse);
    scroll.jumpTo(450);
    await tester.pump();
    expect(MacVideoRegion.contains(context, first, point), isTrue);
    await display(second);
    expect(MacVideoRegion.contains(context, first, point), isFalse);
    expect(MacVideoRegion.contains(context, second, point), isTrue);
  });

  test('AppKit provides local coordinates and can veto a stale hover',
      () async {
    const channel = MethodChannel('rustdesk/macos/remote-pointer');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      channel.setMethodCallHandler(null);
    });
    List<double>? point = [54.5, 200.0];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'location');
      return point;
    });
    expect(await MacWindowPointer.current(), const Offset(54.5, 200));
    point = null;
    expect(await MacWindowPointer.current(), isNull);
    final changes = <Offset?>[];
    final subscription = MacWindowPointer.listen(changes.add);
    for (final event in [
      null,
      [18, 32]
    ]) {
      await messenger.handlePlatformMessage(channel.name,
          channel.codec.encodeMethodCall(MethodCall('boundary', event)), null);
    }
    expect(changes, [null, const Offset(18, 32)]);
    await subscription.cancel();
  });
}
