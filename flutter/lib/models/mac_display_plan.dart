import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui';

import 'platform_model.dart';

// Stay inside an odd-sized safe area, both at login and when Flutter later
// reports the same unrounded fullscreen canvas. Keep windowed rounding intact.
Size macDisplayArea(Size fullscreen, [Size? canvas]) {
  if (canvas != null && canvas != fullscreen) return canvas;
  return Size((fullscreen.width ~/ 2) * 2.0, (fullscreen.height ~/ 2) * 2.0);
}

// Match the peer key used by LoginConfigHandler.initialize.
String macDisplayPeerId(String id) {
  final parts = id.split('@');
  final peer = parts.first.replaceFirst(RegExp(r'[/\\]r$'), '');
  return parts.length == 1 ? peer : '$peer@${parts[1].split('?').first}';
}

// sessionAddSync snapshots the saved request, including sizes from older builds.
void prepareMacDisplayLogin(String remoteId) {
  final id = macDisplayPeerId(remoteId);
  final saved = bind.mainGetPeerFlutterOptionSync(id: id, k: MacDisplayPlan.key);
  final plan = MacDisplayPlan.decode(saved);
  if (plan == null || !plan.dynamicMode || !plan.usesLocal) return;
  final screen = platformFFI.macFullscreenSize();
  if (screen == null) return;
  final area = macDisplayArea(screen);
  if (!plan.withinBudget(area)) return;
  final updated = plan.refreshLoginSize(saved, area);
  if (updated != null) {
    bind.mainSetPeerFlutterOptionSync(id: id, k: MacDisplayPlan.key, v: updated);
  }
}

enum MacScreenMode { follow, physical, preset, dynamic }

const macLandscapeSizes = [
  Size(1280, 800),
  Size(1440, 900),
  Size(1680, 1050),
  Size(1728, 1080),
  Size(1920, 1200),
  Size(1920, 1080),
  Size(2560, 1440),
];

String macSizeText(Size size) =>
    '${size.width.round()} × ${size.height.round()}';

class MacScreenChoice {
  // A null size starts at the local fullscreen size, in logical points.
  Size? size;
  int scale;
  bool retina;
  int hz;

  MacScreenChoice({
    this.size,
    this.scale = 100,
    this.retina = true,
    this.hz = 60,
  });

  Size logical(Size area) {
    final base = size ?? area;
    double width = base.width;
    double height = base.height;
    if (width <= 0 || height <= 0 || !base.isFinite) {
      width = 1728;
      height = 1080;
    }
    // Keep the negotiated desktop landscape when a window becomes very narrow.
    height = math.min(width, height);
    final ratio = width / height;
    final minWidth = math.max(640.0, 400 * ratio);
    final maxWidth = math.min(3072.0, 1920 * ratio);
    final w = (width * scale / 100).clamp(
      math.min(minWidth, maxWidth),
      maxWidth,
    );
    final h = (w / ratio).clamp(400.0, 1920.0);
    return Size((w / 2).round() * 2.0, (h / 2).round() * 2.0);
  }

  Size pixels(Size area) => logical(area) * (retina ? 2 : 1);

  Map<String, dynamic> request(Size area) {
    final value = logical(area);
    return {
      'width': value.width.toInt(),
      'height': value.height.toInt(),
      'retina': retina,
      'hz': hz,
    };
  }

  Map<String, dynamic> toJson() => {
        'width': size?.width.toInt() ?? 0,
        'height': size?.height.toInt() ?? 0,
        'scale': scale,
        'retina': retina,
        'hz': hz,
      };

  static MacScreenChoice? decode(dynamic json) {
    if (json is! Map) return null;
    final width = json['width'], height = json['height'], scale = json['scale'];
    final hz = json['hz'], retina = json['retina'];
    if (width is! int ||
        height is! int ||
        scale is! int ||
        scale < 75 ||
        scale > 150 ||
        scale % 5 != 0 ||
        hz is! int ||
        (hz != 30 && hz != 60) ||
        retina is! bool) {
      return null;
    }
    if (width != 0 || height != 0) {
      if (width < 640 ||
          width > 3072 ||
          height < 400 ||
          height > 1920 ||
          width < height ||
          width.isOdd ||
          height.isOdd) {
        return null;
      }
    }
    return MacScreenChoice(
      size: width == 0 ? null : Size(width.toDouble(), height.toDouble()),
      scale: scale,
      retina: retina,
      hz: hz,
    );
  }
}

class MacDisplayPlan {
  static const key = 'mac-display-v1';
  static const updateKey = 'mac-display-update-v1';
  static const maxPixels = 32000000;
  MacScreenMode mode;
  List<MacScreenChoice> screens;
  bool vertical;
  bool disconnect;
  bool followWindow;
  bool hdr;

  MacDisplayPlan({
    this.mode = MacScreenMode.preset,
    List<MacScreenChoice>? screens,
    this.vertical = false,
    this.disconnect = true,
    this.followWindow = true,
    this.hdr = false,
  }) : screens = screens ?? [MacScreenChoice()];

