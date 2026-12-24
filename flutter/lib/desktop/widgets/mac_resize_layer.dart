import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// A single still owned by this remote page. It outlives decoder and texture
/// replacements, including multiple sizes during the same AppKit transition.
class MacResizeLayer extends StatefulWidget {
  const MacResizeLayer({
    super.key,
    required this.target,
    required this.capture,
    required this.label,
    this.selection,
  });

  final ValueListenable<Size?> target;
  final Future<ui.Image?> Function() capture;
  final String label;
  final int? selection;

  @override
  State<MacResizeLayer> createState() => _MacResizeLayerState();
}

class _MacResizeLayerState extends State<MacResizeLayer>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _zoom, _glow;
  ui.Image? _still;
  Size? _target;
  bool _reduced = false;
  bool _loading = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    // Switching tabs can dispose this layer before the first resize.
    _zoom = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 360),
      reverseDuration: const Duration(milliseconds: 480),
    );
    _glow = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 3400),
    );
    WidgetsBinding.instance.addObserver(this);
    widget.target.addListener(_changed);
  }

  @override
  void didUpdateWidget(MacResizeLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.target != widget.target ||
        oldWidget.selection != widget.selection) {
      oldWidget.target.removeListener(_changed);
      _release();
      widget.target.addListener(_changed);
      _sync();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Flutter 3.24 compatibility.
    // ignore: deprecated_member_use
    _reduced = !TickerMode.of(context) ||
        MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.accessibleNavigationOf(context);
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden &&
        widget.target.value == null &&
        _target != null) {
      setState(_release);
    }
  }

  void _changed() {
    if (mounted) setState(_sync);
  }

  void _sync() {
    final target = widget.target.value;
    final immediate = _reduced || !WidgetsBinding.instance.framesEnabled;
    if (target != null) {
      final first = _target == null;
      _target = target;
      if (first) _capture(++_generation);
      if (_loading) return;
      if (immediate) {
        _glow.stop();
        _zoom.value = 1;
      } else {
        if (!_glow.isAnimating) _glow.repeat();
        if (!_zoom.isCompleted && _zoom.status != AnimationStatus.forward) {
          _zoom.forward();
        }
      }
    } else if (_target != null) {
      if (immediate || _loading || _zoom.value == 0) {
        _release();
      } else if (_zoom.status != AnimationStatus.reverse) {
        _zoom.reverse().then((_) {
          if (mounted && widget.target.value == null) setState(_release);
        });
      }
    }
  }

  Future<void> _capture(int generation) async {
    _loading = true;
    ui.Image? result;
    try {
      result = await widget.capture();
    } catch (error) {
      debugPrint('Remote display preview unavailable: ${error.runtimeType}');
    }
    if (!mounted || generation != _generation || widget.target.value == null) {
      result?.dispose();
      return;
    }
    setState(() {
      _loading = false;
      _still = result;
      _sync();
    });
  }

  void _release() {
    _generation++;
    _glow.stop();
    _zoom.value = 0;
    _target = null;
    _loading = false;
    _still?.dispose();
    _still = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.target.removeListener(_changed);
    _still?.dispose();
    _glow.dispose();
    _zoom.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = _target;
    if (size == null) return const SizedBox.shrink();
    final still = _still;
    final status = _SizeLabel(target: size, label: widget.label);
    if (still == null) {
      // Platform readback can take a few frames. A failed readback should
      // never replace the live picture with a synthetic black screen.
      return IgnorePointer(
        child: ClipRect(
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(sigmaX: 7, sigmaY: 7),
            child: ColoredBox(
              color:
                  _loading ? const Color(0x2011162b) : const Color(0x8011162b),
              child: _loading ? const SizedBox.expand() : Center(child: status),
            ),
          ),
        ),
      );
    }
    return AbsorbPointer(
      child: AnimatedBuilder(
        animation: _zoom,
        child: RepaintBoundary(
          child: ClipRect(
            child: ImageFiltered(
              imageFilter: ui.ImageFilter.blur(
                  sigmaX: 34, sigmaY: 34, tileMode: TileMode.clamp),
              child: RawImage(
                  image: still,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.low),
            ),
          ),
        ),
        builder: (context, backdrop) {
          final t = Curves.easeInOutCubic.transform(_zoom.value);
          final exiting = widget.target.value == null;
          // The snapshot must occlude the live decoder throughout setup.
          // Reveal the new stream only during the final zoom back to full size.
          final opacity = exiting
              ? Curves.easeInOut.transform((_zoom.value / .66).clamp(0.0, 1.0))
              : 1.0;
          // Old and new desktops may have very different aspect ratios.
          // Dissolve sharp pixels into their blurred backdrop before the
          // reveal to prevent double text and cursors.
          final detail = exiting
              ? Curves.easeInOut
                  .transform(((_zoom.value - .32) / .60).clamp(0.0, 1.0))
              : 1.0;
          return Opacity(
            opacity: opacity,
            child: ClipRect(
                child: Stack(fit: StackFit.expand, children: [
              const ColoredBox(color: Color(0xff111322)),
              if (backdrop != null) backdrop,
              const ColoredBox(color: Color(0xa00c0f1c)),
              Opacity(
                  opacity: detail,
                  child: Center(
                    child: FractionallySizedBox(
                      widthFactor: 1 - t * .14,
                      heightFactor: 1 - t * .14,
                      child: Center(
                        child: AspectRatio(
                          aspectRatio: still.width / still.height,
                          child: Stack(fit: StackFit.expand, children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(20 * t),
                              child: Stack(fit: StackFit.expand, children: [
                                RawImage(
                                    image: still,
                                    fit: BoxFit.fill,
                                    filterQuality: FilterQuality.medium),
                                Opacity(
                                    opacity: t,
                                    child: const DecoratedBox(
                                      decoration: BoxDecoration(
                                          gradient: RadialGradient(
                                        radius: .85,
                                        colors: [
                                          Color(0x9b11162b),
                                          Color(0x5c151832),
                                          Color(0x34232c4b)
                                        ],
                                      )),
                                    )),
                              ]),
                            ),
                            RepaintBoundary(
                                child:
                                    CustomPaint(painter: _LightEdge(_glow, t))),
                          ]),
                        ),
                      ),
                    ),
                  )),
              if (!size.isEmpty)
                Center(child: Opacity(opacity: t, child: status)),
            ])),
          );
        },
      ),
    );
  }
}

