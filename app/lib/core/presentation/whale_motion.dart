import 'package:flutter/material.dart';

/// Controls decorative effects only. Speech, Live2D and playback keep their own clocks.
abstract final class WhaleMotion {
  static const settingKey = 'ui_decorative_motion_v1';
  static final preference = ValueNotifier<bool>(true);

  static bool enabled(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<_MotionState>();
    return (scope?.active ?? preference.value) &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
  }

  static Duration duration(BuildContext context, [int milliseconds = 180]) =>
      enabled(context) ? Duration(milliseconds: milliseconds) : Duration.zero;
}

class WhaleMotionHost extends StatefulWidget {
  const WhaleMotionHost({super.key, required this.child});
  final Widget child;

  @override
  State<WhaleMotionHost> createState() => _WhaleMotionHostState();
}

class _WhaleMotionHostState extends State<WhaleMotionHost>
    with WidgetsBindingObserver {
  bool get _active {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: WhaleMotion.preference,
    child: widget.child,
    builder: (_, value, child) =>
        _MotionState(active: _active && value, child: child!),
  );
}

class _MotionState extends InheritedWidget {
  const _MotionState({required this.active, required super.child});
  final bool active;

  @override
  bool updateShouldNotify(_MotionState oldWidget) => active != oldWidget.active;
}
