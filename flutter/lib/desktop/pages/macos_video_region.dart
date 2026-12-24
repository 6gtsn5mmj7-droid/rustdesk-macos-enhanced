import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// One Flutter engine per remote window. AppKit reports entry and exit only,
/// including when its detached fullscreen toolbar covers the Flutter view.
class MacWindowPointer {
  static const _channel = MethodChannel('rustdesk/macos/remote-pointer');
  static final _changes = StreamController<Offset?>.broadcast(sync: true);

  static StreamSubscription<Offset?> listen(void Function(Offset?) onChange) {
    if (!_changes.hasListener) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'boundary') _changes.add(_point(call.arguments));
        return null;
      });
    }
    return _changes.stream.listen(onChange);
  }

  static Offset? _point(dynamic data) {
    if (data is! List || data.length != 2) return null;
    return Offset((data[0] as num).toDouble(), (data[1] as num).toDouble());
  }

  static Future<Offset?> current() async {
    return _point(await _channel.invokeMethod('location'));
  }
}

/// The auto-fit canvas can be much larger than the picture. Match the actual
/// display rectangles inside the pointer listener, including gaps in a mosaic.
/// The scroll view already transforms hit tests to its child's coordinates.
class MacVideoRegion extends SingleChildRenderObjectWidget {
  final Object session;
  final List<Rect> images;

  const MacVideoRegion({
    super.key,
    required this.session,
    required this.images,
    required super.child,
  });

  /// Used on a Space or tab change when the pointer did not move. The normal
  /// Flutter hit test also excludes popups, the tab strip and floating controls.
  static bool contains(BuildContext context, Object session, Offset point) {
    final result = HitTestResult();
    WidgetsBinding.instance
        .hitTestInView(result, point, View.of(context).viewId);
    for (final entry in result.path) {
      final target = entry.target;
      if (target is _RenderVideoRegion && identical(target.session, session)) {
        return true;
      }
    }
    return false;
  }

  @override
  RenderProxyBox createRenderObject(BuildContext context) =>
      _RenderVideoRegion(session, images);

  @override
  void updateRenderObject(BuildContext context, RenderProxyBox renderObject) {
    final box = renderObject as _RenderVideoRegion;
    box.session = session;
    box.images = images;
  }
}

class _RenderVideoRegion extends RenderProxyBox {
  Object session;
  List<Rect> images;
  _RenderVideoRegion(this.session, this.images);

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!images.any((image) => image.contains(position))) return false;
    return super.hitTest(result, position: position);
  }
}
