import 'package:flutter/material.dart';

/// Temporarily reveal the existing chat stage. Keep covered lists and their
/// state mounted, without instantiating a second native avatar surface.
final singingBackdrop = ValueNotifier<bool>(false);

class SingingBackdropRoute extends MaterialPageRoute<void> {
  SingingBackdropRoute({required super.builder, super.settings})
    : super(fullscreenDialog: true);

  @override
  bool get opaque => !singingBackdrop.value;

  void _updateCover() {
    if (animation?.isCompleted == true && overlayEntries.isNotEmpty) {
      overlayEntries.first.opaque = opaque;
    }
  }

  @override
  void install() {
    super.install();
    singingBackdrop.addListener(_updateCover);
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return ValueListenableBuilder<bool>(
      valueListenable: singingBackdrop,
      child: super.buildTransitions(
        context,
        animation,
        secondaryAnimation,
        child,
      ),
      builder: (_, hidden, page) => Offstage(
        offstage: hidden,
        child: TickerMode(enabled: !hidden, child: page!),
      ),
    );
  }

  @override
  void dispose() {
    singingBackdrop.removeListener(_updateCover);
    super.dispose();
  }
}
