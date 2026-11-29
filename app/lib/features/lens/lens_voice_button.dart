import 'dart:math' as math;
import 'package:flutter/gestures.dart' show PointerCancelEvent, PointerDownEvent, PointerUpEvent;
import 'package:flutter/material.dart';

/// The outline shared by the recorder and its smaller toolbar control.
class LensMicIcon extends StatelessWidget {
  const LensMicIcon({super.key, required this.size, this.recorder = false});

  final double size;
  final bool recorder;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(size),
    painter: _MicPainter(IconTheme.of(context).color ?? Theme.of(context).colorScheme.onSurface,
        recorder ? 1.5 : 1.6),
  );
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
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(9, 3, 6, 11),
        const Radius.circular(3)), pen);
    canvas.drawArc(const Rect.fromLTWH(5.5, 5, 13, 13), 0, math.pi, false, pen);
    canvas.drawLine(const Offset(12, 18), const Offset(12, 21), pen);
    canvas.drawLine(const Offset(9, 21), const Offset(15, 21), pen);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MicPainter old) => color != old.color || weight != old.weight;
}

class LensVoiceButton extends StatelessWidget {
  const LensVoiceButton({super.key, required this.held, required this.listening,
    required this.onDown, required this.onUp, required this.onCancel});

  final bool held, listening;
  final ValueChanged<PointerDownEvent> onDown;
  final ValueChanged<PointerUpEvent> onUp;
  final ValueChanged<PointerCancelEvent> onCancel;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true, label: '按住说话，松开转文字',
    child: Listener(
      // Keep the original touch target while the disk visually depresses.
      behavior: HitTestBehavior.opaque,
      onPointerDown: onDown, onPointerUp: onUp, onPointerCancel: onCancel,
      child: AnimatedScale(
        scale: held ? .94 : 1, duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
        child: AnimatedContainer(
          width: 96, height: 96, duration: const Duration(milliseconds: 250),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
              colors: held ? const [Color(0xffc026d3), Color(0xff8b5cf6)]
                           : const [Color(0xff7c3aed), Color(0xffb06cf7)]),
            boxShadow: [
              BoxShadow(color: held ? const Color(0x1aa78bfa) : Colors.transparent,
                spreadRadius: held ? 8 : 0),
              BoxShadow(color: held ? const Color(0x8c6d28d9) : const Color(0x6b6d28d9),
                blurRadius: held ? 54 : 44, offset: const Offset(0, 18)),
            ],
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(shape: BoxShape.circle,
              gradient: RadialGradient(center: const Alignment(-.4, -.6), radius: .62,
                colors: [held ? const Color(0x3dffffff) : const Color(0x33ffffff), Colors.transparent])),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              const IconTheme(data: IconThemeData(color: Colors.white),
                child: LensMicIcon(size: 24, recorder: true)),
              const SizedBox(height: 6),
              Text(held ? '松开转文字' : listening ? '转文字中' : '按住说话',
                style: const TextStyle(color: Colors.white, fontSize: 10, letterSpacing: 1.2)),
            ]),
          ),
        ),
      ),
    ),
  );
}

/// Decorative waveform from the prototype. Only animate while the mic is held.
class LensVoiceWave extends StatefulWidget {
  const LensVoiceWave({super.key, required this.held});
  final bool held;

  @override
  State<LensVoiceWave> createState() => _LensVoiceWaveState();
}

class _LensVoiceWaveState extends State<LensVoiceWave> with SingleTickerProviderStateMixin {
  late final pulse = AnimationController(vsync: this, duration: const Duration(seconds: 1));

  @override
  void didChangeDependencies() { super.didChangeDependencies(); sync(); }

  @override
  void didUpdateWidget(LensVoiceWave old) { super.didUpdateWidget(old); sync(); }

  void sync() {
    if (widget.held && !MediaQuery.disableAnimationsOf(context)) {
      if (!pulse.isAnimating) pulse.repeat();
    } else if (pulse.isAnimating) {
      pulse.stop();
      pulse.value = 0;
    }
  }

  @override
  void dispose() { pulse.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(child: SizedBox(
    height: 48,
    child: AnimatedBuilder(animation: pulse, builder: (_, __) => Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(27, (i) {
        final height = 6 + (1 - (i - 13).abs() / 15) * 24 + (i * 17 % 9);
        final scale = widget.held ? .90 - .35 * math.cos(2 * math.pi * (pulse.value + i * .117)) : 1.0;
        return Container(width: 3, height: height * scale, margin: const EdgeInsets.symmetric(horizontal: 2),
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(3),
            gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [
              widget.held ? const Color(0xffe9d5ff) : const Color(0x99b794e4),
              widget.held ? const Color(0x998b5cf6) : const Color(0x558b5cf6),
            ])));
      }),
    )),
  ));
}
