import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'whale_motion.dart';

/// Static scenery and the small animated highlights are isolated so the city
/// and water never repaint on a clock tick. The caller supplies the clip/size.
class TwilightHarbor extends StatefulWidget {
  const TwilightHarbor({super.key, this.island = false, this.animate = true});

  final bool island;
  final bool animate;

  @override
  State<TwilightHarbor> createState() => _TwilightHarborState();
}

class _TwilightHarborState extends State<TwilightHarbor> with SingleTickerProviderStateMixin {
  late final AnimationController clock = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 30),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateClock();
  }

  @override
  void didUpdateWidget(TwilightHarbor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animate != oldWidget.animate) _updateClock();
  }

  void _updateClock() {
    if (!widget.animate || !WhaleMotion.enabled(context)) {
      clock.stop();
    } else if (!clock.isAnimating) {
      clock.repeat();
    }
  }

  @override
  void dispose() {
    clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(child: CustomPaint(isComplex: true, painter: _Landscape(widget.island))),
        if (widget.animate && WhaleMotion.enabled(context))
          RepaintBoundary(child: CustomPaint(painter: _Glints(clock, widget.island))),
      ],
    ),
  );
}

class _Landscape extends CustomPainter {
  const _Landscape(this.island);
  final bool island;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final w = size.width, h = size.height;
    final s = size.shortestSide;
    final shore = h * (island ? .67 : .78);
    final moon = Offset(w * (island ? .786 : .704), h * .284);
    final rnd = math.Random(481);
    final fill = Paint();
    final stroke = Paint()..strokeCap = StrokeCap.round;
    void segment(double x, double y, double endX, double endY, double px, Color color) {
      canvas.drawLine(
        Offset(x, y),
        Offset(endX, endY),
        stroke
          ..strokeWidth = px
          ..color = color,
      );
    }

    void rect(double x, double y, double width, double height, Color c) {
      canvas.drawRect(Rect.fromLTWH(x, y, width, height), fill..color = c);
    }

