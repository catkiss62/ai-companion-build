import 'package:flutter/material.dart';

import '../../core/presentation/whale_motion.dart';

/// Small vinyl label shared by the recording list and the floating player.
/// Only the player supplies turns, using the position reported by Android.
class RecordDisc extends StatelessWidget {
  const RecordDisc({super.key, this.turns = 0, this.playing = false});

  final double turns;
  final bool playing;

  @override
  Widget build(BuildContext context) {
    const disc = SizedBox.square(
      dimension: 40,
      child: CustomPaint(painter: _DiscPainter()),
    );
    if ((!playing && turns == 0) || !WhaleMotion.enabled(context)) return disc;
    return AnimatedRotation(
      turns: turns,
      duration: playing ? const Duration(milliseconds: 500) : Duration.zero,
      child: const RepaintBoundary(child: disc),
    );
  }
}

class _DiscPainter extends CustomPainter {
  const _DiscPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final vinyl = Offset.zero & size;
    final paint = Paint()
      ..shader = const SweepGradient(
        colors: [
          Color(0xff352d48),
          Color(0xff766398),
          Color(0xff3c3252),
          Color(0xff292236),
          Color(0xff3f3452),
          Color(0xff6d5a89),
          Color(0xff30273f),
          Color(0xff352d48),
        ],
        stops: [0, .14, .22, .43, .56, .65, .78, 1],
      ).createShader(vinyl);
    canvas.drawCircle(center, 20, paint);
    paint
      ..shader = null
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = const Color(0x500c0813);
    for (var i = 10; i < 20; i += 2) {
      canvas.drawCircle(center, i.toDouble(), paint);
    }
    paint.color = const Color(0x3fd8baff);
    canvas.drawCircle(center, 19.5, paint);
    paint
      ..style = PaintingStyle.fill
      ..color = const Color(0xff9580bb);
    canvas.drawCircle(center, 8.6, paint);
    paint.color = const Color(0xffd4b8f9);
    canvas.drawCircle(center, 6.5, paint);
    paint.color = const Color(0xff2b2338);
    canvas.drawCircle(center, 1.8, paint);
    paint.color = const Color(0xfff3e7ff);
    canvas.drawCircle(center + const Offset(0, -4.2), 1.1, paint);
  }

  @override
  bool shouldRepaint(_DiscPainter oldDelegate) => false;
}
