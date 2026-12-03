import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/models/mac_display_preference.dart';

void main() {
  test(
    'restore the selected Quartz display after reordering; keep the current mode when unavailable',
    () {
      final saved = MacDisplayPreference.decode(
        const MacDisplayPreference(27, 1440, 900).encode(),
      )!;
      expect(saved.indexIn([27, 4]), 0);
      expect(saved.indexIn([4, 27]), 1);
      expect(saved.indexIn([4, 33]), isNull);
      expect(saved.indexIn([27, 27]), isNull);
      expect(saved.isAdvertisedBy('[{"width":1440,"height":900}]'), isTrue);
      expect(saved.isAdvertisedBy('[{"width":1920,"height":1080}]'), isFalse);
      expect(saved.isAdvertisedBy(''), isFalse);
      expect(MacDisplayPreference.decode('{"w":900}'), isNull);
    },
  );
}