    const sky = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [
        Color(0xff191939),
        Color(0xff464078),
        Color(0xff9074af),
        Color(0xffdfa3a6),
        Color(0xffffdab0),
      ],
      stops: [0, .45, .74, .89, 1],
    );
    const dusk = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [Color(0xff352f5a), Color(0xff695b91), Color(0xffa183ab)],
    );
    final gradient = Paint()
      ..shader = (island ? dusk : sky).createShader(Rect.fromLTWH(0, 0, w, shore));
    canvas.drawRect(Offset.zero & size, gradient);
    for (int i = 0; i < (island ? 43 : 84); i++) {
      canvas.drawCircle(
        Offset(rnd.nextDouble() * w, rnd.nextDouble() * shore * .78),
        .24 + rnd.nextDouble() * .64,
        fill..color = Color.fromRGBO(252, 238, 255, .22 + rnd.nextDouble() * .6),
      );
    }
    final radius = math.min(island ? s * .09 : s * .057, w * .067);
    final halo = Rect.fromCircle(center: moon, radius: radius * 4.7);
    gradient.shader = const RadialGradient(
      colors: [Color(0x80ffd8bb), Color(0x30f7c6c3), Color(0x00ffc9b1)],
      stops: [0, .45, 1],
    ).createShader(halo);
    canvas.drawOval(halo, gradient);
    canvas.drawCircle(moon, radius, fill..color = const Color(0xfffff0d7));
    for (int i = 0; i < (island ? 6 : 18); i++) {
      final x = w * rnd.nextDouble(), y = shore * (.48 + .31 * rnd.nextDouble());
      final l = w * (.04 + .18 * rnd.nextDouble());
      canvas.drawPath(
        Path()
          ..moveTo(x - l, y + 1.7)
          ..lineTo(x - l * .52, y)
          ..lineTo(x - l * .36, y)
          ..lineTo(x - l * .17, y - 1.2)
          ..lineTo(x + l, y + .8)
          ..close(),
        fill..color = const Color(0x1afbd4da),
      );
    }
    for (int layer = 0; layer < 2; layer++) {
      final ridge = Path()..moveTo(0, shore);
      for (int j = 0; j <= 22; j++) {
        final rise =
            (.8 + .43 * math.cos(j * .27)) * (.08 + (layer == 0 ? .18 : .11) * rnd.nextDouble());
        ridge.lineTo(w * j / 22, shore * (1 - rise));
      }
      canvas.drawPath(
        ridge
          ..lineTo(w, shore)
          ..close(),
        fill
          ..color = island
              ? [const Color(0xff655888), const Color(0xff50446c)][layer]
              : [const Color(0xffa67fa5), const Color(0xff7b6494)][layer],
      );
    }

    if (!island) {
      const facades = [Color(0xff9c7896), Color(0xff695584), Color(0xff403968), Color(0xff292744)];
      const windows = [Color(0xb3ffce99), Color(0x81e6cde2), Color(0x76cbc9ff)];
      for (var layer = 0; layer < facades.length; layer++) {
        double x = -8;
        final color = facades[layer];
        while (x < w) {
          final b = [6, 10, 13, 16][layer] * (.7 + rnd.nextDouble() * 1.8);
          final height = (.075 + rnd.nextDouble() * .119) * (1 - layer * .092) * math.min(450.0, h);
          final y = shore - height * (.76 + .28 * math.sin(x * .029 + .5));
          rect(x, y, b, shore - y, color);
          if (rnd.nextBool()) rect(x + b * .24, y - 3, b * .47, 4, color);
          if (rnd.nextDouble() > .86) rect(x + b * .47, y - 8, .8, 10, color);
          if (layer > 0) {
            for (double j = x + 3; j < x + b - 1; j += 4) {
              for (double k = y + 4; k < shore - 2; k += 5.5) {
                if (rnd.nextDouble() > .78) rect(j, k, 1.5, 1.8, windows[rnd.nextInt(3)]);
              }
            }
          }
          x += b - .2;
        }
        if (layer == 2) {
          final x = w * .243, y = shore - h * .34, b = s * .028;
          canvas.drawPath(
            Path()
              ..moveTo(x - 1.3 * b, shore)
              ..lineTo(x - .71 * b, y + 7)
              ..lineTo(x, y)
              ..lineTo(x + .74 * b, y + 7)
              ..lineTo(x + 1.3 * b, shore)
              ..close(),
            fill..color = const Color(0xff554571),
          );
          canvas.drawPath(
            Path()
              ..moveTo(x - 1.3 * b, shore)
              ..lineTo(x - .71 * b, y + 7)
              ..lineTo(x, y)
              ..lineTo(x, shore)
              ..close(),
            fill..color = const Color(0xff8f729c),
          );
          segment(x, y, x, y - h * .067, 1, const Color(0xffe6b5cc));
          canvas.drawCircle(Offset(x, y - h * .067), 1.3, fill..color = const Color(0xffffbba9));
          for (int j = -3; j <= 3; j++) {
            segment(
              x + j * b * .2,
              y + j.abs() * 2,
              x + j * b * .39,
              shore,
              .8,
              const Color(0x92ffe3c9),
            );
          }
          for (double k = y + 13; k < shore; k += 5) {
            segment(x - b * .58, k, x + b * .6, k, .6, const Color(0xa3ffdfbe));
          }
        }
      }
      for (int j = 0; j < 35; j++) {
        canvas.drawCircle(Offset(j * w / 34, shore - 2), .8, fill..color = const Color(0xffffc0a4));
      }
    }

    final water = Rect.fromLTRB(0, shore, w, h);
    gradient.shader = const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [Color(0xff71608c), Color(0xff453f70), Color(0xff292744)],
    ).createShader(water);
    canvas.drawRect(water, gradient);
    for (var i = 0; i < (island ? 64 : 218); i++) {
      final x = rnd.nextDouble() * w, y = shore + rnd.nextDouble() * water.height;
      rect(
        x,
        y,
        rnd.nextDouble() * 14 + 1,
        .4 + rnd.nextDouble() * .7,
        (x - moon.dx).abs() < w * .08 ? const Color(0x66ffd4be) : const Color(0x31dbbaf5),
      );
    }
    for (int j = 0; j < 24; j++) {
      final r = rnd.nextDouble();
      rect(
        moon.dx + (rnd.nextDouble() - .55) * radius * (.85 + 2.6 * r),
        shore + r * water.height * .96,
        rnd.nextDouble() * radius * .64 + 1,
        .8,
        const Color(0xbfffd4b4),
      );
    }
    if (island) {
      canvas.save();
      canvas.translate(w * .868, shore);
      final scale = math.min(h / 120, w / 338);
      canvas.scale(scale);
      canvas.drawPath(
        Path()
          ..moveTo(-10, 1)
          ..lineTo(-6, -36)
          ..lineTo(5, -36)
          ..lineTo(10, 1)
          ..close(),
        fill..color = const Color(0xffede3f3),
      );
      canvas.drawPath(
        Path()
          ..moveTo(0, 0)
          ..lineTo(1, -36)
          ..lineTo(5, -36)
          ..lineTo(10, 1)
          ..close(),
        fill..color = const Color(0xffbfb0dc),
      );
      rect(-7, -43, 14, 8, const Color(0xff353051));
      rect(-4, -42, 7, 5, const Color(0xffffd795));
      rect(-9, -36, 18, 2, const Color(0xff352e52));
      rect(-2, -27, 2, 4, const Color(0xff5b4a7d));
      canvas.drawPath(
        Path()
          ..moveTo(-10, -43)
          ..lineTo(0, -50)
          ..lineTo(10, -43)
          ..close(),
        fill..color = const Color(0xff282540),
      );
      final edge = w * .14 / scale;
      canvas.drawPath(
        Path()
          ..moveTo(-23, 5)
          ..lineTo(-8, -6)
          ..lineTo(19, -10)
          ..lineTo(edge, -24)
          ..lineTo(edge, 7)
          ..close(),
        fill..color = const Color(0xff2e2849),
      );
      for (int j = 0; j < 17; j++) {
        canvas.drawCircle(
          Offset(rnd.nextDouble() * edge, -rnd.nextDouble() * 9),
          .7,
          fill..color = const Color(0xffffd4ae),
        );
      }
      canvas.restore();
    } else {
      const edge = 22.0;
      final frame = Paint()
        ..color = const Color(0x96fff0ff)
        ..style = PaintingStyle.stroke;
      for (final x in [edge, w - edge]) {
        for (final y in [edge, h - edge]) {
          canvas.drawPath(
            Path()
              ..moveTo(x + (x == edge ? 15 : -15), y)
              ..lineTo(x, y)
              ..lineTo(x, y + (y == edge ? 15 : -15)),
            frame,
          );
        }
      }
      canvas.drawCircle(size.center(Offset.zero), 13, frame..color = const Color(0x6efff1ff));
      canvas.drawCircle(size.center(Offset.zero), 1.6, fill..color = const Color(0xbafff6ff));
    }
  }

  @override
  bool shouldRepaint(_Landscape oldDelegate) => island != oldDelegate.island;
}

