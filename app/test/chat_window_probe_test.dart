import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/diagnostics/chat_display_trace.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('keep both event loops monitored through synthesis and playback', (
    tester,
  ) async {
    const channel = MethodChannel('ai_companion/chat_window_trace');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'begin') return 17;
      return {'maxLoopLagMs': 1800, 'maxInputQueueMs': 900};
    });
    final trace = ChatDisplayTrace()
      ..submit()
      ..generation()
      ..reply();
    trace.speech(true);
    trace.settle();
    await tester.pump(const Duration(seconds: 12));
    trace.speech(true, playing: true);
    ChatDisplayTrace.jev(60, 40, 900);
    trace.panelOpening();
    tester.binding
        .scheduleFrame(); // Opening the dialog schedules a frame in production.
    await tester.pump();
    expect(calls, ['begin']);
    trace.speech(false);
    await tester.pump(const Duration(seconds: 9));
    await tester.pump();
    final row = (ChatDisplayTrace.snapshot()['samples'] as List).last;
    expect(calls, ['begin', 'end']);
    expect(row['android']['maxInputQueueMs'], 900);
    expect(row['nativeAt'], 17);
    expect(row['panelFirstFrameMs'], isNotNull);
    expect(row['ttsEndMs'], isNotNull);
    expect(row['jevWrites'].single['encodeUs'], 60);
    expect(jsonEncode(row), isNot(contains('message')));
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'both sidebar entry points take the lock before waiting and use cached settings',
    () {
      final page = File('lib/features/chat/chat_page.dart').readAsStringSync();
      final open = page
          .split('Future<void> _openQuickPanel() async {')
          .last
          .split('Future<void> _openQuickPanelClassic()')
          .first;
      expect(open, contains('if (_panelOpen || !mounted) return;'));
      expect(
        open.indexOf('_panelOpen = true'),
        lessThan(open.indexOf('await')),
      );
      expect(
        open.indexOf('finally'),
        lessThan(open.indexOf('_panelOpen = false')),
      );
      for (final method in ['_openQuickPanelClassic', '_openQuickPanelV2']) {
        final before = page
            .split('Future<void> $method() async {')
            .last
            .split('await showGeneralDialog')
            .first;
        expect(before, isNot(contains('await')));
      }
    },
  );
}
