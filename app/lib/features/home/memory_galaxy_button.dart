import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/presentation/whale_motion.dart';

/// A small, self-contained star field; animation repaints only this button.
class MemoryGalaxyButton extends StatefulWidget {
  const MemoryGalaxyButton({super.key, required this.onPressed, this.opening = false});

  final VoidCallback? onPressed;
  final bool opening;

  @override
  State<MemoryGalaxyButton> createState() => _MemoryGalaxyButtonState();
}

class _MemoryGalaxyButtonState extends State<MemoryGalaxyButton>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _motion = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 36),
  );
  late final _GalaxyButtonPainter _painter = _GalaxyButtonPainter(_motion);
  bool _tickerEnabled = false;
  bool _reduceMotion = true;
  bool _resumed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _resumed =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerEnabled = WhaleMotion.enabled(context);
    final media = MediaQuery.maybeOf(context);
    _reduceMotion = (media?.disableAnimations ?? false) || (media?.accessibleNavigation ?? false);
    _syncMotion();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _resumed = state == AppLifecycleState.resumed;
    _syncMotion();
  }

  void _syncMotion() {
    if (_tickerEnabled && _resumed && !_reduceMotion) {
      if (!_motion.isAnimating) _motion.repeat();
    } else {
      _motion.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const radius = BorderRadius.all(Radius.circular(19));
    return Semantics(
      button: true,
      enabled: widget.onPressed != null,
      child: ClipRRect(
        borderRadius: radius,
        child: Stack(
          children: [
            const Positioned.fill(
              child: RepaintBoundary(child: CustomPaint(painter: _NebulaPainter())),
            ),
            Positioned.fill(
              child: RepaintBoundary(child: CustomPaint(painter: _painter)),
            ),
            Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: widget.onPressed,
                borderRadius: radius,
                splashColor: const Color(0x339CD9FF),
                highlightColor: const Color(0x1FFFFFFF),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 94),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 21, vertical: 20),
                    child: Row(
                      children: [
                        if (widget.opening)
                          const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Color(0xFFF6EFFF),
                            ),
                          )
                        else
                          const Icon(
                            Icons.auto_awesome_rounded,
                            size: 22,
                            color: Color(0xFFE6DCFF),
                          ),
                        const SizedBox(width: 10),
                        Flexible(
                          child: Text(
                            '记忆星谷',
                            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                              fontSize: 18,
                              color: const Color(0xFFF9F5FF),
                              fontWeight: FontWeight.w600,
                              letterSpacing: 1.6,
                              shadows: const [Shadow(color: Color(0x99201845), blurRadius: 8)],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// This layer never ticks. Keep the dust, orbits and soft light off the animation path.
class _NebulaPainter extends CustomPainter {
  const _NebulaPainter();

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final w = size.width, h = size.height;
    final rect = Offset.zero & size;
    final paint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF302861), Color(0xFF553A88), Color(0xFF312961)],
      ).createShader(rect);
    canvas.drawRect(rect, paint);

    void halo(Offset center, double radius, Color shade) {
      final area = Rect.fromCircle(center: center, radius: radius);
      paint.shader = RadialGradient(colors: [shade, shade.withAlpha(0)]).createShader(area);
      canvas.drawRect(area, paint);
      paint.shader = null;
    }

    halo(Offset(w * .48, h), h * 1.4, const Color(0x446666E7));
    final random = math.Random(9721);
    for (int i = 0; i < 115; i++) {
      final point = Offset(random.nextDouble() * w, random.nextDouble() * h);
      if (point.dx < 150 && (point.dy - h * .5).abs() < 16) continue;
      paint.color = Color.fromARGB(52 + random.nextInt(100), 214, 201, 255);
      canvas.drawCircle(point, .25 + random.nextDouble() * .48, paint);
    }
    canvas.save();
    canvas.translate(w * .765, h * .48);
    canvas.rotate(-.34);
    final span = math.min(w * .25, h * 1.06);
    halo(Offset.zero, span, const Color(0x59799FFF));
    canvas.save();
    canvas.scale(1.0, .29);
    halo(Offset.zero, span * 1.42, const Color(0x81FFBADE));
    for (int i = 0; i < 220; i++) {
      final point = Offset(
        (random.nextDouble() - .5) * span * 2.25,
        (random.nextDouble() - .5) * span * 1.14,
      );
      final weight = math.max(0.0, 1.0 - point.distance / (span * 1.13));
      paint.color = Color.fromARGB((weight * 102).round(), 255, 234, 240);
      canvas.drawOval(Rect.fromCenter(center: point, width: .9, height: 2.3), paint);
    }
    canvas.restore();
    for (int i = 0; i < 4; i++) {
      final r = span * (.35 + i * .25);
      final orbit = Rect.fromCenter(center: Offset.zero, width: 2 * r, height: r * .53);
      final pathPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = .78
        ..shader = const LinearGradient(
          colors: [Color(0x25EDE6FF), Color(0xA9FFF3EE), Color(0x30D6D8FF)],
        ).createShader(orbit);
      canvas.drawOval(orbit, pathPaint);
      final angle = i * 2.35 + .8;
      final planet = Offset(r * math.cos(angle), r * .265 * math.sin(angle));
      halo(planet, 6, const Color(0x65EAD2FF));
      canvas.drawCircle(planet, i.isOdd ? 1.65 : 1, paint..color = const Color(0xFFEEE4FF));
    }
    halo(Offset.zero, 22, const Color(0x85FFDBAB));
    halo(Offset.zero, 9, const Color(0xD6FFE6BC));
    canvas.drawCircle(Offset.zero, 3.2, paint..color = const Color(0xFFFFF1D7));
    canvas.restore();
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect.deflate(.5), const Radius.circular(19)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = const Color(0x38DCC7FF),
    );
  }

  @override
  bool shouldRepaint(_NebulaPainter oldDelegate) => false;
}

class _GalaxyButtonPainter extends CustomPainter {
  _GalaxyButtonPainter(this.motion) : super(repaint: motion);

  final Animation<double> motion;

  static final List<_ButtonStar> _stars = List.generate(17, (index) {
    return _ButtonStar(
      x: ((index * 137 + 41) % 997) / 997,
      y: ((index * 83 + 29) % 101) / 101,
      radius: index % 7 == 0 ? 1.5 : 0.65 + (index % 3) * 0.2,
      phase: index * 2.399963,
    );
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final t = motion.value;
    final starPaint = Paint();
    for (final star in _stars) {
      final x = star.x * size.width;
      final y = (star.y * 0.86 + 0.07) * size.height + math.sin(t * math.pi * 2 + star.phase) * 1.8;
      if (x < 154 && (y - size.height * .5).abs() < 17) continue;
      final shimmer = (math.sin(t * math.pi * 12 + star.phase) + 1) / 2;
      starPaint.color = Color.lerp(const Color(0x459FC6FF), const Color(0xCFF5E9FF), shimmer)!;
      canvas.drawCircle(Offset(x, y), star.radius, starPaint);
      if (star.radius > 1.4) {
        starPaint.color = const Color(0x226FCEFF);
        canvas.drawCircle(Offset(x, y), star.radius * 3, starPaint);
        starPaint
          ..strokeWidth = .7
          ..color = Color.fromARGB((180 * shimmer).round(), 255, 244, 254);
        canvas.drawLine(Offset(x - 3, y), Offset(x + 3, y), starPaint);
        canvas.drawLine(Offset(x, y - 4), Offset(x, y + 4), starPaint);
      }
    }
  }

  @override
  bool shouldRepaint(_GalaxyButtonPainter oldDelegate) => oldDelegate.motion != motion;
}

class _ButtonStar {
  const _ButtonStar({required this.x, required this.y, required this.radius, required this.phase});

  final double x;
  final double y;
  final double radius;
  final double phase;
}
