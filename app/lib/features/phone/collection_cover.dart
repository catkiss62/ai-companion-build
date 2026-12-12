import 'dart:math' as math;

import 'package:flutter/material.dart';

enum CollectionArt { album, wishes, diary }

/// The cover is part of the scrollable content, leaving the full viewport for
/// long lists. The original media stays local and is never used as wallpaper.
class CollectionCover extends StatelessWidget {
  const CollectionCover({super.key, required this.art, required this.title, required this.detail});

  final CollectionArt art;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: LayoutBuilder(
          builder: (context, constraints) => CustomPaint(
            painter: _CoverPainter(art),
            child: Padding(
              padding: EdgeInsets.fromLTRB(17, 15, math.min(126.0, constraints.maxWidth * .4), 15),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 19,
                      color: Color(0xFFFAF5FF),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(detail, style: const TextStyle(fontSize: 12, color: Color(0xFFE0D6F1))),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CoverPainter extends CustomPainter {
  const _CoverPainter(this.art);
  final CollectionArt art;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final w = size.width, h = size.height;
    final tones = switch (art) {
      CollectionArt.album => const [Color(0xFF312C56), Color(0xFF4A4D83), Color(0xFF516F93)],
      CollectionArt.diary => const [Color(0xFF342847), Color(0xFF53406F), Color(0xFF90637E)],
      CollectionArt.wishes => const [Color(0xFF322758), Color(0xFF483574), Color(0xFF6B5899)],
    };
    final bounds = Offset.zero & size;
    final ink = Paint()..shader = LinearGradient(colors: tones).createShader(bounds);
    canvas.drawRect(bounds, ink);
    ink.shader = null;
    for (int layer = 0; layer < 3; layer++) {
      final y = h * (.85 + layer * .085);
      canvas.drawPath(
        Path()
          ..moveTo(0, y)
          ..cubicTo(w * .34, y + h * .35, w * .51, y - h * .40, w, y - h * .16)
          ..lineTo(w, h)
          ..lineTo(0, h)
          ..close(),
        ink..color = Color.fromARGB(32 + layer * 14, 33, 20, 64),
      );
    }
    final random = math.Random(620);
    for (var i = 0; i < 28; i++) {
      final x = w * (.48 + random.nextDouble() * .52);
      canvas.drawCircle(
        Offset(x, random.nextDouble() * h),
        random.nextDouble() * .85 + .32,
        ink..color = const Color(0x73F8E4FA),
      );
    }

    void star(double x, double y, double r) {
      canvas.drawPath(
        Path()
          ..moveTo(x, y - r)
          ..quadraticBezierTo(x + 1, y - 1, x + r * .72, y)
          ..quadraticBezierTo(x + 1, y + 1, x, y + r)
          ..quadraticBezierTo(x - 1, y + 1, x - r * .72, y)
          ..quadraticBezierTo(x - 1, y - 1, x, y - r),
        ink..color = const Color(0xFFFFEFD5),
      );
    }

    final scale = math.min(1.3, math.min(w / 305, h / 82));
    canvas.save();
    canvas.translate(w - 65 * scale, h * .5);
    canvas.scale(scale);
    star(-48, -8, 4);
    star(38, 13, 5);
    star(44, 0, 2);
    switch (art) {
      case CollectionArt.album:
        for (final back in [true, false]) {
          canvas.save();
          canvas.translate(back ? -11 : 10, back ? -2 : 3);
          canvas.rotate(back ? -.24 : .18);
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              const Rect.fromLTWH(-21, -26, 42, 50),
              const Radius.circular(3),
            ),
            ink..color = back ? const Color(0xFFC7BFEC) : const Color(0xFFFFF1E9),
          );
          canvas.clipRect(const Rect.fromLTWH(-17, -22, 34, 34));
          canvas.drawColor(
            back ? const Color(0xFF7766A1) : const Color(0xFFDAA3AF),
            BlendMode.srcOver,
          );
          canvas.drawCircle(const Offset(8, -12), 4, ink..color = const Color(0xFFFFE7B6));
          canvas.drawPath(
            Path()
              ..moveTo(-19, 3)
              ..lineTo(-7, -12)
              ..lineTo(19, 11)
              ..lineTo(19, 14)
              ..lineTo(-19, 14),
            ink..color = const Color(0xFF9781B0),
          );
          canvas.drawPath(
            Path()
              ..moveTo(-19, 13)
              ..lineTo(12, -4)
              ..lineTo(19, 3)
              ..lineTo(19, 14)
              ..close(),
            ink..color = const Color(0xFF5D5C95),
          );
          canvas.restore();
        }
      case CollectionArt.diary:
        canvas.rotate(-.13);
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(-22, -27, 44, 56), const Radius.circular(5)),
          ink..color = const Color(0xFF4B375F),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(-20, -26, 41, 53), const Radius.circular(4)),
          ink..color = const Color(0xFFFFE9CF),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(-22, -28, 44, 51), const Radius.circular(4)),
          ink..color = const Color(0xFFD9B2D2),
        );
        canvas.drawRect(const Rect.fromLTWH(-17, -28, 2, 51), ink..color = const Color(0xFFB083AE));
        canvas.drawPath(
          Path()
            ..moveTo(7, 23)
            ..lineTo(7, 33)
            ..lineTo(10, 30)
            ..lineTo(13, 33)
            ..lineTo(13, 23),
          ink..color = const Color(0xFFE59986),
        );
        canvas.drawCircle(const Offset(3, -2), 11, ink..color = const Color(0xFF745384));
        star(3, -2, 8);
        star(30, -20, 5);
      case CollectionArt.wishes:
        final light = Rect.fromCircle(center: const Offset(5, -8), radius: 38);
        ink.shader = const RadialGradient(
          colors: [Color(0xAAFFD89D), Color(0x00FFD89D)],
        ).createShader(light);
        canvas.drawRect(light, ink);
        ink.shader = null;
        for (int i = 0; i < 3; i++) {
          canvas.drawArc(
            Rect.fromCenter(center: Offset(2, 19.0 + i * 5), width: 52.0 + i * 12, height: 5),
            .15,
            math.pi - .3,
            false,
            Paint()
              ..style = PaintingStyle.stroke
              ..color = const Color(0x589BDCF4),
          );
        }
        canvas.drawPath(
          Path()
            ..moveTo(-32, 2)
            ..lineTo(32, 2)
            ..lineTo(17, 17)
            ..lineTo(-17, 17)
            ..close(),
          ink..color = const Color(0xFFD6C5FA),
        );
        canvas.drawPath(
          Path()
            ..moveTo(-19, 15)
            ..lineTo(2, -14)
            ..lineTo(20, 15)
            ..lineTo(17, 17)
            ..lineTo(-17, 17)
            ..close(),
          ink..color = const Color(0xFFFFE5CA),
        );
        canvas.drawPath(
          Path()
            ..moveTo(2, -14)
            ..lineTo(20, 15)
            ..lineTo(17, 17)
            ..lineTo(2, 17)
            ..close(),
          ink..color = const Color(0xFFE5B1C1),
        );
        star(2, -22, 9);
        star(-20, -12, 4);
        star(29, -17, 3);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CoverPainter oldDelegate) => art != oldDelegate.art;
}
