import 'package:flutter/foundation.dart';

/// Phases belong to one desktop window. Only verified events advance the
/// checklist. Older hosts skip the optional display messages entirely.
enum MacConnectionStage {
  idle,
  connecting,
  login,
  approval,
  sharing,
  checking,
  preparing,
  image,
  ready,
}

class MacConnectionProgress extends ChangeNotifier {
  MacConnectionStage _stage = MacConnectionStage.idle;
  String _title = '';
  bool _fallback = false;
  bool _transportReady = false;
  final _clock = Stopwatch();

  MacConnectionStage get stage => _stage;
  String get title => _title;
  bool get fallback => _fallback;
  int get elapsedSeconds => _clock.elapsed.inSeconds;
  bool get visible =>
      _stage != MacConnectionStage.idle && _stage != MacConnectionStage.ready;

  int get currentStep => switch (_stage) {
        MacConnectionStage.connecting => 0,
        MacConnectionStage.login || MacConnectionStage.approval => 1,
        MacConnectionStage.image => 3,
        MacConnectionStage.ready => 4,
        _ => 2,
      };

  String get message => switch (_stage) {
        MacConnectionStage.connecting => 'Connecting...',
        MacConnectionStage.login =>
          'Waiting for the remote desktop to be ready',
        MacConnectionStage.approval =>
          'Please wait for the remote side to accept your session request...',
        MacConnectionStage.sharing =>
          'Waiting for the previous screen sharing session to release its display',
        MacConnectionStage.checking => 'Checking the remote display layout',
        MacConnectionStage.preparing =>
          'Configuring the remote virtual display',
        MacConnectionStage.image => 'Connected, waiting for image...',
        _ => '',
      };

  void _show(MacConnectionStage next) {
    final wasVisible = visible;
    _stage = next;
    if (!visible) {
      _clock.stop();
    } else if (!wasVisible) {
      _clock
        ..reset()
        ..start();
    }
    notifyListeners();
  }

  void begin(String name, {bool loggingIn = false}) {
    if (visible && !loggingIn) return;
    _title = name;
    _fallback = false;
    if (loggingIn) _transportReady = true;
    _show(_transportReady
        ? MacConnectionStage.login
        : MacConnectionStage.connecting);
  }

  void connected() {
    _transportReady = true;
    if (_stage == MacConnectionStage.connecting) {
      _show(MacConnectionStage.login);
    }
  }

  void waitingForApproval() {
    if (visible && currentStep <= 1) _show(MacConnectionStage.approval);
  }

  /// A remote status can only refine an existing wait. Never reopen a
  /// dismissed view or cover an authentication prompt on the peer's say-so.
  void display(String stage) {
    if (!visible || _stage == MacConnectionStage.image) return;
    final next = switch (stage) {
      'sharing' => MacConnectionStage.sharing,
      'checking' => MacConnectionStage.checking,
      'preparing' => MacConnectionStage.preparing,
      _ => null,
    };
    if (next == null ||
        next == _stage ||
        _stage == MacConnectionStage.preparing) {
      return;
    }
    _show(next);
  }

  void waitingForImage(String name, {required bool fallback}) {
    if (_stage == MacConnectionStage.image &&
        _title == name &&
        _fallback == fallback) {
      return;
    }
    _title = name;
    _fallback = fallback;
    _show(MacConnectionStage.image);
  }

  void reveal() {
    _transportReady = false;
    if (visible) _show(MacConnectionStage.ready);
  }

  void dismiss() {
    _transportReady = false;
    if (visible) _show(MacConnectionStage.idle);
  }
}
