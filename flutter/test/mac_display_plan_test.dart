import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/models/model.dart'
    show FFI, FfiModel, CanvasModel, CursorModel, ImageModel, ConnType;
import 'package:flutter_hbb/models/input_model.dart' show InputModel;
import 'package:flutter_hbb/models/platform_model.dart' show platformFFI;
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:get/get.dart' show BoolExtension;
import 'package:flutter_hbb/consts.dart' show kAllDisplayValue;
import 'package:uuid/uuid.dart';
import 'package:flutter_hbb/models/mac_display_plan.dart';
import 'package:flutter_hbb/desktop/widgets/mac_display_dialog.dart';

const area = Size(1728, 1080);

class _Frames extends Fake implements RustdeskImpl {
  final sizes = <int, Size>{};
  final switched = <List<int>>[];

  @override
  Future<void> sessionSwitchDisplay({
    required bool isDesktop,
    required UuidValue sessionId,
    required Int32List value,
    dynamic hint,
  }) async {
    switched.add(value.toList());
  }

  @override
  Future<void> sessionSetSize(
      {required UuidValue sessionId,
      required int display,
      required int width,
      required int height,
      dynamic hint}) async {
    sizes[display] = Size(width.toDouble(), height.toDouble());
  }
}

class _Canvas extends Fake implements CanvasModel {
  @override
  void resetOffset() {}
  @override
  Future<void> updateViewStyle({refreshMousePos = true, notify = true}) async {}
  @override
  Future<void> tryUpdateScrollStyle(Duration duration, String? style) async {}
}

class _Input extends Fake implements InputModel {
  @override
  final relativeMouseMode = false.obs;
}

class _Window extends Fake implements FFI {
  @override
  String get id => 'fixture';
  @override
  ConnType get connType => ConnType.defaultConn;
  @override
  late final ffiModel = FfiModel(WeakReference(this));
  @override
  late final cursorModel = CursorModel(WeakReference(this));
  @override
  final canvasModel = _Canvas();
  @override
  final inputModel = _Input();
  @override
  final sessionId = UuidValue('00000000-0000-0000-0000-000000000000');
}

