import 'package:flutter/material.dart';

import '../core/presentation/whale_motion.dart';

/// Compact, tappable task indicator at the top of the chat stage.
class MediaTaskProgress extends StatelessWidget {
  const MediaTaskProgress({
    super.key,
    required this.icon,
    required this.percent,
    required this.label,
    required this.onTap,
    this.status,
    this.trailing,
  });

  final Widget icon;
  final int percent;
  final String label;
  final String? status;
  final Widget? trailing;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: label,
    excludeSemantics: true,
    child: Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: SizedBox(
          height: 48,
          width: 120,
          child: Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xe5241f32),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0x3bd7b5fe)),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                child: DefaultTextStyle(
                  style: const TextStyle(color: Colors.white, fontSize: 11),
                  child: Row(
                    children: [
                      IconTheme(
                        data: const IconThemeData(
                          color: Colors.white,
                          size: 14,
                        ),
                        child: icon,
                      ),
                      const SizedBox(width: 4),
                      if (status case final value?)
                        Flexible(
                          child: Text(
                            value,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        )
                      else ...[
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text('$percent%', maxLines: 1),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: MediaProgressBar(
                            value: percent / 100,
                            compact: true,
                          ),
                        ),
                        const SizedBox(width: 3),
                        trailing ??
                            const Icon(
                              Icons.chevron_right,
                              color: Colors.white,
                              size: 14,
                            ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// Smooth measured updates only. A stage without a measured fraction
/// keeps Flutter's indeterminate indicator rather than a made-up percentage.
class MediaProgressBar extends StatelessWidget {
  const MediaProgressBar({
    super.key,
    required this.value,
    this.compact = false,
  });

  final double? value;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    Widget line(double? progress) => LinearProgressIndicator(
      value: progress,
      minHeight: compact ? 3 : 4,
      borderRadius: BorderRadius.circular(8),
      stopIndicatorRadius: 0,
      backgroundColor: compact
          ? const Color(0x42c4addd)
          : Theme.of(context).colorScheme.primary.withAlpha(48),
      color: compact ? const Color(0xffdec8ff) : null,
    );
    final fraction = value?.clamp(0.0, 1.0).toDouble();
    if (fraction == null) return line(null);
    return TweenAnimationBuilder<double>(
      duration: WhaleMotion.duration(context, 160),
      tween: Tween<double>(begin: fraction, end: fraction),
      builder: (_, amount, _) => line(amount),
    );
  }
}
