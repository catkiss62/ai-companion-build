import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/presentation/whale_motion.dart';

/// A small, self-contained star field; animation repaints only this button.
class MemoryGalaxyButton extends StatefulWidget {
  const MemoryGalaxyButton({
    super.key,
    required this.onPressed,
    this.opening = false,
  });

  final VoidCallback? onPressed;
  final bool opening;

  @override
  State<MemoryGalaxyButton> createState() => _MemoryGalaxyButtonState();
}

class _MemoryGalaxyButtonState extends State<MemoryGalaxyButton>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _motion = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 48),
  );
  late final _GalaxyButtonPainter _painter = _GalaxyButtonPainter(_motion);
  bool _tickerEnabled = false;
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
    // Accessible navigation alone does not request reduced motion. Use the
    // same system, route and preference gates as the camera illustration.
    _syncMotion();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _resumed = state == AppLifecycleState.resumed;
    _syncMotion();
  }

  void _syncMotion() {
    if (_tickerEnabled && _resumed) {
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
              child: RepaintBoundary(
                child: CustomPaint(painter: _NebulaPainter()),
              ),
            ),
            Positioned.fill(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _painter,
                  willChange: _motion.isAnimating,
                ),
              ),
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
                    padding: const EdgeInsets.symmetric(
                      horizontal: 21,
                      vertical: 20,
                    ),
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
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(
                                  fontSize: 18,
                                  color: const Color(0xFFF9F5FF),
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: 1.6,
                                  shadows: const [
                                    Shadow(
                                      color: Color(0x99201845),
                                      blurRadius: 8,
                                    ),
                                  ],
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

void _centerGalaxy(Canvas canvas, Size size) {
  canvas.translate(size.width * .765, size.height * .48);
  canvas.rotate(-.34);
}

double _span(Size size) => math.min(size.width * .25, size.height * 1.06);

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
      paint.shader = RadialGradient(
        colors: [shade, shade.withAlpha(0)],
      ).createShader(area);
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
    _centerGalaxy(canvas, size);
    final span = _span(size);
    halo(Offset.zero, span, const Color(0x59799FFF));
    canvas.save();
    canvas.scale(1.0, .29);
    halo(Offset.zero, span * 1.42, const Color(0x81FFBADE));
    // A diffuse, uneven band of light underneath the orbit lines.
    for (int i = 0; i < 16; i++) {
      final p = (i / 15 - .5);
      halo(
        Offset(p * span * 2.15, math.sin(i * .9) * span * .16),
        span * (.28 + .16 * math.cos(i * 2.4)),
        i.isEven ? const Color(0x2bffdbf2) : const Color(0x327bcdff),
      );
    }
    for (int i = 0; i < 220; i++) {
      final point = Offset(
        (random.nextDouble() - .5) * span * 2.25,
        (random.nextDouble() - .5) * span * 1.14,
      );
      final weight = math.max(0.0, 1.0 - point.distance / (span * 1.13));
      paint.color = Color.fromARGB((weight * 102).round(), 255, 234, 240);
      canvas.drawOval(
        Rect.fromCenter(center: point, width: .9, height: 2.3),
        paint,
      );
    }
    canvas.restore();
    for (int i = 0; i < 4; i++) {
      final r = span * (.35 + i * .25);
      final orbit = Rect.fromCenter(
        center: Offset.zero,
        width: 2 * r,
        height: r * .53,
      );
      final pathPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = .78
        ..shader = const LinearGradient(
          colors: [Color(0x25EDE6FF), Color(0xA9FFF3EE), Color(0x30D6D8FF)],
        ).createShader(orbit);
      canvas.drawOval(orbit, pathPaint);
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

  static final List<_ButtonStar> _stars = List.generate(29, (index) {
    return _ButtonStar(
      x: ((index * 137 + 41) % 997) / 997,
      y: ((index * 83 + 29) % 101) / 101,
      radius: index % 4 == 0 ? 1.6 : 0.68 + (index % 3) * 0.22,
      phase: index * 2.399963,
    );
  });

  // The bright core travels with the orbital dust. Reuse this little
  // four-point shape instead of allocating a path for every star and frame.
  static final _spark = Path()
    ..moveTo(0, -1)
    ..quadraticBezierTo(.09, -.12, .75, 0)
    ..quadraticBezierTo(.09, .12, 0, 1)
    ..quadraticBezierTo(-.09, .12, -.75, 0)
    ..quadraticBezierTo(-.09, -.12, 0, -1)
    ..close();
  final _halo = Paint()
    ..shader = const RadialGradient(
      colors: [Color(0xbfffe7fa), Color(0x39c7d4ff), Color(0x00e3e7ff)],
      stops: [0, .42, 1],
    ).createShader(const Rect.fromLTWH(-8, -8, 16, 16));

  void _orbit(Canvas canvas, Size size) {
    canvas.save();
    _centerGalaxy(canvas, size);
    final span = _span(size);
    final phase = motion.value * 2 * math.pi;
    final dust = Paint();
    for (int i = 0; i < 42; i++) {
      final angle = phase * (2 + i % 2) + 2.399963 * i;
      final r = span * (.23 + ((i * 81) % 71) / 87);
      final y =
          r * .265 * math.sin(angle) + 2.8 * math.cos(i * 1.2 + phase * 3);
      final shine = .5 + .5 * math.cos(i * 1.38 + phase * 11);
      dust.color = const Color(0xfffff6ef).withValues(alpha: .12 + .76 * shine);
      canvas.drawCircle(Offset(r * math.cos(angle), y), .39 + .5 * shine, dust);
    }
    final trail = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    for (int i = 0; i < 4; i++) {
      final r = span * (.35 + i * .25);
      final angle = .8 + i * 2.35 + phase * (5 - i);
      final depth = .5 + .5 * math.sin(angle);
      final center = Offset(r * math.cos(angle), r * .265 * math.sin(angle));
      final orbit = Rect.fromCenter(
        center: Offset.zero,
        width: 2 * r,
        height: r * .53,
      );
      for (int j = 0; j < 4; j++) {
        trail
          ..strokeWidth = 1.55 - .18 * j
          ..color = const Color(
            0xfff9e5ff,
          ).withValues(alpha: (.8 - .2 * j) * (.6 + .4 * depth));
        canvas.drawArc(orbit, angle - (j + 1) * .071, .074, false, trail);
      }
      canvas.save();
      canvas.translate(center.dx, center.dy);
      final factor = .85 + .4 * depth;
      canvas.rotate(.34);
      canvas.scale(factor);
      if (i.isOdd) {
        canvas.save();
        canvas.scale(4.9 + 1.4 * math.sin(phase * 9 + i));
        canvas.drawPath(_spark, dust..color = const Color(0xeaffe9ef));
        canvas.restore();
      }
      canvas.drawCircle(Offset.zero, 8, _halo);
      canvas.drawCircle(
        Offset.zero,
        i.isOdd ? 2.05 : 1.5,
        dust
          ..color = i.isEven
              ? const Color(0xffe6f8ff)
              : const Color(0xffffe9d9),
      );
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    _orbit(canvas, size);
    final t = motion.value * 2;
    final starPaint = Paint();
    for (final star in _stars) {
      final x =
          (star.x * .9 + .05) * size.width +
          math.cos(t * math.pi * 2 + star.phase) * 3.2;
      final y =
          (star.y * 0.86 + 0.07) * size.height +
          math.sin(t * math.pi * 2 + star.phase) * 1.8;
      if (x < 154 && (y - size.height * .5).abs() < 17) continue;
      // Long, offset fades with a short dark period, never a whole
      // field blinking in sync. Integer frequencies loop seamlessly.
      final pulse = math.sin(
        t * math.pi * (9 + (star.phase.round() % 6)) + star.phase,
      );
      final value = ((pulse + .58) / 1.58).clamp(0.0, 1.0);
      final shimmer = value * value * (3 - 2 * value);
      if (shimmer < .01) continue;
      final center = Offset(x, y);
      starPaint.color = const Color(
        0xfff8f1ff,
      ).withValues(alpha: .96 * shimmer);
      canvas.drawCircle(center, star.radius * (.65 + .35 * shimmer), starPaint);
      if (star.radius > 1.4) {
        canvas.save();
        canvas.translate(x, y);
        canvas.scale(shimmer);
        canvas.drawCircle(Offset.zero, 8, _halo);
        canvas.scale(4.6);
        canvas.drawPath(_spark, starPaint);
        canvas.restore();
      }
    }
  }

  @override
  bool shouldRepaint(_GalaxyButtonPainter oldDelegate) =>
      oldDelegate.motion != motion;
}

class _ButtonStar {
  const _ButtonStar({
    required this.x,
    required this.y,
    required this.radius,
    required this.phase,
  });

  final double x;
  final double y;
  final double radius;
  final double phase;
}
