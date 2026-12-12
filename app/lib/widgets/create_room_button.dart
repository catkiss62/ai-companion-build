import 'package:flutter/material.dart';

/// Shared by both lobbies; keep the platform FAB's focus, ink and tap behavior.
class CreateRoomButton extends StatelessWidget {
  const CreateRoomButton({
    super.key,
    required this.onPressed,
    required this.label,
  });
  final VoidCallback? onPressed;
  final String label;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return DecoratedBox(
      decoration: ShapeDecoration(
        shape: const StadiumBorder(side: BorderSide(color: Color(0x50ffffff))),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: enabled
              ? const [Color(0xffe6d6ff), Color(0xffc4b1ef)]
              : const [Color(0xff514861), Color(0xff393246)],
        ),
        shadows: enabled
            ? const [
                BoxShadow(
                  color: Color(0x3a160d28),
                  offset: Offset(0, 5),
                  blurRadius: 13,
                ),
              ]
            : null,
      ),
      child: FloatingActionButton.extended(
        onPressed: onPressed,
        elevation: 0,
        highlightElevation: 0,
        hoverElevation: 0,
        focusElevation: 0,
        disabledElevation: 0,
        shape: const StadiumBorder(),
        foregroundColor: enabled
            ? const Color(0xff322244)
            : const Color(0xffc6bcd5),
        backgroundColor: Colors.transparent,
        extendedPadding: const EdgeInsets.symmetric(horizontal: 16),
        extendedIconLabelSpacing: 6,
        extendedTextStyle: const TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          letterSpacing: .2,
        ),
        icon: const Icon(Icons.add_rounded, size: 21),
        label: Text(label),
      ),
    );
  }
}
