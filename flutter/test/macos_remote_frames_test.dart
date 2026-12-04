import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/desktop/pages/macos_full_screen_focus_recovery.dart';

void main() {
  test(
      'a long Space switch requests one refresh, a quick focus change skips it',
      () {
    final recovery = MacOSVideoRecovery();
    final start = DateTime(2026);
    final later = start.add(const Duration(minutes: 10));
    recovery.leave(start);
    expect(
        recovery.resume(start.add(const Duration(milliseconds: 250))), isFalse);
    recovery.leave(start);
    recovery.leave(later); // The hidden notification may follow the blur.
    expect(recovery.resume(later), isTrue);
    expect(recovery.resume(later), isFalse);
  });
}
