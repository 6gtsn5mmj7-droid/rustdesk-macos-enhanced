import 'dart:async';
import 'package:flutter/material.dart';

class PrivacyModeNotice extends StatefulWidget {
  final double? pointerY;
  final String message;
  final String closeLabel;
  final VoidCallback onDismissed;

  const PrivacyModeNotice({
    super.key,
    required this.pointerY,
    required this.message,
    required this.closeLabel,
    required this.onDismissed,
  });

  @override
  State<PrivacyModeNotice> createState() => _PrivacyModeNoticeState();
}

class _PrivacyModeNoticeState extends State<PrivacyModeNotice>
    with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  late final Timer _timer;
  // Freeze the slot when the notice appears. A hit-test change under a stationary
  // pointer would release the remote canvas's native macOS keyboard grab.
  late final double _top =
      widget.pointerY != null &&
          widget.pointerY! >= 76 &&
          widget.pointerY! <= 132
      ? 144
      : 76;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(seconds: 3), _dismiss);
  }

  void _dismiss() {
    _timer.cancel();
    if (_animation.status != AnimationStatus.dismissed) return;
    _animation.forward().then((_) {
      if (mounted) widget.onDismissed();
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: _top,
      left: 72,
      right: 72,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 56),
          child: ExcludeFocus(
            child: ClipRect(
              child: SlideTransition(
                position: Tween(begin: Offset.zero, end: const Offset(0, -1))
                    .animate(
                      CurvedAnimation(parent: _animation, curve: Curves.easeIn),
                    ),
                child: Material(
                  color: Theme.of(context).colorScheme.inverseSurface,
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.only(left: 14),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            widget.message,
                            style: TextStyle(
                              color: Theme.of(
                                context,
                              ).colorScheme.onInverseSurface,
                            ),
                          ),
                        ),
                        Semantics(
                          label: widget.closeLabel,
                          button: true,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _dismiss,
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: Icon(
                                Icons.close,
                                size: 18,
                                color: Theme.of(
                                  context,
                                ).colorScheme.onInverseSurface,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
