import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' hide isMacOS;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/mac_display_wait.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  @override
  String mainGetPeerOptionSync({
    required String id,
    required String key,
    dynamic hint,
  }) => key == 'alias' && id == '123@server' ? 'Studio' : '';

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

void main() {
  setUpAll(() async {
    isTest = true;
    platformFFI.setBindingForTesting(_Binding());
    await initGlobalFFI();
  });

  // A reconnect to an already selected Windows session reports the wait twice.
  testWidgets('no waiting dialog is left after a repeated wait is dismissed',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: globalKey,
      home: const Scaffold(),
    ));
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
    await tester.pumpWidget(MaterialApp(
      navigatorKey: globalKey,
      home: const Scaffold(),
    ));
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
}