void main() {
  test('list reorder updates the stream, canvas and transferred tab together',
      () async {
    final frames = _Frames();
    platformFFI.setBindingForTesting(frames);
    final window = _Window();
    final model = window.ffiModel;
    const virtual = {
      'mac_display_id': 41, 'width': 3456, 'height': 2168, 'scaled_width': 1728,
    };
    const physical = {
      'mac_display_id': 7, 'width': 5120, 'height': 2880, 'scaled_width': 2560,
    };
    model.pi.platform = 'Mac OS';
    model.pi.displays.add(model.evtToDisplay(virtual));
    model.macDisplays.start({
      'mac_display_status': 'dynamic',
      'mac_display_ids': '[41]',
    }, '', null, null);
    model.lastUserDisplay = 0;
    final returned = {'displays': jsonEncode([physical, virtual])};
    await model.handleSyncPeerInfo(returned, window.sessionId, window.id);
    expect(model.pi.currentDisplay, 1);
    expect(model.cachedPeerData.peerInfo['current_display'], '1');
    expect(model.lastUserDisplay, 1);
    expect(model.rect?.size, const Size(3456, 2168));
    await model.handleSyncPeerInfo(returned, window.sessionId, window.id);
    expect(frames.switched, [[1]]);
    await model.handleSyncPeerInfo(
        {'displays': jsonEncode([virtual])}, window.sessionId, window.id);
    expect(frames.switched, [[1], [0]]);
    expect(model.pi.currentDisplay, 0);
    expect(model.macDisplays.active, isTrue);
    model.clear();
  }, skip: !isMacOS);

  test('a returning physical display cannot displace the selected lease', () {
    final session = MacDisplaySession();
    session.start({
      'mac_display_status': 'dynamic',
      'mac_display_ids': '[41,42]',
    }, '', null, null);
    expect(session.movedIndex(0, 41, [7, 41, 42]), 1);
    expect(session.movedIndex(1, 42, [7, 41, 42]), 2);
    expect(session.movedIndex(2, 42, [42, 41]), 0);
    expect(session.movedIndex(0, 41, [41, 42]), isNull);
    expect(session.movedIndex(0, 7, [41, 7]), isNull);
    expect(session.movedIndex(kAllDisplayValue, null, [7, 41, 42]), isNull);
    expect(session.movedIndex(0, 41, [7, 41, 41]), isNull);
    expect(session.movedIndex(0, 41, [7, 42]), isNull);
    session.clear();
    expect(session.movedIndex(0, 41, [7, 41]), isNull);
  });

  test('login uses the same display key for relay and server aliases', () {
    expect(macDisplayPeerId('123/r@host?key=example'), '123@host');
    expect(macDisplayPeerId(r'123\r'), '123');
    expect(macDisplayPeerId('127.0.0.1:21118'), '127.0.0.1:21118');
  });

  testWidgets('fullscreen login avoids resizing the same Retina desktop',
      (tester) async {
    const fullscreen = Size(1728, 1084);
    const oddSafeArea = Size(1728, 1085);
    expect(macDisplayArea(oddSafeArea), fullscreen);
    expect(macDisplayArea(oddSafeArea, oddSafeArea), fullscreen);
    expect(macDisplayArea(oddSafeArea, const Size(1559, 891)),
        const Size(1559, 891));
    final plan = MacDisplayPlan(mode: MacScreenMode.dynamic, hdr: true);
    final old = plan.encode(const Size(1728, 1046));
    final saved = plan.refreshLoginSize(old, fullscreen)!;
    expect(saved, plan.encode(fullscreen));
    expect(plan.refreshLoginSize(saved, fullscreen), isNull);
    expect(plan.screens.single.pixels(fullscreen), const Size(3456, 2168));
    final updates = <String>[];
    final session = MacDisplaySession();
    session.start({
      'mac_display_status': 'dynamic',
      'mac_display_ids': '[42]',
      'mac_virtual_hdr': 'true',
    }, saved, const Size(1200, 800), updates.add);
    await tester.pump(const Duration(milliseconds: 500));
    session.resize(fullscreen);
    await tester.pump(const Duration(seconds: 1));
    expect(updates, isEmpty);
    session.resize(const Size(1400, 900));
    await tester.pump(const Duration(seconds: 1));
    expect(jsonDecode(updates.single)['screens'][0]['height'], 900);
    session.clear();
  });

  test('side Dock does not constrain the next login or change fixed screens', () {
    final plan = MacDisplayPlan(mode: MacScreenMode.dynamic, screens: [
      MacScreenChoice(scale: 125),
      MacScreenChoice(size: const Size(1440, 900), retina: false),
    ]);
    const full = Size(1728, 1084);
    final saved = plan.encode(const Size(1670, 1084));
    expect(plan.refreshLoginSize(saved, full), plan.encode(full));
  });

  test(
      'mixed Retina windows update textures even when logical bounds do not change',
      () async {
    final frames = _Frames();
    platformFFI.setBindingForTesting(frames);
    final window = _Window();
    final model = FfiModel(WeakReference(window));
    model.pi.platform = 'Mac OS';
    model.pi.displays.addAll([
      model.evtToDisplay({
        'x': 0,
        'y': 0,
        'width': 3456,
        'height': 2160,
        'scaled_width': 1728
      }),
      model.evtToDisplay({
        'x': 1728,
        'y': 0,
        'width': 1440,
        'height': 900,
        'scaled_width': 1440
      }),
    ]);
    expect(model.displaysRect(), const Rect.fromLTWH(0, 0, 3456, 2160));
    model.pi.macDisplayPoints = true;
    expect(model.displaysRect(), const Rect.fromLTWH(0, 0, 1728, 1080));
    model.pi.currentDisplay = 1;
    expect(model.displaysRect(), const Rect.fromLTWH(1728, 0, 1440, 900));
    model.pi.currentDisplay = kAllDisplayValue;
    expect(model.displaysRect(), const Rect.fromLTWH(0, 0, 3168, 1080));
    await model.updateCurDisplay(window.sessionId);
    expect(frames.sizes[0], const Size(3456, 2160));
    model.pi.displays[0] = model.evtToDisplay({
      'x': 0,
      'y': 0,
      'width': 1728,
      'height': 1080,
      'scaled_width': 1728,
    });
    expect(model.displaysRect(), const Rect.fromLTWH(0, 0, 3168, 1080));
    await model.updateCurDisplay(window.sessionId);
    expect(frames.sizes[0], area);
    expect(frames.sizes[1], const Size(1440, 900));
    model.pi.displays[1].x = 0;
    model.pi.displays[1].y = 1080;
    expect(model.displaysRect(), const Rect.fromLTWH(0, 0, 1728, 1980));
  });

  test('scale and Retina are independent and limits reflect rendered pixels',
      () {
    final plan = MacDisplayPlan(mode: MacScreenMode.dynamic);
    final s = plan.screens.first;
    expect(s.logical(area), area);
    expect(s.pixels(area), const Size(3456, 2160));
    s.scale = 125;
    expect(s.logical(area), const Size(2160, 1350));
    s.retina = false;
    expect(s.pixels(area), const Size(2160, 1350));
    s.scale = 100;
    expect(s.logical(const Size(1559, 891)), const Size(1560, 892));
    expect(s.logical(const Size(4000, 2500)), const Size(3072, 1920));
    plan.screens =
        List.generate(3, (_) => MacScreenChoice(size: const Size(2560, 1440)));
    expect(plan.withinBudget(area), isFalse);
    plan.screens.removeLast();
    expect(plan.withinBudget(area), isTrue);
    plan.vertical = true;
    final saved = plan.encode(area);
    expect(MacDisplayPlan.decode(saved)!.encode(area), saved);
    expect(MacDisplayPlan.decode('{"request":{},"screens":[]}'), isNull);
    expect(MacDisplayPlan.decode('oops'), isNull);
    expect(plan.request(area)['hdr'], false);
    for (final mode
        in MacScreenMode.values.where((m) => m != MacScreenMode.dynamic)) {
      plan.mode = mode;
      expect(plan.request(area), {'mode': mode.name});
    }
  });

  testWidgets(
      'HDR is optional, persisted and distinct from a confirmed remote mode',
      (tester) async {
    final plan = MacDisplayPlan(mode: MacScreenMode.dynamic);
    final old = jsonDecode(plan.encode(area)) as Map<String, dynamic>;
    old.remove('hdr');
    expect(MacDisplayPlan.decode(jsonEncode(old))!.hdr, isFalse);
    plan.hdr = true;
    final saved = plan.encode(area);
    expect(MacDisplayPlan.decode(saved)!.request(area)['hdr'], isTrue);
    final session = MacDisplaySession();
    final messages = <String>[];
    final event = {'mac_display_status': 'dynamic', 'mac_display_ids': '[49]'};
    session.start(event, saved, const Size(1712, 1036), messages.add);
    await tester.pump(const Duration(seconds: 1));
    expect(session.hdrUnavailable, isTrue);
    expect(session.hdrActive, isFalse);
    expect(jsonDecode(messages.single)['hdr'], false);
    session.start(
        {...event, 'mac_virtual_hdr': 'true'}, saved, area, messages.add);
    expect(session.hdrActive, isTrue);
    plan.hdr = false;
    expect(session.save(plan.encode(area), area), isTrue);
    expect(jsonDecode(messages.last)['hdr'], false);
    expect(session.hdrActive, isTrue); // Until confirmed by the receiver.
    session.clear();
  });

  test('one HDR preference follows the explicit video choice in older plans', () {
    final plan = MacDisplayPlan(mode: MacScreenMode.dynamic, hdr: true);
    final old = jsonDecode(plan.encode(area)) as Map<String, dynamic>;
    old.remove('hdrVideo');
    expect(MacDisplayPlan.decode(jsonEncode(old))!.hdr, false);
    old['hdrVideo'] = 'true';
    expect(MacDisplayPlan.decode(jsonEncode(old)), isNull);
    for (final enabled in [true, false]) {
      old['hdrVideo'] = enabled;
      old['hdr'] = old['request']['hdr'] = !enabled;
      final migrated = MacDisplayPlan.decode(jsonEncode(old))!;
      expect(migrated.hdr, enabled);
      for (final mode in MacScreenMode.values) {
        migrated.mode = mode;
        final saved = jsonDecode(migrated.encode(area));
        expect(saved['hdrVideo'], enabled);
        expect(saved['hdr'], enabled);
        expect(saved['request'].containsKey('hdrVideo'), false);
        expect(saved['request']['hdr'], migrated.dynamicMode ? enabled : null);
      }
    }
  });

  testWidgets('the current video is reported only for the decoded screen',
      (tester) async {
    final window = _Window();
    final model = FfiModel(WeakReference(window));
    final images = ImageModel(WeakReference(window));
    for (final x in [0, 1440]) {
      model.pi.displays.add(model.evtToDisplay({
        'x': x, 'y': 0, 'width': 1440, 'height': 900, 'scaled_width': 1440,
      }));
    }
    model.pi.currentDisplay = 1;
    images.setMacHDR(0, 'first');
    expect(images.hasMacHDR(model.pi), false);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: MacDisplayDialog(
        plan: MacDisplayPlan(mode: MacScreenMode.physical, hdr: true),
        screen: area, video: images, display: 1,
      ),
    )));
    expect(find.text('当前视频 · SDR'), findsOneWidget);
    expect(find.textContaining('显示助手 15'), findsNothing);
    images.setMacHDR(1, 'second');
    await tester.pump();
    expect(find.textContaining('10 位 HEVC'), findsOneWidget);
    images.setMacHDR(1, '');
    await tester.pump();
    expect(find.text('当前视频 · SDR'), findsOneWidget);
    model.pi.currentDisplay = kAllDisplayValue;
    expect(images.hasMacHDR(model.pi), true);
    images.clearMacHDR();
    expect(images.hasMacHDR(model.pi), false);
  });

  testWidgets('a refused HDR change does not disable SDR resizing',
      (tester) async {
    final session = MacDisplaySession();
    final plan = MacDisplayPlan(mode: MacScreenMode.dynamic);
    final log = <String>[];
    final event = {
      'mac_display_status': 'dynamic',
      'mac_display_ids': '[4]',
      'mac_virtual_hdr': 'false',
      'mac_virtual_hdr_available': 'true'
    };
    session.start(event, plan.encode(area), area, log.add);
    plan.hdr = true;
    final saved = plan.encode(area);
    expect(session.save(saved, area), true);
    expect(jsonDecode(log.single)['hdr'], true);
    session.retryOnNextChange();
    session.resize(const Size(1640, 900));
    await tester.pump(const Duration(seconds: 1));
    expect(jsonDecode(log.last)['hdr'], false);
    expect(MacDisplayPlan.decode(saved)!.hdr, true);
    session.start(event, saved, const Size(1620, 900), log.add);
    await tester.pump(const Duration(seconds: 1));
    expect(session.hdrUnavailable, false);
    expect(jsonDecode(log.last)['hdr'], false);
    session.clear();
  });

  testWidgets('only a live owner sends a settled canvas and keeps lease order',
      (tester) async {
    final session = MacDisplaySession();
    final plan = MacDisplayPlan(mode: MacScreenMode.dynamic, screens: [
      MacScreenChoice(),
      MacScreenChoice(size: const Size(1440, 900), retina: false)
    ]);
    final saved = plan.encode(area);
    final messages = <String>[];
    final info = {
      'mac_display_status': 'dynamic',
      'mac_display_ids': '[88,93]'
    };
    session.start(info, saved, area, messages.add);
    expect(session.orderedIndices([88, 7, 93]), [0, 2]);
    expect(session.reconnectedIndex(1, 21, [88, 7, 93]), 2);
    expect(session.reconnectedIndex(-1, 7, [88, 7, 93]), 1);
    expect(session.reconnectedIndex(1, 21, [88, 7]), isNull);
    expect(session.owns(7), isFalse);
    expect(session.lostAll([88, 7]), isFalse);
    expect(session.lostAll([7]), isTrue);
    session.resize(const Size(1320, 750));
    session.resize(const Size(1588, 920));
    await tester.pump(const Duration(milliseconds: 740));
    expect(messages, isEmpty);
    await tester.pump(const Duration(milliseconds: 20));
    final request = jsonDecode(messages.single);
    expect(request['screens'].first['width'], 1588);
    expect(request['screens'].last['width'], 1440);
    plan.disconnect = false;
    expect(session.save(plan.encode(area), area), isFalse);
    expect(messages, hasLength(1));
    plan.hdr = true;
    session.start({...info, 'mac_virtual_hdr_available': 'true'}, saved, area,
        messages.add);
    expect(session.save(plan.encode(area), area), isFalse);
    expect(jsonDecode(messages.last),
        {...jsonDecode(saved)['request'] as Map, 'hdr': true});
    session.start(info, saved, const Size(1320, 750), null);
    await tester.pump(const Duration(seconds: 1));
    expect(messages, hasLength(2));
    session.clear();
  });

  testWidgets(
      'select a dynamic desktop, preview pixel sizes, save individual screens',
      (tester) async {
    final plan = MacDisplayPlan();
    String? saved;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () async {
                      saved = await showDialog<String>(
                          context: context,
                          builder: (_) =>
                              MacDisplayDialog(plan: plan, screen: area));
                    },
                    child: const Text('open'))))));
    Future<void> choose(String label) async {
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }

    await choose('open');
    await choose('预设虚拟显示器');
    await choose('动态虚拟显示器');
    expect(find.textContaining('Agent.'), findsNothing);
    expect(find.textContaining('先断开物理屏，再创建动态屏'), findsOneWidget);
    expect(find.textContaining('无需 BetterDisplay'), findsOneWidget);
    expect(find.text('下次连接时生效。'), findsOneWidget);
    final follow = find.text('跟随远程窗口尺寸');
    final hint = find.text('开启窗口跟随后，连接时会按实际画面调整。');
    expect(tester.getTopLeft(hint).dy,
        greaterThan(tester.getBottomLeft(follow).dy));
    expect(tester.getBottomLeft(hint).dy,
        lessThan(tester.getTopLeft(find.text('请求断开所有物理屏')).dy));
    expect(find.textContaining('3456 × 2160'), findsOneWidget);
    await choose('1 块');
    await choose('2 块');
    expect(find.textContaining('旧客户端'), findsNothing);
    await choose('虚拟屏 2');
    await tester.ensureVisible(find.text('跟随本机').last);
    await tester.pumpAndSettle();
    await choose('跟随本机');
    await choose('1440 × 900');
    expect(find.textContaining('2880 × 1800'), findsOneWidget);
    expect(find.text('启用 HDR'), findsOneWidget);
    expect(find.text('HDR 视频传输'), findsNothing);
    expect(find.text('虚拟屏 HDR（实验性）'), findsNothing);
    final hdr = find.byType(Switch).first;
    await tester.ensureVisible(hdr);
    await tester.pumpAndSettle();
    await tester.tap(hdr);
    await tester.pumpAndSettle();
    expect(find.text('下次连接时生效。'), findsOneWidget);
    await choose('保存');
    final stored = MacDisplayPlan.decode(saved!)!;
    expect(stored.hdr, isTrue);
    expect(jsonDecode(saved!)['hdrVideo'], isTrue);
    expect(jsonDecode(saved!)['request']['hdr'], isTrue);
    expect(stored.screens.first.size, isNull);
    expect(stored.screens.last.size, const Size(1440, 900));
  });

  testWidgets('HDR can be turned off even when either capability is missing',
      (tester) async {
    for (final video in [false, true]) {
      final plan = MacDisplayPlan(mode: MacScreenMode.dynamic, hdr: true);
      await tester.pumpWidget(MaterialApp(home: Scaffold(
        body: MacDisplayDialog(
          plan: plan, screen: area, supportsVideo: video, supportsHDR: !video,
        ),
      )));
      final hdr = find.byType(Switch).first;
      expect(tester.widget<Switch>(hdr).value, isTrue);
      await tester.tap(hdr);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(hdr).onChanged, isNull);
      final saved = jsonDecode(plan.encode(area));
      expect(saved['hdrVideo'], isFalse);
      expect(saved['request']['hdr'], isFalse);
    }
  });

  testWidgets('only a controlling owner can switch HDR on a live dynamic desk',
      (tester) async {
    final plan = MacDisplayPlan(mode: MacScreenMode.dynamic, hdr: true);
    final session = MacDisplaySession();
    for (final owner in [true, false]) {
      session.start({
        'mac_display_status': 'dynamic',
        'mac_display_ids': '[9]',
        'mac_virtual_hdr': 'true',
        'mac_physical_disconnected': owner.toString(),
      }, plan.encode(area), area, owner ? (_) {} : null);
      await tester.pumpWidget(MaterialApp(home: Scaffold(
        body: MacDisplayDialog(
          plan: plan, screen: area, session: session, canControl: !owner,
        ),
      )));
      expect(tester.widget<Switch>(find.byType(Switch).first).onChanged, isNull);
      expect(find.textContaining('原会话窗口'), findsOneWidget);
      expect(find.textContaining(owner ? '连接时已断开物理屏' : '连接时未确认断屏'),
          findsOneWidget);
    }
    session.clear();
  });
}
