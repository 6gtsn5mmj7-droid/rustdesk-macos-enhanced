import 'dart:convert';

/// Quartz sends its display ID as the display name, independently of list order.
/// ID zero represents the operator's "all displays" selection.
class MacDisplayPreference {
  static const key = 'mac-display-preference-v1';

  final int id;
  final int width;
  final int height;

  const MacDisplayPreference(this.id, this.width, this.height);

  String encode() => jsonEncode({'id': id, 'w': width, 'h': height});

  static MacDisplayPreference? decode(String value) {
    if (value.isEmpty) return null;
    try {
      final data = jsonDecode(value);
      if (data is! Map) return null;
      final id = data['id'], w = data['w'], h = data['h'];
      if (id is! int ||
          id < 0 ||
          id > 0xffffffff ||
          w is! int ||
          h is! int ||
          w < 0 ||
          h < 0) {
        return null;
      }
      return MacDisplayPreference(id, w, h);
    } on FormatException {
      return null;
    }
  }

  bool isAdvertisedBy(String modes) {
    if (width <= 0 || height <= 0) return false;
    try {
      final entries = jsonDecode(modes);
      return entries is List &&
          entries.any(
            (r) => r is Map && r['width'] == width && r['height'] == height,
          );
    } on FormatException {
      return false;
    }
  }

  int? indexIn(List<int?> ids) {
    if (ids.isEmpty) return null;
    if (id == 0) return -1;
    final i = ids.indexOf(id);
    return i >= 0 && i == ids.lastIndexOf(id) ? i : null;
  }
}