  bool get dynamicMode => mode == MacScreenMode.dynamic;
  bool get usesLocal => screens.any((s) => s.size == null);

  // Change only the cached dimensions. Keep fixed screens and other options
  // (including ones from a newer client) intact.
  String? refreshLoginSize(String saved, Size area) {
    final data = jsonDecode(saved);
    final modes = data['request']['screens'];
    if (modes is! List || modes.length != screens.length) return null;
    var changed = false;
    for (var i = 0; i < screens.length; i++) {
      if (screens[i].size != null) continue;
      final mode = modes[i];
      if (mode is! Map || mode['width'] is! int || mode['height'] is! int) {
        return null;
      }
      final size = screens[i].logical(area);
      if (mode['width'] == size.width && mode['height'] == size.height) continue;
      mode['width'] = size.width.toInt();
      mode['height'] = size.height.toInt();
      changed = true;
    }
    return changed ? jsonEncode(data) : null;
  }

  bool withinBudget(Size area) =>
      !dynamicMode ||
      screens.fold<double>(0, (sum, screen) {
            final size = screen.pixels(area);
            return sum + size.width * size.height;
          }) <=
          maxPixels;

  Map<String, dynamic> request(Size area) => {
        'mode': mode.name,
        if (dynamicMode) ...{
          'screens': screens.map((s) => s.request(area)).toList(),
          'vertical': vertical,
          'disconnect': disconnect,
          'hdr': hdr,
        },
      };

  // Keep editable settings local. Only 'request' is carried over the wire.
  String encode(Size area) => jsonEncode({
        'request': request(area),
        'screens': screens.map((s) => s.toJson()).toList(),
        'hdr': hdr,
        'hdrVideo': hdr, // Keep the video opt-in readable by older builds.
        'followWindow': followWindow,
        'vertical': vertical,
        'disconnect': disconnect,
      });

  static MacDisplayPlan? decode(String saved) {
    if (saved.isEmpty) return null;
    try {
      final data = jsonDecode(saved);
      if (data is! Map || data['request'] is! Map) return null;
      final mode = data['request']['mode'];
      final screens = data['screens'];
      if (screens is! List ||
          screens.isEmpty ||
          screens.length > 3 ||
          (data.containsKey('hdr') && data['hdr'] is! bool) ||
          (data.containsKey('hdrVideo') && data['hdrVideo'] is! bool) ||
          data['followWindow'] is! bool ||
          data['vertical'] is! bool ||
          data['disconnect'] is! bool ||
          !MacScreenMode.values.any((e) => e.name == mode)) {
        return null;
      }
      final choices = screens
          .map(MacScreenChoice.decode)
          .whereType<MacScreenChoice>()
          .toList();
      if (choices.length != screens.length) return null;
      return MacDisplayPlan(
        mode: MacScreenMode.values.byName(mode),
        screens: choices,
        vertical: data['vertical'],
        disconnect: data['disconnect'],
        followWindow: data['followWindow'],
        // A desktop-only preference predating HDR video is not a video opt-in.
        hdr: data['hdrVideo'] == true,
      );
    } on FormatException {
      return null;
    }
  }
}

/// Only the owning remote window drives changes. A detached monitor shares the
/// same backing session and must not compete with its parent on every resize.
class MacDisplaySession {
  String status = '';
  List<int> ids = const [];
  bool disconnected = false;
  bool hdrActive = false;
  bool hdrUnavailable = false;
  Timer? _timer;
  MacDisplayPlan? _plan;
  String? _lastRequest;
  void Function(String request)? _send;
  Size? _canvas;
  bool get active => status == 'dynamic' && ids.isNotEmpty;
  bool get canUpdate => active && _send != null;

  MacScreenChoice? windowFollower(int? id) {
    final plan = _plan;
    final slot = id == null ? -1 : ids.indexOf(id);
    if (!canUpdate || plan == null || !plan.followWindow ||
        slot < 0 || slot >= plan.screens.length) {
      return null;
    }
    final screen = plan.screens[slot];
    return screen.size == null ? screen : null;
  }

  bool owns(int? id) => active && ids.contains(id);
  bool lostAll(Iterable<int?> current) => active && !current.any(owns);

  // A physical monitor can return at index 0 after Screen Sharing exits.
  // Follow only the selected leased screen, never a manual or combined view.
  int? movedIndex(int selected, int? previousId, List<int?> displays) {
    if (previousId == null || !owns(previousId)) return null;
    final index = reconnectedIndex(-1, previousId, displays);
    return index == selected ? null : index;
  }

  void clear() {
    _timer?.cancel();
    _plan = null;
    _lastRequest = null;
    _send = null;
    _canvas = null;
    status = '';
    ids = const [];
    disconnected = false;
    hdrActive = false;
    hdrUnavailable = false;
  }

