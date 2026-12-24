import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/mac_connection_progress.dart';

/// Lives above the page's replaceable video/dialog tree. A successful first
/// frame reveals the real desktop. Errors and credential prompts remove the
/// cover immediately so it cannot intercept their keyboard or pointer input.
class MacConnectionLayer extends StatelessWidget {
  final MacConnectionProgress progress;
  final String Function(String) localize;
  final VoidCallback onCancel;

  const MacConnectionLayer({
    super.key,
    required this.progress,
    required this.localize,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: progress,
        builder: (context, _) => MacWaitFade(
          immediate: progress.stage == MacConnectionStage.idle,
          child: !progress.visible
              ? null
              : Material(
                  type: MaterialType.transparency,
                  child: MacDisplayWait(
                    title: progress.title,
                    status: localize(progress.message),
                    currentStep: progress.currentStep,
                    elapsedSeconds: progress.elapsedSeconds,
                    fallback: progress.fallback,
                    localize: localize,
                    cancelLabel: localize('Cancel'),
                    onCancel: () {
                      if (!progress.visible) return;
                      progress.dismiss();
                      onCancel();
                    },
                  ),
                ),
        ),
      );
}

/// Keep just the outgoing overlay for the fade. Never duplicate the remote
/// texture or animate the entire desktop, which may be a native HDR view.
class MacWaitFade extends StatefulWidget {
  final Widget? child;
  final bool immediate;

  const MacWaitFade({super.key, this.child, this.immediate = false});

