import 'package:flutter/material.dart';

import '../core/models/chat_language_variant.dart';
import '../core/presentation/whale_motion.dart';

/// The visible rail is 30 px high, but the tap regions extend to 44 px.
class SpeechLanguageRail extends StatelessWidget {
  const SpeechLanguageRail({super.key, required this.children});
  final List<Widget> children;
  static const toggleSpacing = 7.0;

  @override
  Widget build(BuildContext context) => Stack(
    alignment: Alignment.center,
    children: [
      Positioned(
        left: 0,
        right: 0,
        child: Container(
          height: 30,
          decoration: BoxDecoration(
            color: const Color(0xff14121e),
            border: Border.all(color: const Color(0x16dccfff)),
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: Row(mainAxisSize: MainAxisSize.min, children: children),
      ),
    ],
  );
}

class SpeechLanguageOption extends StatelessWidget {
  const SpeechLanguageOption({
    super.key,
    required this.language,
    required this.selected,
    required this.onPressed,
    required this.description,
    this.roomAccent,
  });

  final ChatLanguage language;
  final bool selected;
  final VoidCallback onPressed;
  final String Function(String) description;
  final Color? roomAccent;

  @override
  Widget build(BuildContext context) {
    final label = description(switch (language) {
      ChatLanguage.chinese => '中文',
      ChatLanguage.japanese => '日语',
      ChatLanguage.english => '英语',
    });
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        onTap: onPressed,
        excludeSemantics: true,
        child: InkWell(
          borderRadius: BorderRadius.circular(9),
          onTap: onPressed,
          child: SizedBox(
            width: MediaQuery.sizeOf(context).width < 370 ? 29 : 34,
            height: 44,
            child: Center(
              child: AnimatedContainer(
                height: 24,
                duration: WhaleMotion.duration(context, 140),
                curve: Curves.easeOut,
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 3),
                decoration: BoxDecoration(
                  color: selected
                      ? roomAccent?.withValues(alpha: .20) ??
                            const Color(0xff493959)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    language.label,
                    style: TextStyle(
                      fontSize: 12,
                      letterSpacing: 0,
                      color: selected
                          ? roomAccent ?? const Color(0xffebdcff)
                          : const Color(0xffbdb6ce),
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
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
}

/// Keeps the same visual metrics as the selected language and preserves a
/// larger touch area without scaling the text or the neighboring controls.
class ChatHeaderToggle extends StatelessWidget {
  const ChatHeaderToggle({
    super.key,
    required this.active,
    this.roomAccent,
    required this.message,
    required this.onPressed,
    required this.child,
  });

  final bool active;
  final Color? roomAccent;
  final String message;
  final VoidCallback? onPressed;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final room = roomAccent != null;
    final accent = roomAccent ?? Theme.of(context).colorScheme.primary;
    return Tooltip(
      message: message,
      child: Semantics(
        toggled: active,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: onPressed,
          child: SizedBox(
            height: 44,
            child: Center(
              widthFactor: 1,
              child: SizedBox(
                width: 54,
                height: 24,
                child: OutlinedButton(
                  onPressed: onPressed,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: active
                        ? accent
                        : (room ? Colors.white : const Color(0xffcfc5df)),
                    backgroundColor: active
                        ? accent.withValues(alpha: room ? .10 : .12)
                        : Colors.transparent,
                    disabledForegroundColor: active
                        ? accent.withValues(alpha: .6)
                        : (room ? Colors.white70 : Colors.white60),
                    side: BorderSide(
                      color: active
                          ? accent.withValues(alpha: room ? .58 : .72)
                          : (room ? Colors.white24 : const Color(0x45d1bfdc)),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(9),
                    ),
                    minimumSize: const Size(48, 24),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.symmetric(horizontal: 7),
                    textStyle: const TextStyle(
                      fontSize: 10.5,
                      letterSpacing: .15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: FittedBox(fit: BoxFit.scaleDown, child: child),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The grip center sits 4 px below the top of the panel on every stage.
class ChatPanelGrip extends StatelessWidget {
  const ChatPanelGrip({super.key, this.lightSurface = false});

  final bool lightSurface;
  static const double inset = 26;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 96,
    height: 44,
    child: Center(
      child: Container(
        width: 36,
        height: 4,
        decoration: BoxDecoration(
          color: lightSurface
              ? const Color(0x85173452)
              : const Color(0x99ece7ff),
          borderRadius: BorderRadius.circular(4),
          boxShadow: [
            BoxShadow(
              color: lightSurface ? Colors.white54 : Colors.black26,
              blurRadius: 3,
            ),
          ],
        ),
      ),
    ),
  );
}
