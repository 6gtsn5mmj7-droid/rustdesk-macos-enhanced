import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';

/// A request is not a frame. Keep the previous picture until a frame for the
/// requested logical size arrives. Fast changes never flash a loading screen.
class MacDisplayTransition {
  final visible = ValueNotifier<Size?>(null);
  Timer? _delay;
  Timer? _timeout;
  int? _screen;
  Size? _size;
  bool _sawEarlyFrame = false;
  bool _refreshed = false;

  bool get pending => _size != null;

  void start(int screen, Size requested, Size current) {
    clear();
    if (requested == current || requested.isEmpty || !requested.isFinite) {
      return;
    }
    _screen = screen;
    _size = requested;
    _delay = Timer(const Duration(milliseconds: 180), () {
      visible.value = _size;
    });
    _timeout = Timer(const Duration(seconds: 8), clear);
  }

  void selectionChanged(Iterable<int?> screens) {
    if (pending && !screens.contains(_screen)) clear();
  }

  void frame(int? screen, Size size) {
    if (!pending || _screen != screen) return;
    if (_size == size) {
      clear();
    } else {
      _sawEarlyFrame = true;
    }
  }

  // A static HDR screen can send its only keyframe before SwitchDisplay.
  // Ask once for a fresh frame after the matching metadata has caught up.
  bool needsRefresh(int? screen, Size size) {
    if (_refreshed || !_sawEarlyFrame || _screen != screen || _size != size) {
      return false;
    }
    _refreshed = true;
    return true;
  }

  void clear() {
    _delay?.cancel();
    _timeout?.cancel();
    _screen = null;
    _size = null;
    _sawEarlyFrame = false;
    _refreshed = false;
    visible.value = null;
  }
}
