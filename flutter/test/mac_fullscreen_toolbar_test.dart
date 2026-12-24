import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show OverlayDialogManager, SessionID;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/shortcut_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' show BoolExtension;
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

class _Core extends Fake implements RustdeskImpl {
  int requests = 0;
  bool direct = true;
  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) =>
      '{"pin":true}';
  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == kOptionAllowMonitorSwitchMainToolbar ? 'Y' : '';
  @override
  String mainGetBuildinOption({required String key, dynamic hint}) => '';
  @override
  String mainGetUserDefaultOption({required String key, dynamic hint}) =>
      direct ? 'Y' : 'N';
  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      'TS Mac Mini';
  @override
  Future<bool?> sessionGetToggleOption(
          {required SessionID sessionId,
          required String arg,
          dynamic hint}) async =>
      arg == kOptionCollapseToolbar;
  @override
  Future<void> sessionRequestVoiceCall(
      {required SessionID sessionId, dynamic hint}) async {
    requests++;
  }

  @override
  bool isDisableAccount({dynamic hint}) => false;
  @override
  int versionToNumber({required String v, dynamic hint}) => 1;
  @override
  int peerGetSessionsCount(
          {required String id, required int connType, dynamic hint}) =>
      1;
  @override
  String? sessionGetCommonSync(
          {required SessionID sessionId,
          required String key,
          required String param,
          dynamic hint}) =>
      null;
}

class _Pointer extends Fake implements InputModel {
  @override
  final relativeMouseMode = false.obs;
}

class _Session extends Fake implements FFI {
  @override
  bool closed = false;
  @override
  final id = 'mac-toolbar-session';
  @override
  final sessionId = const Uuid().v4obj();
  @override
  final dialogManager = OverlayDialogManager();
  @override
  final inputModel = _Pointer();
  @override
  late final ffiModel = FfiModel(WeakReference(this));
  @override
  late final chatModel = ChatModel(WeakReference(this));
  @override
  late final recordingModel = RecordingModel(WeakReference(this));
  @override
  late final elevationModel = ElevationModel(WeakReference(this));
  @override
  late final shortcutModel = ShortcutModel(WeakReference(this));
  @override
  final connType = ConnType.defaultConn;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('rustdesk/macos/fullscreen-toolbar');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _Session session;
  late _Core core;
  late ToolbarState state;
  late Map bar;
  final tracking = <bool>[];

  setUp(() {
    core = _Core();
    platformFFI.setBindingForTesting(core);
    session = _Session();
    initSharedStates(session.id);
    stateGlobal.fullscreen.value = true;
    state = ToolbarState();
    tracking.clear();
    session.ffiModel.pi
      ..isSupportMultiUiSession = true
      ..platform = kPeerPlatformMacOS;
    messenger.setMockMethodCallHandler(channel, (msg) async {
      if (msg.method == 'update') bar = msg.arguments as Map;
      if (msg.method == 'remove') bar = {};
      return true;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    removeSharedStates(session.id);
    session.closed = true;
    session.ffiModel.dispose();
    session.recordingModel.dispose();
    session.chatModel.dispose();
    stateGlobal.fullscreen.value = false;
  });

  Future<void> show(WidgetTester tester, {bool blocked = false}) async {
    await tester.pumpWidget(MaterialApp(
        home: MultiProvider(
            providers: [
          ChangeNotifierProvider.value(value: session.ffiModel),
          ChangeNotifierProvider.value(value: session.recordingModel),
        ],
            child: MacFullscreenToolbar(
                blocked: blocked,
                onTracking: tracking.add,
                toolbar: RemoteToolbar(
                  id: session.id,
                  ffi: session,
                  state: state,
                  onEnterOrLeaveImageSetter: (_, __) =>
                      fail('floating toolbar mounted'),
                  onEnterOrLeaveImageCleaner: (_) {},
                  setRemoteState: (f) => f(),
                )))));
    await tester.pumpAndSettle();
  }

  Future<dynamic> native(String method, Map extra) async {
    final reply = Completer<dynamic>();
    await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(
            method, {'owner': bar['owner'], 'request': 1, ...extra})), (data) {
      if (data == null) {
        reply.complete();
        return;
      }
      try {
        reply.complete(channel.codec.decodeEnvelope(data));
      } catch (e) {
        reply.completeError(e);
      }
    });
    return reply.future;
  }

  testWidgets(
      'full screen leaves the canvas clear and tracks real display changes',
      (tester) async {
    await show(tester);
    expect(bar['title'], 'TS Mac Mini');
    expect(bar['captions']['display'], 'Display');
    expect(bar['captions']['keyboard'], 'Keyboard');
    expect(bar['captions']['record'], 'Recording');
    expect(bar['labels']['record'], 'Start session recording');
    expect(bar['hidden'], false);
    expect(
        (bar['labels'] as Map).keys,
        unorderedEquals(
            ['control', 'display', 'keyboard', 'chat', 'record', 'close']));
    expect(find.byType(RemoteToolbar), findsNothing);
    final pi = session.ffiModel.pi;
    pi.displays.addAll([
      Display()..x = -1728,
      Display(),
      Display()
        ..height = 1728
        ..width = 1084
    ]);
    CurrentDisplayState.find(session.id).value = 1;
    await tester.pumpAndSettle();
    expect((bar['screens'] as List).length, 3);
    expect(bar['current'], 1);
    expect(bar['captions']['cycle'], 'Switch display');
    expect((bar['labels'] as Map).keys,
        containsAll(['cycle', 'screen0', 'screen1', 'screen2', 'all']));
    expect(bar['direct'], true);
    core.direct = false;
    expect(await native('menu', {'command': 'chat'}), isNull);
    await tester.pumpAndSettle();
    expect(bar['direct'], false);
    expect(await native('menu', {'command': 'chat'}), isNotEmpty);
    await native('dismiss', {});
    session.chatModel.voiceCallStatus.value = VoiceCallStatus.connected;
    session.recordingModel.updateStatus(true);
    await tester.pumpAndSettle();
    expect(bar['labels']['voice'], 'Voice call');
    expect(bar['labels']['record'], 'Stop session recording');
    expect(bar['captions']['record'], isNull);
    expect(bar['recording'], true);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(bar, isEmpty);
    expect(state.pin, isTrue);
    expect(state.collapse.value, isTrue);
  });

  testWidgets('only the active open menu can perform an action',
      (tester) async {
    await show(tester);
    final menu = await native('menu', {'command': 'chat'}) as List;
    expect(menu.map((item) => item['label']), ['Text chat', 'Voice call']);
    final action = {'index': menu.last['index']};
    expect(tracking, [true]);
    await native('action', {...action, 'owner': -1});
    await native('action', {...action, 'request': -1});
    expect(core.requests, 0);
    await native('action', action);
    await native('dismiss', {});
    await native('action', action);
    expect(core.requests, 1);
    expect(tracking, [true, false]);
    await show(tester, blocked: true);
    expect(await native('menu', {'command': 'chat'}), isNull);
    expect(tracking, [true, false]);
  });

  testWidgets('the Windows input action has a label in both states',
      (tester) async {
    session.ffiModel.pi.platform = kPeerPlatformWindows;
    await show(tester);
    for (final blocked in [false, true]) {
      BlockInputState.find(session.id).value = blocked;
      await tester.pumpAndSettle();
      final menu = await native('menu', {'command': 'control'}) as List;
      final labels =
          menu.where((e) => e['index'] != null).map((e) => e['label']);
      expect(labels,
          contains(blocked ? 'Unblock user input' : 'Block user input'));
      expect(labels, isNot(contains('')));
      await native('dismiss', {});
    }
  });
}
