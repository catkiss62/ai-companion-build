import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/presentation/whale_motion.dart';
import '../../widgets/microphone_icon.dart';

class LensVoiceButton extends StatelessWidget {
  const LensVoiceButton({
    super.key,
    required this.held,
    required this.listening,
    required this.onDown,
    required this.onUp,
    required this.onCancel,
  });

  final bool held, listening;
  final ValueChanged<PointerDownEvent> onDown;
  final ValueChanged<PointerUpEvent> onUp;
  final ValueChanged<PointerCancelEvent> onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: '按住说话，松开转文字',
      child: Listener(
        // Keep the original touch target while the disk visually depresses.
        behavior: HitTestBehavior.opaque,
        onPointerDown: onDown,
        onPointerUp: onUp,
        onPointerCancel: onCancel,
        child: AnimatedScale(
          scale: held ? .94 : 1,
          duration: WhaleMotion.duration(context, 190),
          curve: Curves.easeOutCubic,
          child: AnimatedContainer(
            width: 96,
            height: 96,
            duration: WhaleMotion.duration(context, 190),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: held
                    ? [colors.primary, Color.lerp(colors.primary, colors.secondaryContainer, .2)!]
                    : [Color.lerp(colors.primary, colors.onSurface, .14)!, colors.primary],
              ),
              boxShadow: [
                BoxShadow(color: colors.primary.withAlpha(held ? 38 : 19), spreadRadius: held ? 9 : 5),
                BoxShadow(
                  color: colors.primary.withAlpha(held ? 58 : 28),
                  blurRadius: held ? 32 : 20,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  center: const Alignment(-.4, -.6),
                  radius: .62,
                  colors: [held ? const Color(0x3dffffff) : const Color(0x33ffffff), Colors.transparent],
                ),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconTheme(
                    data: IconThemeData(color: colors.onPrimary),
                    child: const MicrophoneIcon(size: 24, recorder: true),
                  ),
                  const SizedBox(height: 6),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        held
                            ? '松开转文字'
                            : listening
                            ? '转文字中'
                            : '按住说话',
                        style: TextStyle(
                          color: colors.onPrimary,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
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
  void didChangeDependencies() {
    super.didChangeDependencies();
    sync();
  }

  @override
  void didUpdateWidget(LensVoiceWave old) {
    super.didUpdateWidget(old);
    sync();
  }

  void sync() {
    if (widget.held && WhaleMotion.enabled(context)) {
      if (!pulse.isAnimating) pulse.repeat();
    } else if (pulse.isAnimating) {
      pulse.stop();
      pulse.value = 0;
    }
  }

  @override
  void dispose() {
    pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: RepaintBoundary(
      child: CustomPaint(
        size: const Size(189, 48),
        painter: _VoiceWave(pulse, widget.held, Theme.of(context).colorScheme.primary),
      ),
    ),
  );
}

class _VoiceWave extends CustomPainter {
  _VoiceWave(this.pulse, this.held, this.color) : super(repaint: pulse);

  final Animation<double> pulse;
  final bool held;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [color.withAlpha(held ? 240 : 136), color.withAlpha(held ? 144 : 70)],
      ).createShader(Offset.zero & size);
    for (var i = 0; i < 27; i++) {
      final base = 6 + (1 - (i - 13).abs() / 15) * 24 + (i * 17 % 9);
      final scale = held ? .90 - .35 * math.cos(2 * math.pi * (pulse.value + i * .117)) : 1.0;
      final bar = Rect.fromCenter(
        center: Offset(size.width * (i + .5) / 27, size.height * .5),
        width: 3,
        height: math.min(size.height, base * scale),
      );
      canvas.drawRRect(RRect.fromRectAndRadius(bar, const Radius.circular(1.5)), paint);
    }
  }

  @override
  bool shouldRepaint(_VoiceWave old) => old.pulse != pulse || old.held != held || old.color != color;
}
