import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// One continuous transition from the first change in the local viewport
/// through the debounced request, decoder reset and first stable new picture.
/// Size.zero means the window is moving and the target is not known yet.
class MacDisplayTransition {
  static const channel = MethodChannel('rustdesk/macos/desktop-transition');

  static Future<Size?> hdrFrameSize(String token) async {
    try {
      final size = await channel.invokeListMethod<int>('frameSize', token);
      if (size != null && size.length == 2) {
        return Size(size[0].toDouble(), size[1].toDouble());
      }
    } on MissingPluginException {
      // An older embedded host can only report display metadata.
    } on PlatformException catch (e) {
      debugPrint('Cannot read HDR frame dimensions: ${e.code}');
    }
    return null;
  }

  final visible = ValueNotifier<Size?>(null);
  Timer? _timeout;
  Timer? _settle;
  int? _screen;
  Size? _requested;
  bool _sawEarlyFrame = false;
  bool _refreshed = false;
  bool _moving = false;
  bool _matched = false;

  bool get pending => _screen != null;

  void _show(int screen, Size size) {
    _settle?.cancel();
    _settle = null;
    _timeout?.cancel();
    _screen = screen;
    _requested = null;
    _matched = false;
    _sawEarlyFrame = false;
    _refreshed = false;
    visible.value = size;
    _timeout = Timer(const Duration(seconds: 8), clear);
  }

  // Arm before AppKit changes the canvas. During live changes keep the
  // existing snapshot rather than taking another picture of an interim frame.
  void preview(int screen, [Size? size]) {
    if (size == null) {
      // A reversal during the previous settle interval owns the same still,
      // but the previous frame must no longer be able to remove it.
      _moving = true;
    } else if (_screen == screen && size == _requested) {
      return;
    }
    _show(screen, size ?? Size.zero);
  }

  // Failed/no-op fullscreen changes don't necessarily deliver new metrics.
  void windowSettled() {
    _moving = false;
    if (!pending) return;
    if (_matched) {
      _finishAfterLayout();
    } else if (_requested == null) {
      _timeout?.cancel();
      _timeout = Timer(const Duration(milliseconds: 850), cancelPreview);
    }
  }

  void cancelPreview() {
    if (!_moving && _requested == null) clear();
  }

  void start(int screen, Size requested, Size current) {
    if (requested == current || requested.isEmpty || !requested.isFinite) {
      clear();
      return;
    }
    _show(screen, requested);
    _requested = requested;
  }

  void selectionChanged(Iterable<int?> screens) {
    if (pending && !screens.contains(_screen)) clear();
  }

  void frame(int? screen, Size size) {
    if (_screen != screen || _requested == null) return;
    _matched = _requested == size;
    if (!_matched) {
      _sawEarlyFrame = true;
      _settle?.cancel();
      _settle = null;
      return;
    }
    if (!_moving) _finishAfterLayout();
  }

  void _finishAfterLayout() {
    // A Metal view or texture can be replaced on the following layout.
    // Wait once, never extend the deadline on every decoded frame.
    _settle ??= Timer(const Duration(milliseconds: 170), clear);
  }

  // A static HDR screen can send its only keyframe before SwitchDisplay.
  // Ask once for a fresh frame after the matching metadata has caught up.
  bool needsRefresh(int? screen, Size size) {
    if (_refreshed ||
        !_sawEarlyFrame ||
        _screen != screen ||
        _requested != size) {
      return false;
    }
    _refreshed = true;
    return true;
  }

  void clear() {
    _matched = false;
    _moving = false;
    _timeout?.cancel();
    _settle?.cancel();
    _settle = null;
    _screen = null;
    _requested = null;
    _sawEarlyFrame = false;
    _refreshed = false;
    visible.value = null;
  }
}
