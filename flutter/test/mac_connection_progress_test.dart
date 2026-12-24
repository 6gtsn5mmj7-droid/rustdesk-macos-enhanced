import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/widgets/mac_display_wait.dart';
import 'package:flutter_hbb/models/mac_connection_progress.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget page(MacConnectionProgress progress,
      {bool reduced = false, VoidCallback? cancel}) {
    return MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: reduced),
        child: Stack(fit: StackFit.expand, children: [
          const ColoredBox(color: Colors.black),
          MacConnectionLayer(
            progress: progress,
            localize: (s) => s,
            onCancel: cancel ?? () {},
          ),
        ]),
      ),
    );
  }

  double opacity(WidgetTester tester) => tester
      .widget<FadeTransition>(find
          .descendant(
            of: find.byType(MacWaitFade),
            matching: find.byType(FadeTransition),
          )
          .first)
      .opacity
      .value;

  testWidgets('handoff events drive one checklist until the first frame',
      (tester) async {
    final progress = MacConnectionProgress();
    await tester.pumpWidget(page(progress));
    progress.begin('Studio');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 65));
    expect(opacity(tester), closeTo(.5, .05));
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.text('Connect to device'), findsOneWidget);
    expect(find.text('Verify identity'), findsOneWidget);
    expect(find.text('Prepare displays'), findsOneWidget);
    expect(find.text('Receive first frame'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
    final original = tester.state(find.byType(MacDisplayWait));
    progress.connected();
    await tester.pump();
    expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    progress.display('sharing');
    await tester.pump();
    await tester.pump(const Duration(seconds: 12));
    expect(find.textContaining('previous screen sharing'), findsOneWidget);
    expect(find.text('00:12'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsNWidgets(2));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    progress.display('checking');
    await tester.pump();
    expect(find.text('Checking the remote display layout'), findsOneWidget);
    progress.display('preparing');
    await tester.pump();
    expect(find.text('Configuring the remote virtual display'), findsOneWidget);
    progress.waitingForImage('Studio', fallback: false);
    await tester.pump();
    expect(tester.state(find.byType(MacDisplayWait)), same(original));
    expect(find.byIcon(Icons.check_circle_rounded), findsNWidgets(3));
    expect(opacity(tester), 1);
    progress.reveal();
    await tester.pump();
    expect(opacity(tester), 1);
    await tester.pump(const Duration(milliseconds: 300));
    expect(opacity(tester), closeTo(.5, .05));
    await tester.pumpAndSettle();
    expect(find.byType(MacDisplayWait), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets(
      'older peer, interrupted login and fallback never claim a virtual display',
      (tester) async {
    final progress = MacConnectionProgress();
    var cancelled = 0;
    await tester.pumpWidget(page(progress, cancel: () => cancelled++));
    progress.connected();
    progress.begin('Studio');
    await tester.pump();
    await tester.pump(const Duration(seconds: 12));
    expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    expect(find.textContaining('previous screen sharing'), findsNothing);
    progress.display('unrecognized');
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    expect(cancelled, 1);
    progress.display('sharing');
    await tester.pump();
    expect(find.byType(MacDisplayWait), findsNothing);

    progress.begin('Studio', loggingIn: true);
    progress.display('checking');
    progress.waitingForImage('Studio', fallback: true);
    progress.display('sharing');
    await tester.pump();
    expect(find.text('Using current display'), findsOneWidget);
    expect(find.byIcon(Icons.info_outline_rounded), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsNWidgets(2));
    progress.dismiss();
    await tester.pump();
    expect(find.byType(MacDisplayWait), findsNothing);
  });

  testWidgets('first desktop stays covered during the system Space animation',
      (tester) async {
    final progress = MacConnectionProgress()..begin('Studio');
    final moving = ValueNotifier(true);
    addTearDown(moving.dispose);
    await tester.pumpWidget(MaterialApp(
        home: MacConnectionLayer(
            progress: progress,
            moving: moving,
            localize: (s) => s,
            onCancel: () {})));
    await tester.pump(const Duration(milliseconds: 160));
    progress.reveal();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    expect(opacity(tester), 1);
    moving.value = false;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(opacity(tester), greaterThan(.7));
    await tester.pump(const Duration(milliseconds: 220));
    expect(opacity(tester), lessThan(.3));
    await tester.pumpAndSettle();
    expect(find.byType(MacDisplayWait), findsNothing);
  });

  testWidgets('a late Space change never brightens an outgoing wait page',
      (tester) async {
    final progress = MacConnectionProgress()..begin('Studio');
    final moving = ValueNotifier(false);
    addTearDown(moving.dispose);
    await tester.pumpWidget(MaterialApp(
        home: MacConnectionLayer(
            progress: progress,
            moving: moving,
            localize: (s) => s,
            onCancel: () {})));
    await tester.pump(const Duration(milliseconds: 180));
    progress.reveal();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 245));
    final before = opacity(tester);
    moving.value = true;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 520));
    expect(opacity(tester), closeTo(before, .01));
    moving.value = false;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(opacity(tester), lessThan(before));
    await tester.pumpAndSettle();
    expect(find.byType(MacDisplayWait), findsNothing);
  });

  testWidgets('reduced motion reveals the desktop in the frame it arrives',
      (tester) async {
    final progress = MacConnectionProgress();
    await tester.pumpWidget(page(progress, reduced: true));
    progress.begin('Studio');
    await tester.pump();
    expect(opacity(tester), 1);
    progress.reveal();
    await tester.pump();
    expect(find.byType(MacDisplayWait), findsNothing);
    await tester.pumpAndSettle();
  });

  testWidgets('a muted ticker cannot leave an invisible blocking layer',
      (tester) async {
    final progress = MacConnectionProgress();
    final enabled = ValueNotifier(true);
    addTearDown(enabled.dispose);
    var hits = 0;
    await tester.pumpWidget(MaterialApp(
      home: Stack(fit: StackFit.expand, children: [
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => hits++,
        ),
        ValueListenableBuilder<bool>(
          valueListenable: enabled,
          builder: (context, value, _) => TickerMode(
            enabled: value,
            child: MacConnectionLayer(
              progress: progress,
              localize: (s) => s,
              onCancel: () {},
            ),
          ),
        ),
      ]),
    ));
    progress.begin('Mac');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    progress.reveal();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    enabled.value = false;
    await tester.pump();
    expect(find.byType(MacDisplayWait), findsNothing);
    await tester.tapAt(const Offset(220, 210));
    expect(hits, 1);
  });
}
