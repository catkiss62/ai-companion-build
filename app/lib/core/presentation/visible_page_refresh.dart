import 'dart:async';

import 'package:flutter/widgets.dart';

/// A kept-alive tab, a covered route and a background app all stop polling.
/// A late read can finish, but only the latest visible visit may publish it.
mixin VisiblePageRefresh<T extends StatefulWidget>
    on State<T>, WidgetsBindingObserver {
  Duration get refreshInterval;
  Future<void> refreshVisiblePage();

  Timer? _poll;
  bool _currentRoute = false;
  bool _foreground = false;
  bool _inFlight = false;
  bool _catchUp = false;

  bool Function() captureVisibleVisit() {
    final current = _poll;
    return () => current != null && identical(current, _poll);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _currentRoute = TickerMode.of(context) && (ModalRoute.isCurrentOf(context) ?? true);
    _syncRefresh();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _syncRefresh();
  }

  void _syncRefresh() {
    if (!_foreground || !_currentRoute) {
      _poll?.cancel();
      _poll = null;
      _catchUp = false;
    } else if (_poll == null) {
      _poll = Timer.periodic(refreshInterval, (_) => unawaited(refreshNow()));
      _catchUp = true;
      unawaited(refreshNow());
    }
  }

  Future<void> refreshNow() async {
    if (_inFlight || _poll == null) return;
    _inFlight = true;
    try {
      do {
        _catchUp = false;
        await refreshVisiblePage();
      } while (_catchUp && _poll != null);
    } finally {
      _inFlight = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _poll = null;
    super.dispose();
  }
}
