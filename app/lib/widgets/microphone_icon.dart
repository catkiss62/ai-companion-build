import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Outline microphone used by lens controls and singing tasks.
class MicrophoneIcon extends StatelessWidget {
  const MicrophoneIcon({super.key, this.size, this.recorder = false});

  final double? size;
  final bool recorder;

  @override
  Widget build(BuildContext context) {
    final theme = IconTheme.of(context);
    final iconSize = size ?? theme.size ?? 24;
    final color = theme.color ?? Theme.of(context).colorScheme.onSurface;
    final opacity = theme.opacity ?? 1.0;
    final weight = recorder ? 1.5 : (iconSize <= 16 ? 2.0 : 2.2);
    return CustomPaint(
      size: Size.square(iconSize),
      painter: _MicPainter(color.withValues(alpha: color.a * opacity), weight),
    );
  }
}

class _MicPainter extends CustomPainter {
  const _MicPainter(this.color, this.weight);
  final Color color;
  final double weight;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = weight
      ..strokeCap = StrokeCap.round
      ..color = color;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(9, 3, 6, 11),
        const Radius.circular(3),
      ),
      pen,
    );
    canvas.drawArc(const Rect.fromLTWH(5.5, 5, 13, 13), 0, math.pi, false, pen);
    canvas.drawLine(const Offset(12, 18), const Offset(12, 21), pen);
    canvas.drawLine(const Offset(9, 21), const Offset(15, 21), pen);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MicPainter old) =>
      color != old.color || weight != old.weight;
}
