import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' hide isMacOS;
import 'package:flutter_hbb/common/widgets/dialog.dart'
    show showWaitAcceptDialog;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/mac_display_wait.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  @override
  Future<String?> sessionGetViewStyle(
          {required SessionID sessionId, dynamic hint}) async =>
      null;
  @override
  Future<String?> sessionGetScrollStyle(
          {required SessionID sessionId, dynamic hint}) async =>
      null;
  @override
  Future<int?> sessionGetEdgeScrollEdgeThickness(
          {required SessionID sessionId, dynamic hint}) async =>
      null;
  @override
  Future<void> sessionSendMouse(
      {required SessionID sessionId,
      required String msg,
      dynamic hint}) async {}

  @override
  String mainGetPeerOptionSync({
    required String id,
    required String key,
    dynamic hint,
  }) =>
      key == 'alias' && id == '123@server' ? 'Studio' : '';

  @override
  String mainGetPeerSync({required String id, dynamic hint}) => '';

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  bool isDisableAb({dynamic hint}) => false;

  @override
  bool isDisableAccount({dynamic hint}) => false;

  @override
  bool isDisableGroupPanel({dynamic hint}) => false;

  @override
  Future<void> sessionOnWaitingForImageDialogShow(
      {required SessionID sessionId, dynamic hint}) async {}

  @override
  Future<void> sessionInputOsPassword(
      {required SessionID sessionId,
      required String value,
      dynamic hint}) async {}
}

Widget _host() => MaterialApp(
      navigatorKey: globalKey,
      home: Stack(fit: StackFit.expand, children: [
        const Scaffold(),
        if (isMacOS)
          MacConnectionLayer(
            progress: gFFI.dialogManager.macConnection,
            localize: translate,
            onCancel: () {},
          ),
      ]),
    );

void main() {
  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(_Binding());
    await initGlobalFFI();
  });

  // A reconnect to an already selected Windows session reports the wait twice.
  testWidgets('no waiting dialog is left after a repeated wait is dismissed',
      (tester) async {
    await tester.pumpWidget(_host());
    final model = gFFI.ffiModel;
    model.waitForFirstImage.value = true;
    for (var i = 0; i < 2; i++) {
      model.showConnectedWaitingForImage(gFFI.dialogManager, gFFI.sessionId,
          'success', 'Successful', kMsgboxTextWaitingForImage);
    }
    await tester.pump();
    expect(find.text(kMsgboxTextWaitingForImage), findsWidgets);
    if (isMacOS) expect(find.byType(MacDisplayWait), findsOneWidget);

    // Both the first frame and leaving the remote page end in dismissAll().
    gFFI.dialogManager.dismissAll();
    await tester.pump(const Duration(seconds: 2));
    expect(find.text(kMsgboxTextWaitingForImage), findsNothing);
    expect(find.byType(MacDisplayWait), findsNothing);
  });

  testWidgets('Mac connection and login waits never display the routing string',
      (tester) async {
    await tester.pumpWidget(_host());
    final oldId = gFFI.id;
    addTearDown(() => gFFI.id = oldId);
    gFFI.id = '123/r@server?key=example';
    final model = gFFI.ffiModel;
    for (final login in [false, true]) {
      model.showConnecting(gFFI.dialogManager, loggingIn: login);
      await tester.pump();
      expect(find.byType(MacDisplayWait), findsOneWidget);
      expect(find.text('Studio'), findsOneWidget);
      expect(find.textContaining('server'), findsNothing);
      expect(find.textContaining('example'), findsNothing);
    }
    model.waitForFirstImage.value = true;
    model.showConnectedWaitingForImage(gFFI.dialogManager, gFFI.sessionId,
        'success', 'Successful', kMsgboxTextWaitingForImage);
    await tester.pump();
    expect(find.byType(MacDisplayWait), findsOneWidget);
    expect(find.text('Studio'), findsOneWidget);
    expect(find.text(kMsgboxTextWaitingForImage), findsOneWidget);
    gFFI.dialogManager.dismissAll();
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(MacDisplayWait), findsNothing);
  }, skip: !isMacOS);

  testWidgets(
      'approval continues to handoff, modal dialogs outrank late progress',
      (tester) async {
    await tester.pumpWidget(_host());
    final model = gFFI.ffiModel;
    final dialogs = gFFI.dialogManager;
    final events = model.startEventListener(gFFI.sessionId, gFFI.id);
    dialogs.onLoginWait = () => model.showConnecting(dialogs, loggingIn: true);
    addTearDown(() => dialogs.onLoginWait = null);
    showWaitAcceptDialog(
        gFFI.sessionId,
        'wait-remote-accept-nook',
        'Prompt',
        'Please wait for the remote side to accept your session request...',
        dialogs);
    await tester.pump();
    expect(find.textContaining('accept your session'), findsOneWidget);
    await events({'name': 'mac_display_progress', 'stage': 'sharing'});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('previous screen sharing'), findsOneWidget);
    dialogs.show((set, close, context) => const Text('Sign in'));
    await events({'name': 'mac_display_progress', 'stage': 'checking'});
    await events({'name': 'use_texture_render', 'v': 'N'});
    await tester.pump();
    expect(find.text('Sign in'), findsOneWidget);
    expect(find.byType(MacDisplayWait), findsNothing);
    dialogs.dismissAll();
    await tester.pump();
  }, skip: !isMacOS);

  testWidgets(
      'only a decoded frame from the selected display reveals the desktop',
      (tester) async {
    await tester.pumpWidget(_host());
    final model = gFFI.ffiModel;
    final dialogs = gFFI.dialogManager;
    model.pi.displays.add(
        model.evtToDisplay({'width': 4, 'height': 4, 'mac_display_id': 42}));
    model.pi.currentDisplay = 0;
    model.waitForFirstImage.value = true;
    model.cachedPeerData.peerInfo['mac_display_status'] = 'busy';
    model.macDisplays.status = 'dynamic';
    model.showConnectedWaitingForImage(dialogs, gFFI.sessionId, 'success',
        'Successful', kMsgboxTextWaitingForImage);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Using current display'), findsOneWidget);
    expect(await gFFI.imageModel.decodeAndUpdate(0, Uint8List(4)), isFalse);
    expect(await gFFI.imageModel.decodeAndUpdate(0, Uint8List(256)), isFalse);
    await gFFI.onEvent2UIRgba(display: 1);
    expect(dialogs.macConnection.visible, isTrue);
    final ok = await tester
        .runAsync(() => gFFI.imageModel.decodeAndUpdate(0, Uint8List(64)));
    expect(ok, isTrue);
    expect(gFFI.imageModel.image?.width, 4);
    await gFFI.onEvent2UIRgba(display: 0);
    await tester.pump();
    expect(find.byType(MacDisplayWait), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byType(MacDisplayWait), findsNothing);
    gFFI.imageModel.disposeImage();
    model.clear();
  }, skip: !isMacOS);
}
