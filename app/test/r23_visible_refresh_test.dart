import 'dart:async';

import 'package:ai_companion_localfirst/core/presentation/visible_page_refresh.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Probe extends StatefulWidget {
  const _Probe(this.load);
  final Future<void> Function(bool Function() current) load;

  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe>
    with WidgetsBindingObserver, VisiblePageRefresh<_Probe> {
  @override
  Duration get refreshInterval => const Duration(seconds: 2);

  @override
  Future<void> refreshVisiblePage() => widget.load(captureVisibleVisit());

  @override
  Widget build(BuildContext context) => const SizedBox();
}

void main() {
  testWidgets('inactive tabs, transparent dialogs and paused apps stop refreshing', (tester) async {
    var count = 0;
    final active = ValueNotifier(false);
    addTearDown(active.dispose);
    await tester.pumpWidget(MaterialApp(
      home: ValueListenableBuilder<bool>(
        valueListenable: active,
        builder: (_, visible, child) => TickerMode(enabled: visible, child: child!),
        child: _Probe((current) async {
          expect(current(), isTrue);
          count++;
        }),
      ),
    ));
    await tester.pump(const Duration(seconds: 12));
    expect(count, 0);
    active.value = true;
    await tester.pump();
    expect(count, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(count, 2);

    final page = tester.element(find.byType(_Probe));
    final navigator = Navigator.of(page);
    final dialog = showDialog<void>(
      context: page,
      builder: (_) => const AlertDialog(title: Text('遮住页面')),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 12));
    expect(count, 2);
    navigator.pop();
    await tester.pumpAndSettle();
    await dialog;
    expect(count, 3);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 12));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(count, 4);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 12));
    expect(count, 4);
  });

  testWidgets('slow reads never queue ticks or publish across hidden visits', (tester) async {
    var calls = 0;
    final release = Completer<void>();
    final applied = <int>[];
    final probe = _Probe((current) async {
      final call = ++calls;
      if (call == 1) await release.future;
      if (current()) applied.add(call);
    });
    Widget tab(bool visible) => TickerMode(enabled: visible, child: probe);

    await tester.pumpWidget(tab(true));
    await tester.pump(const Duration(seconds: 16));
    expect(calls, 1);
    await tester.pumpWidget(tab(false));
    await tester.pumpWidget(tab(true));
    await tester.pumpWidget(tab(false));
    await tester.pumpWidget(tab(true));
    expect(calls, 1);
    release.complete();
    await tester.pump();
    expect(calls, 2);
    expect(applied, [2]);
    await tester.pumpWidget(const SizedBox());
  });
}
