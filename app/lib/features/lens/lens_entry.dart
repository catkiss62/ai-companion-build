import 'dart:math' as math;
import 'package:flutter/material.dart';

import '../../core/presentation/twilight_harbor.dart';
import '../../core/presentation/whale_motion.dart';

/// A static, resolution-independent skyline. Stars and meteors repaint their
/// own layer; the hundreds of facade lines stay on the cached city layer.
class LensEntry extends StatefulWidget {
  const LensEntry({super.key, required this.onStart});
  final Future<void> Function(bool travel) onStart;
  @override
  State<LensEntry> createState() => _LensEntryState();
}

class _LensEntryState extends State<LensEntry> {
  bool travel = false, launching = false;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return Scaffold(
      appBar: AppBar(title: const Text('镜头模式')),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, bounds) {
            // Leave enough room for both choices even with larger text. On
            // compact landscape screens the whole view can scroll.
            final height = math.max(144.0, bounds.maxHeight - 343 - 190 * math.max(0.0, scale - 1));
            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(18, 5, 18, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    height: height,
                    child: DecoratedBox(
                      position: DecorationPosition.foreground,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(21),
                        border: Border.all(color: const Color(0x26f2e2ff)),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(21),
                        child: TwilightHarbor(animate: !launching),
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    '想怎么一起看？',
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontSize: 19,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _choice(context, false),
                  const SizedBox(height: 11),
                  _choice(context, true),
                  const SizedBox(height: 18),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(minimumSize: const Size(0, 50)),
                    onPressed: launching
                        ? null
                        : () async {
                            setState(() => launching = true);
                            try {
                              await widget.onStart(travel);
                            } finally {
                              if (mounted) setState(() => launching = false);
                            }
                          },
                    icon: const Icon(Icons.arrow_forward_rounded, size: 19),
                    label: Text(travel ? '开始随行' : '开始观察'),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _choice(BuildContext context, bool option) {
    final theme = Theme.of(context);
    final c = theme.colorScheme;
    final active = travel == option;
    final tint = active ? c.primary : c.onSurfaceVariant;
    final radius = BorderRadius.circular(17);
    final dark = theme.brightness == Brightness.dark;
    return Semantics(
      selected: active,
      button: true,
      child: AnimatedContainer(
        duration: WhaleMotion.duration(context),
        curve: Curves.easeOut,
        decoration: BoxDecoration(
          borderRadius: radius,
          border: Border.all(
            color: active ? c.primary.withAlpha(145) : c.outlineVariant.withAlpha(56),
          ),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: dark
                ? active
                      ? const [Color(0xff3c2f54), Color(0xff2a233c)]
                      : const [Color(0xff211e2d), Color(0xff211e2d)]
                : [active ? c.primaryContainer : c.surfaceContainer, c.surfaceContainer],
          ),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: radius,
            onTap: launching ? null : () => setState(() => travel = option),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 15),
              child: Row(
                children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: c.primary.withAlpha(active ? 46 : 23),
                      borderRadius: BorderRadius.circular(13),
                    ),
                    alignment: Alignment.center,
                    child: option
                        ? CustomPaint(size: const Size.square(24), painter: _RouteMark(tint))
                        : Icon(Icons.visibility_outlined, color: tint),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          option ? '随行' : '观察',
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          option ? '看到有意思的，我会偶尔开口。' : '你问，我就答。',
                          style: theme.textTheme.bodySmall?.copyWith(color: c.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    active ? Icons.check_circle : Icons.circle_outlined,
                    color: active ? c.primary : c.outline,
                    size: 21,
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

class _RouteMark extends CustomPainter {
  const _RouteMark(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.6;
    canvas.drawCircle(const Offset(6.2, 17.8), 1.7, stroke);
    canvas.drawCircle(const Offset(17.8, 6.2), 1.7, stroke);
    canvas.drawPath(
      Path()
        ..moveTo(7.9, 17.8)
        ..lineTo(11.6, 17.8)
        ..arcToPoint(const Offset(15.6, 13.8), radius: const Radius.circular(4), clockwise: false)
        ..lineTo(15.6, 8),
      stroke,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_RouteMark old) => old.color != color;
}