  void start(
    Map<String, dynamic> event,
    String saved,
    Size? canvas,
    void Function(String request)? send,
  ) {
    clear();
    status = event['mac_display_status']?.toString() ?? '';
    disconnected = event['mac_physical_disconnected'] == 'true';
    try {
      final list = jsonDecode(event['mac_display_ids']?.toString() ?? '[]');
      if (list is List &&
          list.isNotEmpty &&
          list.length <= 3 &&
          list.every((e) => e is int && e > 0 && e <= 0xffffffff) &&
          list.toSet().length == list.length) {
        ids = list.cast<int>();
      }
    } on FormatException {
      return;
    }
    if (!active) return;
    hdrActive = event['mac_virtual_hdr'] == 'true';
    final plan = MacDisplayPlan.decode(saved);
    if (plan == null ||
        !plan.dynamicMode ||
        plan.screens.length != ids.length) {
      return;
    }
    hdrUnavailable = !hdrActive && event['mac_virtual_hdr_available'] != 'true';
    if (send == null) return;
    // Preserve the preference for a future login. Older agents must still
    // receive normal SDR canvas updates after a capability fallback.
    plan.hdr = hdrActive;
    _plan = plan;
    _send = send;
    final sent = jsonDecode(saved)['request'] as Map<String, dynamic>;
    sent['hdr'] = hdrActive;
    _lastRequest = jsonEncode(sent);
    if (plan.usesLocal && !plan.followWindow) {
      final screen = platformFFI.macFullscreenSize();
      if (screen != null) _submit(macDisplayArea(screen));
    } else if (canvas != null) {
      resize(canvas);
    }
  }

  bool canApply(MacDisplayPlan plan) =>
      canUpdate &&
      plan.dynamicMode &&
      plan.screens.length == ids.length &&
      plan.disconnect == _plan?.disconnect;

  bool save(String saved, Size area) {
    _timer?.cancel();
    final plan = MacDisplayPlan.decode(saved);
    if (plan == null || !canUpdate) return false;
    if (hdrUnavailable) plan.hdr = false;
    if (!canApply(plan)) {
      // A different layout waits for reconnect. Match the video switch on
      // the current desktop without sending any of the pending layout.
      final previous = _lastRequest;
      if (previous != null && _plan?.hdr != plan.hdr) {
        final current = jsonDecode(previous) as Map<String, dynamic>;
        current['hdr'] = plan.hdr;
        _plan?.hdr = plan.hdr;
        final message = jsonEncode(current);
        _lastRequest = message;
        _send?.call(message);
      }
      return false;
    }
    _plan = plan;
    _submit(area);
    return true;
  }

  void resize(Size canvas, {VoidCallback? onUnchanged}) {
    if (!canUpdate ||
        _canvas == canvas ||
        !canvas.isFinite ||
        canvas.width < 320 ||
        canvas.height < 200) {
      return;
    }
    _canvas = canvas;
    _timer?.cancel();
    if (_plan?.usesLocal != true || _plan?.followWindow != true) return;
    _timer = Timer(const Duration(milliseconds: 750), () {
      final screen = canvas.width % 2 == 0 && canvas.height % 2 == 0
          ? null
          : platformFFI.macFullscreenSize();
      if (!_submit(screen == null ? canvas : macDisplayArea(screen, canvas))) {
        onUnchanged?.call();
      }
    });
  }

  bool _submit(Size area) {
    final plan = _plan;
    if (plan == null || !plan.withinBudget(area)) return false;
    final value = jsonEncode(plan.request(area));
    if (_lastRequest == value) return false;
    _lastRequest = value;
    _send?.call(value);
    return true;
  }

  void retryOnNextChange() {
    // Do not keep requesting a rejected HDR change on every window resize.
    // The owner's saved preference remains intact for a future login.
    _plan?.hdr = hdrActive;
    _lastRequest = null;
  }

  int? reconnectedIndex(int previousSlot, int previousId, List<int?> displays) {
    if (!active || previousSlot >= ids.length) return null;
    final id = previousSlot < 0 ? previousId : ids[previousSlot];
    final index = displays.indexOf(id);
    return index < 0 || index != displays.lastIndexOf(id) ? null : index;
  }

  List<int> orderedIndices(List<int?> displays) {
    if (!active) return const [];
    final indexes = ids.map((id) => displays.indexOf(id)).toList();
    return indexes.contains(-1) ? const [] : indexes;
  }
}

String? macDisplayNotice(String status) {
  switch (status) {
    case 'invalid':
      return '远端不支持这组显示参数，已保留当前桌面。';
    case 'busy':
      return '目标屏幕暂不可用或其他布局正在使用，已保留当前桌面。';
    case 'denied':
      return '请检查远端显示联动开关和控制权限。使用预设屏时还需配对。';
    case 'timeout':
    case 'failed':
      return '远端无法确认显示布局，请检查显示助手。';
    case 'unavailable':
      return '已保留当前桌面。请确认远端显示助手已启动。使用预设屏时还需配对。';
    default:
      return null;
  }
}