class _Glints extends CustomPainter {
  _Glints(this.clock, this.island) : super(repaint: clock);
  final Animation<double> clock;
  final bool island;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final time = clock.value * 30, w = size.width, h = size.height;
    final p = Paint();
    const skyPoints = [
      Offset(.31, .12),
      Offset(.45, .28),
      Offset(.12, .4),
      Offset(.85, .18),
      Offset(.68, .1),
    ];
    for (int j = 0; j < skyPoints.length; j++) {
      final shine = math.max(0.0, math.sin(time * math.pi / 3 + j * 1.9));
      final at = Offset(w * skyPoints[j].dx, h * skyPoints[j].dy);
      canvas.drawCircle(
        at,
        .65 + shine * .68,
        p..color = Color.fromRGBO(255, 235, 244, .32 + shine * .64),
      );
    }
    final shore = h * (island ? .67 : .78);
    final moonX = w * (island ? .786 : .704);
    for (var i = 0; i < 6; i++) {
      final x = moonX + 8 * math.sin(time * math.pi / 3 + i);
      final y = shore + (h - shore) * (i + 1) / 8;
      canvas.drawLine(
        Offset(x - 3, y),
        Offset(x + 4, y),
        p
          ..color = const Color(0x8affdfb3)
          ..strokeWidth = .9,
      );
    }
    final pass = (time + 5) % 10;
    if (!island && pass < .85) {
      final progress = pass / .85;
      final start = Offset(w * [.8, .62, .94][((time + 5) ~/ 10) % 3], h * .13);
      final pos = start + Offset(-w * .31, h * .15) * progress;
      final tail = pos + Offset(w * .13, -h * .063) * progress;
      if (progress > 0) {
        p
          ..strokeWidth = 1.4
          ..shader = LinearGradient(
            colors: [
              const Color(0x00f5e9ff),
              Color.fromRGBO(245, 233, 255, math.sin(math.pi * progress)),
            ],
            begin: Alignment.topRight,
            end: Alignment.bottomLeft,
          ).createShader(Rect.fromPoints(pos, tail));
        canvas.drawLine(pos, tail, p);
      }
    }
  }

  @override
  bool shouldRepaint(_Glints oldDelegate) =>
      island != oldDelegate.island || clock != oldDelegate.clock;
}
