import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/models/model.dart' show FFI, FfiModel;
import 'package:flutter_hbb/consts.dart' show kAllDisplayValue;
import 'package:uuid/uuid.dart';
import 'package:flutter_hbb/models/mac_display_plan.dart';
import 'package:flutter_hbb/desktop/widgets/mac_display_dialog.dart';

const area = Size(1728, 1080);

class _Window extends Fake implements FFI {
  @override
  final sessionId = UuidValue('00000000-0000-0000-0000-000000000000');
}

void main() {
  test('mixed Retina windows occupy disjoint logical desktop rectangles', () {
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
    model.macDisplayPoints = true;
    expect(model.displaysRect(), const Rect.fromLTWH(0, 0, 1728, 1080));
    model.pi.currentDisplay = 1;
    expect(model.displaysRect(), const Rect.fromLTWH(1728, 0, 1440, 900));
    model.pi.currentDisplay = kAllDisplayValue;
    expect(model.displaysRect(), const Rect.fromLTWH(0, 0, 3168, 1080));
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
    session.start(info, saved, const Size(1320, 750), null);
    await tester.pump(const Duration(seconds: 1));
    expect(messages, hasLength(1));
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
    expect(find.textContaining('3456 × 2160'), findsOneWidget);
    await choose('1 块');
    await choose('2 块');
    await choose('虚拟屏 2');
    await choose('跟随本机');
    await choose('1440 × 900');
    expect(find.textContaining('2880 × 1800'), findsOneWidget);
    await choose('保存');
    final stored = MacDisplayPlan.decode(saved!)!;
    expect(stored.screens.first.size, isNull);
    expect(stored.screens.last.size, const Size(1440, 900));
  });
}
