import 'package:flutter/material.dart';

/// The same leading mark identifies a destination in a list or an expanded guide.
class SectionIcon extends StatelessWidget {
  const SectionIcon(this.icon, {this.color, super.key});
  final IconData icon;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final tint = color ?? Theme.of(context).colorScheme.primary;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tint.withValues(alpha: .095),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: tint.withValues(alpha: .09)),
      ),
      child: SizedBox.square(
        dimension: 38,
        child: Icon(icon, color: tint, size: 20),
      ),
    );
  }
}