  @override
  State<MacWaitFade> createState() => _MacWaitFadeState();
}

class _MacWaitFadeState extends State<MacWaitFade>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final _fade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 130),
    reverseDuration: const Duration(milliseconds: 200),
  );
  Widget? _painted;
  bool _reduce = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A secondary engine may render only a single forced frame when a Space
    // changes. Do not leave a transparent, pointer-blocking layer behind.
    if (_painted != null && state == AppLifecycleState.hidden) {
      _fade.value = widget.child == null ? 0 : 1;
      if (widget.child == null) setState(() => _painted = null);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduce = !_tickerEnabled(context) ||
        MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.accessibleNavigationOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(MacWaitFade oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final immediate = _reduce || !WidgetsBinding.instance.framesEnabled;
    if (widget.child != null) {
      _painted = widget.child;
      if (immediate) {
        _fade.value = 1;
      } else if (_fade.status != AnimationStatus.forward &&
          !_fade.isCompleted) {
        _fade.forward();
      }
    } else if (_painted != null) {
      if (immediate || widget.immediate || _fade.value == 0) {
        _fade.value = 0;
        _painted = null;
      } else if (_fade.status != AnimationStatus.reverse) {
        _fade.reverse().then((_) {
          if (mounted && widget.child == null) setState(() => _painted = null);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_painted == null) return const SizedBox.shrink();
    final exiting = widget.child == null;
    return AbsorbPointer(
      absorbing: exiting,
      child: ExcludeFocus(
        excluding: exiting,
        child: FadeTransition(
          opacity: _fade.drive(CurveTween(curve: Curves.easeInOut)),
          child: _painted,
        ),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _fade.dispose();
    super.dispose();
  }
}

String _english(String text) => text;

// Flutter 3.24 compatibility. TickerMode.valuesOf is newer.
// ignore: deprecated_member_use
bool _tickerEnabled(BuildContext context) => TickerMode.of(context);

/// Only the illustration repaints while the connection is pending. The
/// desktop, progress labels and cancel action stay in separate layers.
class MacDisplayWait extends StatefulWidget {
  final String title;
  final String status;
  final String cancelLabel;
  final VoidCallback? onCancel;
  final int currentStep;
  final int elapsedSeconds;
  final bool fallback;
  final String Function(String) localize;
  final Size? resolution;

  const MacDisplayWait({
    super.key,
    required this.title,
    required this.status,
    required this.cancelLabel,
    required this.onCancel,
    required this.currentStep,
    this.elapsedSeconds = 0,
    this.fallback = false,
    this.localize = _english,
  }) : resolution = null;

  const MacDisplayWait.resizing({
    super.key,
    required Size size,
    required this.status,
  })  : resolution = size,
        title = '',
        cancelLabel = '',
        onCancel = null,
        currentStep = 3,
        elapsedSeconds = 0,
        fallback = false,
        localize = _english;

  @override
  State<MacDisplayWait> createState() => _MacDisplayWaitState();
}

class _MacDisplayWaitState extends State<MacDisplayWait>
    with SingleTickerProviderStateMixin {
  final _cancelFocus = FocusNode();
  final _elapsed = ValueNotifier<int>(0);
  Timer? _clock;
  bool _reduce = false;
  @override
  void initState() {
    super.initState();
    if (widget.onCancel != null) {
      final start = widget.elapsedSeconds;
      _elapsed.value = start;
      _clock = Timer.periodic(
          const Duration(seconds: 1), (t) => _elapsed.value = start + t.tick);
    }
  }

  late final _motion = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 6),
  );

  bool get _visible => _tickerEnabled(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.onCancel != null && _visible) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            widget.onCancel != null &&
            _visible &&
            _cancelFocus.canRequestFocus &&
            !_cancelFocus.hasFocus) {
          _cancelFocus.requestFocus();
        }
      });
    }
    _reduce = MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.accessibleNavigationOf(context);
    if (_reduce) {
      _motion.stop();
      _motion.value = 0.18;
    } else if (!_motion.isAnimating) {
      _motion.repeat();
    }
  }

  @override
  void dispose() {
    _clock?.cancel();
    _elapsed.dispose();
    _cancelFocus.dispose();
    _motion.dispose();
    super.dispose();
  }

  Widget _steps(Color foreground, Color accent, bool dark, bool compact) {
    final t = widget.localize;
    final labels = [
      t('Connect to device'),
      t('Verify identity'),
      t(widget.fallback ? 'Using current display' : 'Prepare displays'),
      t('Receive first frame'),
    ];
    final done = dark ? const Color(0xff4bd8a4) : const Color(0xff16855e);
    final pending = foreground.withAlpha(dark ? 150 : 155);
    final height = compact ? 27.0 : 33.0;
    return Container(
      width: 280,
      padding: EdgeInsets.symmetric(horizontal: 18, vertical: compact ? 7 : 11),
      decoration: BoxDecoration(
        color: dark ? const Color(0x55152038) : const Color(0x99ffffff),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: foreground.withAlpha(dark ? 35 : 21)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < labels.length; i++)
            Builder(builder: (context) {
              final active = i == widget.currentStep;
              final complete = i < widget.currentStep;
              final warning = i == 2 && widget.fallback;
              final color = active
                  ? accent
                  : complete
                      ? foreground
                      : pending;
              final status = active
                  ? 'In progress'
                  : complete
                      ? 'Completed'
                      : 'Pending';
              return Semantics(
                label: warning ? labels[i] : '${labels[i]}, ${t(status)}',
                excludeSemantics: true,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: height),
                  child: Row(
                    children: [
                      SizedBox.square(
                        dimension: 20,
                        child: Center(
                          child: warning
                              ? Icon(Icons.info_outline_rounded,
                                  size: 18,
                                  color: dark
                                      ? const Color(0xffffcc83)
                                      : const Color(0xff995100))
                              : complete
                                  ? Icon(Icons.check_circle_rounded,
                                      size: 18, color: done)
                                  : active
                                      ? SizedBox.square(
                                          dimension: 15,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2.3,
                                            strokeCap: StrokeCap.round,
                                            color: accent,
                                            backgroundColor:
                                                accent.withAlpha(39),
                                            value: _reduce ? 0.66 : null,
                                          ),
                                        )
                                      : Icon(Icons.circle_outlined,
                                          size: 16,
                                          color: foreground.withAlpha(85)),
                        ),
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                          child: Text(labels[i],
                              style: TextStyle(
                                color: color,
                                fontSize: 13,
                                fontWeight:
                                    active ? FontWeight.w600 : FontWeight.w500,
                              ))),
                      if (active && !compact)
                        Text(t('Elapsed'),
                            style: TextStyle(color: accent, fontSize: 11.5)),
                      if (active)
                        ValueListenableBuilder<int>(
                          valueListenable: _elapsed,
                          builder: (context, seconds, _) {
                            final minutes =
                                (seconds ~/ 60).toString().padLeft(2, '0');
                            final rest =
                                (seconds % 60).toString().padLeft(2, '0');
                            return Padding(
                              padding: const EdgeInsets.only(left: 8),
                              child: Text('$minutes:$rest',
                                  style: TextStyle(
                                    color: accent,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w500,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures()
                                    ],
                                  )),
                            );
                          },
                        ),
                    ],
                  ),
                ),
              );
            }),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.resolution;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final foreground = dark || size != null
        ? const Color(0xfff4f8ff)
        : const Color(0xff182b50);
    final accent = dark ? const Color(0xff9cddff) : const Color(0xff1857bc);
    final label = Text(
      widget.status,
      textAlign: TextAlign.center,
      style: TextStyle(
        fontWeight: FontWeight.w500,
        color: foreground.withAlpha(219),
        fontSize: 13,
        letterSpacing: 0.2,
      ),
    );

    if (size != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: Color(0x75061020)),
          Center(
            child: FractionallySizedBox(
              widthFactor: 0.86,
              heightFactor: 0.86,
              child: Center(
                child: AspectRatio(
                  aspectRatio: size.aspectRatio,
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: _DisplayPainter(
                        _motion,
                        frame: true,
                        dark: true,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: const Color(0xc919253e),
                  border: Border.all(color: Colors.white24),
                  borderRadius: BorderRadius.circular(21),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 28,
                    vertical: 16,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${size.width.round()} × ${size.height.round()}',
                        style: TextStyle(
                          color: foreground,
                          fontSize: 29,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(height: 4),
                      label,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    final cancel = widget.onCancel!;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): cancel},
      child: Focus(
        focusNode: _cancelFocus,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(0, -0.23),
              radius: 0.9,
              colors: dark
                  ? const [
                      Color(0xff233353),
                      Color(0xff101a2d),
                      Color(0xff0b1120),
                    ]
                  : const [
                      Color(0xfffbfdff),
                      Color(0xffebf2fc),
                      Color(0xffdce5f5),
                    ],
            ),
          ),
          child: LayoutBuilder(
            builder: (context, bounds) {
              final compact = bounds.maxHeight < 475;
              final height =
                  (bounds.maxHeight - (compact ? 285 : 348)).clamp(0.0, 186.0);
              return Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 22,
                    vertical: 14,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (height > 44)
                        RepaintBoundary(
                          child: SizedBox(
                            width: 480,
                            height: height,
                            child: CustomPaint(
                              painter: _DisplayPainter(
                                _motion,
                                frame: false,
                                dark: dark,
                              ),
                            ),
                          ),
                        ),
                      Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: foreground,
                          fontSize: 24,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.4,
                        ),
                      ),
                      SizedBox(height: compact ? 6 : 9),
                      Semantics(
                        liveRegion: true,
                        child: AnimatedSwitcher(
                          duration: _reduce
                              ? Duration.zero
                              : const Duration(milliseconds: 120),
                          child: KeyedSubtree(
                              key: ValueKey(widget.status), child: label),
                        ),
                      ),
                      SizedBox(height: compact ? 12 : 19),
                      _steps(foreground, accent, dark, compact),
                      SizedBox(height: compact ? 12 : 20),
                      TextButton(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(152, 36),
                          foregroundColor: accent,
                          backgroundColor: accent.withAlpha(26),
                          shape: StadiumBorder(
                            side: BorderSide(
                              color: accent.withAlpha(51),
                            ),
                          ),
                        ),
                        onPressed: cancel,
                        child: Text(widget.cancelLabel),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _DisplayPainter extends CustomPainter {
  final Animation<double> motion;
  final bool frame;
  final bool dark;

  _DisplayPainter(this.motion, {required this.frame, required this.dark})
      : super(repaint: motion);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final phase = motion.value * math.pi * 2;
    if (frame) {
      _edge(canvas, (Offset.zero & size).deflate(1), 18, phase);
      return;
    }
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    final scale = math.min(size.width / 460, size.height / 198);
    canvas.scale(scale);
    final particles = Paint();
    for (var i = 0; i < 42; i++) {
      final angle = i * 2.4;
      final light = (math.sin(angle + phase * 2) + 1) / 2;
      final center = Offset(
        math.cos(angle) * (112 + (i * 47) % 105) + 6 * math.sin(phase + angle),
        math.sin(angle) * (45 + (i * 31) % 41) + 6 * math.cos(phase + angle),
      );
      particles.color =
          (dark ? const Color(0xffa0dcff) : const Color(0xff416fc7))
              .withAlpha(31 + (light * 132).round());
      final side = 1 + light * 2;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: center, width: side, height: side),
          const Radius.circular(0.8),
        ),
        particles,
      );
    }

    // Two floating panes with independent angles and a traveling rim light.
    for (var i = 0; i < 2; i++) {
      final front = i == 1;
      canvas.save();
      canvas.translate(
        front ? 10 : -10,
        (front ? 6 : -6) + 5 * math.sin(phase + i * 1.7),
      );
      canvas.rotate((front ? -0.13 : 0.075) + 0.05 * math.sin(phase + i));
      final rect = Rect.fromCenter(
        center: Offset.zero,
        width: front ? 148 : 170,
        height: front ? 94 : 106,
      );
      final pane = RRect.fromRectAndRadius(rect, const Radius.circular(19));
      canvas.drawShadow(
        Path()..addRRect(pane),
        const Color(0x895175ba),
        11,
        true,
      );
      canvas.drawRRect(
        pane,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: front
                ? const [
                    Color(0xf44aa7ed),
                    Color(0xf03566da),
                    Color(0xf06955c6),
                  ]
                : const [Color(0x5595ddff), Color(0x67716ae5)],
          ).createShader(rect),
      );
      _edge(canvas, rect, 19, phase + i * math.pi);
      if (front) {
        canvas.translate(-4 + 5 * math.sin(phase), -1 + 3 * math.cos(phase));
        final cursor = Path()
          ..moveTo(-10, -20)
          ..lineTo(17, 6)
          ..lineTo(5, 6)
          ..lineTo(11, 19)
          ..lineTo(4, 22)
          ..lineTo(-2, 9)
          ..lineTo(-10, 18)
          ..close();
        canvas.drawShadow(cursor, const Color(0x99091d58), 4, false);
        canvas.drawPath(cursor, Paint()..color = Colors.white);
      }
      canvas.restore();
    }
    canvas.restore();
  }

  void _edge(Canvas canvas, Rect rect, double radius, double angle) {
    if (rect.isEmpty) return;
    final outline = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    final edge = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = frame ? 2.0 : 1.5
      ..shader = SweepGradient(
        colors: const [
          Color(0xff77ccff),
          Color(0xfffbffff),
          Color(0xff7ceeda),
          Color(0x78719bed),
          Color(0xffc5a8ff),
          Color(0xff77ccff),
        ],
        transform: GradientRotation(angle),
      ).createShader(rect);
    canvas.drawRRect(outline, edge);
    edge
      ..strokeWidth = frame ? 8 : 5
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, frame ? 9 : 5);
    canvas.drawRRect(outline, edge);
  }

  @override
  bool shouldRepaint(_DisplayPainter old) =>
      motion != old.motion || frame != old.frame || dark != old.dark;
}
