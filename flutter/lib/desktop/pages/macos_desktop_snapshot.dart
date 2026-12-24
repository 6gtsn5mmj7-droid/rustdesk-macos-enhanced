import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../models/model.dart';
import '../../models/mac_display_transition.dart';
import '../../utils/image.dart' as pixels;

/// Method channels are scoped to the Flutter engine of this remote window.
class MacDesktopSnapshot {
  static const _channel = MacDisplayTransition.channel;
  static final moving = ValueNotifier(false);
  static Timer? _fallback;
  static bool _registered = false;

  static void register() {
    if (_registered) return;
    _registered = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'fullscreen') return;
      _fallback?.cancel();
      moving.value = call.arguments == true;
      if (moving.value) {
        _fallback =
            Timer(const Duration(seconds: 3), () => moving.value = false);
      }
    });
  }

  // The texture control is unique to a display in this particular UI session.
  // Key only its video layer. Never snapshot an overlay, tab or local desktop.
  static GlobalKey textureKey(Object control) => GlobalObjectKey(control);

  static Future<ui.Image?> _screen(FFI ffi, int index) async {
    final model = ffi.imageModel;
    final token = model.macHDR(index);
    if (token != null) {
      final data = await _channel.invokeListMethod<dynamic>('snapshot', token);
      if (data == null || data.length != 3 || data[2] is! Uint8List) {
        return null;
      }
      final width = data[0] as int;
      final height = data[1] as int;
      final bytes = data[2] as Uint8List;
      if (width <= 0 ||
          height <= 0 ||
          width > 2048 ||
          height > 2048 ||
          bytes.length != width * height * 4) {
        return null;
      }
      return pixels.decodeImageFromPixels(
          bytes, width, height, ui.PixelFormat.bgra8888);
    }
    if (!model.useTextureRender && !ffi.ffiModel.pi.forceTextureRender) {
      return model.image?.clone();
    }
    final context =
        textureKey(ffi.textureModel.getTextureId(index)).currentContext;
    final node = context?.findRenderObject();
    if (node is! RenderRepaintBoundary ||
        !node.attached ||
        !node.hasSize ||
        node.size.isEmpty) {
      return null;
    }
    final ratio = math.min(
        View.of(context!).devicePixelRatio, 2048 / node.size.longestSide);
    return node.toImage(pixelRatio: ratio);
  }

  /// Use the same origins and per-display pixel densities as ImagePaint.
  /// A combined Flutter screenshot alone would omit native HDR views.
  static Future<ui.Image?> capture(FFI ffi) async {
    final pi = ffi.ffiModel.pi;
    if (!pi.forceTextureRender) return _screen(ffi, pi.currentDisplay);
    final rect = ffi.ffiModel.rect;
    if (rect == null || rect.isEmpty || !rect.isFinite) return null;
    final tiles = <Rect>[];
    for (final d in pi.displays) {
      final density = pi.useLogicalDisplaySize ? d.scale : 1.0;
      tiles.add(Rect.fromLTWH(d.x - rect.left, d.y - rect.top,
          d.width / density, d.height / density));
    }
    if (tiles.isEmpty) return null;
    final frames = await Future.wait<ui.Image?>(
      List.generate(tiles.length, (i) => _screen(ffi, i)),
      cleanUp: (image) => image?.dispose(),
    );
    try {
      if (frames.contains(null)) return null;
      final scale = math.min(1.0, 2048 / rect.longestSide);
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder)..scale(scale);
      canvas.drawColor(const Color(0xff111322), BlendMode.src);
      final paint = Paint()..filterQuality = FilterQuality.low;
      for (var i = 0; i < tiles.length; i++) {
        final frame = frames[i]!;
        canvas.drawImageRect(
            frame,
            Rect.fromLTWH(
                0, 0, frame.width.toDouble(), frame.height.toDouble()),
            tiles[i],
            paint);
      }
      final picture = recorder.endRecording();
      try {
        return await picture.toImage(
            (rect.width * scale).ceil(), (rect.height * scale).ceil());
      } finally {
        picture.dispose();
      }
    } finally {
      for (final frame in frames) {
        frame?.dispose();
      }
    }
  }
}
