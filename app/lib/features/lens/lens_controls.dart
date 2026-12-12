import 'package:flutter/material.dart';

import '../../core/presentation/whale_motion.dart';
import '../../widgets/microphone_icon.dart';

/// A tinted panel instead of a live blur over the native camera surface.
/// Keep enough contrast for a white wall or a bright sky behind the caption.
class LensGlass extends StatelessWidget {
  const LensGlass({super.key, required this.child, this.radius = 18});

  final Widget child;
  final double radius;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      gradient: const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xe4332b44), Color(0xe5191724)],
      ),
      borderRadius: BorderRadius.circular(radius),
      border: Border.all(color: const Color(0x43e3d6ff)),
      boxShadow: const [BoxShadow(color: Color(0x30110c1f), blurRadius: 12, offset: Offset(0, 3))],
    ),
    child: Material(type: MaterialType.transparency, child: child),
  );
}

class LensZoomBar extends StatelessWidget {
  const LensZoomBar({super.key, required this.levels, required this.zoom, this.onSelected});

  static const height = 48.0;
  final List<double> levels;
  final double zoom;
  final ValueChanged<double>? onSelected;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      width: levels.length * height,
      height: height,
      child: Stack(
        alignment: Alignment.center,
        children: [
          const Positioned.fill(top: 4, bottom: 4, child: LensGlass(radius: 24, child: SizedBox.expand())),
          Row(
            children: [
              for (final value in levels)
                Expanded(
                  child: Semantics(
                    button: true,
                    selected: value == zoom,
                    label: '倍率 $value 倍',
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(24),
                        canRequestFocus: false,
                        onTap: onSelected == null ? null : () => onSelected!(value),
                        child: Center(
                          child: AnimatedContainer(
                            duration: WhaleMotion.duration(context),
                            margin: const EdgeInsets.symmetric(horizontal: 4),
                            height: 32,
                            decoration: BoxDecoration(
                              color: zoom == value ? colors.primary : Colors.transparent,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            alignment: Alignment.center,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 3),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  '${value == value.roundToDouble() ? value.toInt() : value}${zoom == value ? '×' : ''}',
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: zoom == value ? colors.onPrimary : Colors.white,
                                    fontWeight: zoom == value ? FontWeight.w700 : FontWeight.w500,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class LensActions extends StatelessWidget {
  const LensActions({super.key, required this.voiceOpen, this.onVoice, this.onGlance, this.onTyping});
  final bool voiceOpen;
  final VoidCallback? onVoice;
  final VoidCallback? onGlance;
  final VoidCallback? onTyping;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    ButtonStyle sideButton(bool selected) => IconButton.styleFrom(
      minimumSize: const Size.square(48),
      foregroundColor: selected ? colors.primary : colors.onSurfaceVariant,
      backgroundColor: selected ? colors.secondaryContainer : colors.surfaceContainerHigh,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(17)),
      side: BorderSide(color: colors.primary.withAlpha(selected ? 120 : 32)),
    );
    return Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 350),
        child: Row(
          children: [
            IconButton(
              tooltip: '语音输入',
              isSelected: voiceOpen,
              onPressed: onVoice,
              style: sideButton(voiceOpen),
              icon: const MicrophoneIcon(size: 22),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  shape: const StadiumBorder(),
                  gradient: onGlance == null
                      ? null
                      : LinearGradient(
                          colors: [Color.lerp(colors.primary, colors.onSurface, .16)!, colors.primary],
                        ),
                  shadows: onGlance == null
                      ? null
                      : [
                          BoxShadow(
                            color: colors.primary.withAlpha(35),
                            blurRadius: 15,
                            offset: const Offset(0, 4),
                          ),
                        ],
                ),
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    backgroundColor: Colors.transparent,
                    shape: const StadiumBorder(),
                  ),
                  onPressed: onGlance,
                  icon: const Icon(Icons.visibility_outlined, size: 21),
                  label: const Text('看一眼'),
                ),
              ),
            ),
            const SizedBox(width: 12),
            IconButton(
              tooltip: '打字',
              onPressed: onTyping,
              style: sideButton(false),
              icon: const Icon(Icons.keyboard_alt_outlined),
            ),
          ],
        ),
      ),
    );
  }
}
