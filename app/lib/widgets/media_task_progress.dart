import 'package:flutter/material.dart';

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
                color: Colors.black54,
                borderRadius: BorderRadius.circular(12),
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
                        Text('$percent%'),
                        const SizedBox(width: 4),
                        Expanded(
                          child: LinearProgressIndicator(
                            value: percent / 100,
                            minHeight: 2,
                            backgroundColor: Colors.white30,
                            color: const Color(0xFFDEC8FF),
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
