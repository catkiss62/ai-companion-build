import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/presentation/whale_motion.dart';

/// The text is painted separately so that the day count remains legible when
/// the font, number of digits or panel width changes.
class RelationshipHorizon extends StatelessWidget {
  const RelationshipHorizon({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    const corners = BorderRadius.all(Radius.circular(18));
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: Border.all(color: const Color(0x38e4d4ff)),
        borderRadius: corners,
      ),
      child: ClipRRect(
        borderRadius: corners,
        child: Stack(
          children: [
            const Positioned.fill(
              child: RepaintBoundary(
                child: CustomPaint(painter: _HorizonPainter()),
              ),
            ),
            const Positioned.fill(
              child: IgnorePointer(child: _ReflectedStars()),
            ),
            SizedBox(width: double.infinity, child: child),
          ],
        ),
      ),
    );
  }
}

class _HorizonPainter extends CustomPainter {
  const _HorizonPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final sky = Offset.zero & size;
    final paint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xff503968), Color(0xff35264c), Color(0xff514283)],
      ).createShader(sky);
    canvas.drawRect(sky, paint);
    paint.shader = const RadialGradient(
      center: Alignment(.65, .1),
      radius: 1.2,
      colors: [Color(0x887b64ba), Color(0x008365c2)],
    ).createShader(sky);
    canvas.drawRect(sky, paint);
    paint.shader = null;

    final w = size.width, h = size.height;
    void wave(double y, double rise, double crest, int color, int light) {
      final horizon = Path()
        ..moveTo(0, h * y)
        ..cubicTo(w * .42, h * (y + .16), w * .54, h * rise, w * .75, h * crest)
        ..quadraticBezierTo(w * .91, h * (crest + .1), w, h * (crest - .09));
      canvas.drawPath(
        horizon,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = .85
          ..color = Color(light),
      );
      horizon.lineTo(w, h + 1);
      horizon.lineTo(0, h + 1);
      horizon.close();
      canvas.drawPath(
        horizon,
        Paint()
          ..shader = LinearGradient(
            colors: [const Color(0x00463665), Color(color)],
            stops: const [.24, .91],
          ).createShader(sky),
      );
    }

    wave(.76, .42, .64, 0x887b60aa, 0x1ac5aefa);
    wave(.88, .46, .69, 0xdd8168b2, 0x49bba5ff);

    // Draw in a local coordinate system to preserve the silhouette.
    final scale = math.min(w / 325, h / 85);
    canvas.save();
    canvas.translate(.79 * w, .51 * h);
    canvas.scale(scale);
    canvas.rotate(-.27);
    final tail = Path()
      ..moveTo(-6, 21)
      ..cubicTo(-10, -3, -34, 10, -41, -18)
      ..cubicTo(-28, -12, -11, -24, 0, -3)
      ..cubicTo(9, -23, 25, -13, 39, -23)
      ..cubicTo(35, 3, 9, -2, 10, 22)
      ..quadraticBezierTo(2, 20, -6, 21)
      ..close();
    paint.shader = const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [Color(0xfff7e1ff), Color(0xffccb6ee), Color(0xffa685d8)],
    ).createShader(tail.getBounds());
    canvas.drawPath(tail, paint);
    paint.shader = null;
    canvas.clipPath(tail);
    final flukes = Path()
      ..moveTo(-41, -18)
      ..cubicTo(-27, 0, -16, -11, 1, 12)
      ..cubicTo(9, -9, 32, -4, 39, -23)
      ..lineTo(43, 23)
      ..lineTo(-41, 23)
      ..close();
    canvas.drawPath(flukes, paint..color = const Color(0x688263c3));
    for (final dot in const [
      Offset(-22, -9),
      Offset(-17, -8),
      Offset(18, -11),
    ]) {
      canvas.drawCircle(dot, 1.25, paint..color = const Color(0x99a186cf));
    }
    canvas.restore();
    wave(.96, .59, .696, 0xec8169b4, 0xa8eedfff);
    wave(.90, .77, .827, 0xcf9680c9, 0x65cba8ff);
    wave(1.04, .84, .95, 0x9963519d, 0x53eadcff);
  }

  @override
  bool shouldRepaint(_HorizonPainter oldDelegate) => false;
}

class _ReflectedStars extends StatefulWidget {
  const _ReflectedStars();
  @override
  State<_ReflectedStars> createState() => _ReflectedStarsState();
}

class _ReflectedStarsState extends State<_ReflectedStars>
    with SingleTickerProviderStateMixin {
  late final _clock = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 7),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!WhaleMotion.enabled(context)) {
      _clock.stop();
    } else if (!_clock.isAnimating) {
      _clock.repeat();
    }
  }

  @override
  void dispose() {
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      RepaintBoundary(child: CustomPaint(painter: _StarsPainter(_clock)));
}

class _StarsPainter extends CustomPainter {
  _StarsPainter(this.phase) : super(repaint: phase);
  final Animation<double> phase;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint();
    const points = [
      (.605, .27, 4.8),
      (.917, .245, 6.5),
      (.685, .17, 1.3),
      (.955, .5, 1.4),
      (.55, .53, 1.0),
      (.77, .09, .85),
      (.636, .48, .85),
      (.877, .54, 1.0),
    ];
    for (var i = 0; i < points.length; i++) {
      final (x, y, radius) = points[i];
      final sparkle = .5 + .5 * math.cos((phase.value + .38 * i) * math.pi * 2);
      final center = Offset(size.width * x, size.height * y);
      final r = radius * (.84 + .16 * sparkle);
      paint.color = const Color(
        0xffffebd9,
      ).withValues(alpha: .46 + .54 * sparkle);
      if (radius < 2) {
        canvas.drawCircle(center, r, paint);
      } else {
        final star = Path()
          ..moveTo(0, -r)
          ..quadraticBezierTo(.16 * r, -.15 * r, r * .78, 0)
          ..quadraticBezierTo(.16 * r, .15 * r, 0, r)
          ..quadraticBezierTo(-.16 * r, .15 * r, -r * .78, 0)
          ..quadraticBezierTo(-.16 * r, -.15 * r, 0, -r);
        canvas.drawPath(star.shift(center), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_StarsPainter oldDelegate) => phase != oldDelegate.phase;
}
