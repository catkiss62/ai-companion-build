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
            const Positioned.fill(child: IgnorePointer(child: _Tide())),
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
        colors: [Color(0xff393068), Color(0xff30285c), Color(0xff49387e)],
      ).createShader(sky);
    canvas.drawRect(sky, paint);
    paint.shader = const RadialGradient(
      center: Alignment(.65, .1),
      radius: 1.2,
      colors: [Color(0x92706ad0), Color(0x006865c2)],
    ).createShader(sky);
    canvas.drawRect(sky, paint);
    paint.shader = null;
    // Keep the subtle, static atmospheric texture off the repainting tide.
    final random = math.Random(279);
    for (var i = 0; i < 55; i++) {
      final x = size.width * (.48 + .52 * random.nextDouble());
      final y = size.height * (.05 + .64 * random.nextDouble());
      paint.color = Color.fromARGB(45 + random.nextInt(56), 217, 216, 255);
      canvas.drawCircle(Offset(x, y), .2 + .34 * random.nextDouble(), paint);
    }
  }

  @override
  bool shouldRepaint(_HorizonPainter oldDelegate) => false;
}

class _Tide extends StatefulWidget {
  const _Tide();
  @override
  State<_Tide> createState() => _TideState();
}

class _TideState extends State<_Tide> with SingleTickerProviderStateMixin {
  late final _clock = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 36),
  );

  late final _painter = _TidePainter(_clock);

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
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(painter: _painter, willChange: _clock.isAnimating),
  );
}

class _TidePainter extends CustomPainter {
  _TidePainter(this.phase) : super(repaint: phase);
  final Animation<double> phase;

  // Reuse the tide clock. Keep the stars above the crests and away from
  // the day count. Only a few peak together over the 36-second loop.
  static final _spark = Path()
    ..moveTo(0, -1)
    ..quadraticBezierTo(.16, -.15, .78, 0)
    ..quadraticBezierTo(.16, .15, 0, 1)
    ..quadraticBezierTo(-.16, .15, -.78, 0)
    ..quadraticBezierTo(-.16, -.15, 0, -1);
  final _aura = Paint()
    ..shader = const RadialGradient(
      colors: [Color(0x93fffaff), Color(0x3eabcaff), Color(0x00aaaaff)],
      stops: [0, .37, 1],
    ).createShader(const Rect.fromLTRB(-2.1, -2.1, 2.1, 2.1));