class _SizeLabel extends StatelessWidget {
  final Size target;
  final String label;
  const _SizeLabel({required this.target, required this.label});

  @override
  Widget build(BuildContext context) {
    const shadow = [
      Shadow(color: Color(0xc2000717), offset: Offset(0, 2), blurRadius: 12)
    ];
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        if (!target.isEmpty)
          Text('${target.width.round()} × ${target.height.round()}',
              style: Theme.of(context).textTheme.titleLarge!.copyWith(
                  decoration: TextDecoration.none,
                  color: Colors.white,
                  fontSize: 33,
                  fontWeight: FontWeight.w600,
                  shadows: shadow,
                  fontFeatures: const [FontFeature.tabularFigures()])),
        const SizedBox(height: 3),
        Text(label,
            style: Theme.of(context).textTheme.bodyMedium!.copyWith(
                decoration: TextDecoration.none,
                color: const Color(0xfff2f5fe),
                fontSize: 13,
                fontWeight: FontWeight.w500,
                shadows: shadow)),
      ]),
    );
  }
}

/// Paint the moving highlight along the exact clip of the old desktop.
class _LightEdge extends CustomPainter {
  final Animation<double> motion;
  final double intensity;
  _LightEdge(this.motion, this.intensity) : super(repaint: motion);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || intensity == 0) return;
    final rect = Offset.zero & size;
    final frame =
        RRect.fromRectAndRadius(rect, Radius.circular(20 * intensity));
    final phase = motion.value * 2 * math.pi;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..shader = SweepGradient(
        colors: const [
          Color(0xffb590ff),
          Color(0xffdfc4ff),
          Color(0xff8bd8ff),
          Color(0x856484da),
          Color(0xffaa82ed),
          Color(0xffb590ff)
        ],
        stops: const [0, .11, .2, .42, .69, 1],
        transform: GradientRotation(phase),
      ).createShader(rect);
    for (final (width, blur, alpha) in const [
      (22.0, 25.0, .56),
      (7.0, 9.0, .60),
      (1.6, 0.0, .95)
    ]) {
      paint
        ..color = Color.fromRGBO(255, 255, 255, alpha * intensity)
        ..strokeWidth = width
        ..maskFilter =
            blur == 0 ? null : MaskFilter.blur(BlurStyle.normal, blur);
      canvas.drawRRect(frame, paint);
    }
  }

  @override
  bool shouldRepaint(_LightEdge old) =>
      intensity != old.intensity || motion != old.motion;
}