  static const _waves = [
    (.76, .42, .64, 0x88705eb4, 0x1ac5aefa),
    (.88, .46, .69, 0xdd7667be, 0x49bba5ff),
    (.96, .59, .696, 0xff786cbe, 0xa8eedfff),
    (.90, .77, .827, 0xcf9082d1, 0x65cba8ff),
    (1.04, .84, .95, 0x995852a5, 0x53eadcff),
  ];
  Size? _paintSize;
  final _water = <Paint>[];
  final _rims = <Paint>[];
  final _tail = Paint()
    ..shader = const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [Color(0xffffedfa), Color(0xffd1bef1), Color(0xffa685d8)],
    ).createShader(const Rect.fromLTRB(-41, -24, 39, 22));

  void _prepare(Size size) {
    if (_paintSize == size) return;
    _paintSize = size;
    _water.clear();
    _rims.clear();
    for (var i = 0; i < _waves.length; i++) {
      final layer = _waves[i];
      _rims.add(
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = .85
          ..shader = LinearGradient(
            colors: [Color(layer.$5).withAlpha(0), Color(layer.$5)],
            stops: const [.27, .66],
          ).createShader(Offset.zero & size),
      );
      _water.add(
        Paint()
          ..shader = LinearGradient(
            colors: [const Color(0x00463665), Color(layer.$4)],
            // The near crest masks the submerged part of the tail.
            stops: [.24, i == 2 ? .68 : .91],
          ).createShader(Offset.zero & size),
      );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    _prepare(size);
    final paint = Paint();
    final w = size.width, h = size.height;
    // Integer harmonics make every layer loop without a discontinuity.
    final t = phase.value * math.pi * 2;
    final scale = math.min(w / 325, h / 85);
    void wave(int i) {
      final (y, rise, high, _, _) = _waves[i];
      final a = (4 + i) * t + 1.9 * i;
      final drift = .057 * math.cos(a);
      final lift = scale * (3.1 + .29 * i);
      final line = Path()
        ..moveTo(0, h * y + math.sin(a) * lift)
        ..cubicTo(
          w * (.42 + drift),
          h * (y + .16) + math.sin(a - .7) * lift,
          w * (.54 + drift),
          h * rise + math.sin(a - 1.7) * lift,
          w * (.75 + drift * .4),
          h * high + math.sin(a - 2.8) * lift,
        )
        ..quadraticBezierTo(
          w * (.91 - drift),
          h * (high + .1) + math.sin(a - 3.9) * lift,
          w,
          h * (high - .09) + math.sin(a - 4.5) * lift,
        );
      canvas.drawPath(line, _rims[i]);
      line.lineTo(w, h + 1);
      line.lineTo(0, h + 1);
      line.close();
      canvas.drawPath(line, _water[i]);
    }

    wave(0);
    wave(1);
    // The pivot stays in the water; the tips follow the trunk with a delay.
    final sway = 5 * t;
    final left = 2.7 * math.sin(sway - .78);
    final right = 2.3 * math.sin(sway - 1.32);
    canvas.save();
    canvas.translate(
      .8 * w + 1.6 * scale * math.sin(sway - .6),
      .72 * h + 2.75 * scale * math.sin(6 * t - .45),
    );
    canvas.scale(scale);
    canvas.rotate(-.23 + .205 * math.sin(sway));
    canvas.translate(-2, -19);
    final tail = Path()
      ..moveTo(-6, 25)
      ..cubicTo(-10, -3, -34, 10, -41, -18 + left)
      ..cubicTo(-28, -12 + left, -11, -24, 0, -3)
      ..cubicTo(9, -23, 25, -13 + right, 39, -23 + right)
      ..cubicTo(35, 3, 9, -2, 10, 25)
      ..close();
    canvas.drawPath(tail, _tail);
    canvas.clipPath(tail);
    final flukes = Path()
      ..moveTo(-41, -18 + left)
      ..cubicTo(-27, 0, -16, -11, 1, 12)
      ..cubicTo(9, -9, 32, -4, 39, -23 + right)
      ..lineTo(43, 26)
      ..lineTo(-41, 26)
      ..close();
    canvas.drawPath(flukes, paint..color = const Color(0x688263c3));
    canvas.drawPath(
      tail,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..color = const Color(0x85fff3ff),
    );
    for (final dot in const [
      Offset(-22, -9),
      Offset(-17, -8),
      Offset(18, -11),
    ]) {
      canvas.drawCircle(dot, 1.25, paint..color = const Color(0x99a186cf));
    }
    canvas.restore();
    wave(2);
    wave(3);
    wave(4);
    // Small, broken highlights move across the foreground water.
    const glints = [
      (.75, .76, 5.5),
      (.835, .78, 3.0),
      (.80, .82, 6.5),
      (.73, .87, 2.7),
      (.9, .87, 4.0),
      (.775, .92, 8.0),
      (.665, .79, 1.8),
    ];
    for (var i = 0; i < glints.length; i++) {
      final (x, y, length) = glints[i];
      final a = (6 + i % 3) * t + 2.1 * i;
      final bright = .5 + .5 * math.sin(a);
      final at = Offset(
        w * x + scale * 5.6 * math.sin(a),
        h * y + scale * 2.3 * math.cos(a),
      );
      paint.color = const Color(
        0xffffdcf2,
      ).withValues(alpha: .13 + .5 * bright);
      canvas.drawOval(
        Rect.fromCenter(
          center: at,
          width: scale * length * (.6 + .6 * bright),
          height: scale * 1.2,
        ),
        paint,
      );
    }
    const points = [
      (.605, .27, 4.8),
      (.94, .29, 6.5),
      (.685, .17, 1.3),
      (.955, .5, 1.4),
      (.55, .53, 1.0),
      (.77, .09, .85),
      (.61, .46, .85),
      (.877, .54, 1.0),
      (.518, .205, 1.2),
      (.646, .376, .95),
      (.721, .29, 2.45),
      (.903, .157, .92),
      (.574, .115, .84),
      (.805, .214, .7),
    ];
    for (var i = 0; i < points.length; i++) {
      final (x, y, radius) = points[i];
      final rise = .5 + .5 * math.cos((7 + i % 5) * t + 2.4 * i);
      final sparkle = rise * rise;
      final center = Offset(w * x, h * y);
      final r = radius * (.58 + .47 * sparkle);
      paint.color =
          (i.isEven ? const Color(0xfffff1df) : const Color(0xffe6efff))
              .withValues(
                alpha:
                    (radius > 3 ? .26 : .06) +
                    (radius > 3 ? .74 : .9) * sparkle,
              );
      if (radius < 2) {
        canvas.drawCircle(center, r, paint);
      } else {
        canvas.save();
        canvas.translate(center.dx, center.dy);
        canvas.scale(r);
        canvas.drawCircle(
          Offset.zero,
          2.1,
          _aura..color = Colors.white.withValues(alpha: sparkle),
        );
        canvas.drawPath(_spark, paint);
        canvas.restore();
      }
    }
  }

  @override
  bool shouldRepaint(_TidePainter oldDelegate) => phase != oldDelegate.phase;
}
