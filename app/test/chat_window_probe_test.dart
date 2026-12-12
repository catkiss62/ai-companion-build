import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/diagnostics/chat_display_trace.dart';
import 'package:ai_companion_localfirst/features/chat/relationship_horizon.dart';
import 'package:flutter/material.dart';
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

  testWidgets('认识卡片适配窄侧栏并响应减少动画', (tester) async {
    for (final reduced in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: const Center(
              child: SizedBox(
                width: 244,
                child: RelationshipHorizon(
                  child: SizedBox(height: 88, child: Text('认识第 128 天')),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester.getSize(find.byType(RelationshipHorizon)),
        const Size(244, 88),
      );
      expect(
        tester.binding.transientCallbackCount,
        reduced ? 0 : greaterThan(0),
      );
      expect(tester.takeException(), isNull);
    }
  });

  test('两个侧栏共用一套直接入口，余额在认识天数上方', () {
    final page = File('lib/features/chat/chat_page.dart').readAsStringSync();
    final shared = page
        .split('List<Widget> _commonPanelEntries(')
        .last
        .split('  Future<void> _openQuickPanelClassic(')
        .first;
    for (final layout in ['_openQuickPanelClassic', '_openQuickPanelV2']) {
      final body = page
          .split('Future<void> $layout() async {')
          .last
          .split('transitionBuilder:')
          .first;
      expect(
        body,
        contains('..._commonPanelEntries(dialogContext, pageContext, balance)'),
      );
    }
    expect(shared, contains('BalanceWithSpend('));
    expect(
      shared.indexOf('_RelationshipDaysCard('),
      greaterThan(shared.indexOf('BalanceWithSpend(')),
    );
    expect(shared, isNot(contains('ExpansionTile(')));
    expect(page, isNot(contains('鲸鱼口袋')));
    final titles = RegExp(
      r"\btitle: '([^']+)'",
    ).allMatches(shared).map((match) => match[1]).toList();
    expect(titles, [
      '查手机',
      '沉浸房间',
      '模型对谈',
      '鱼缸岛活动窗',
      '游戏厅活动窗',
      '作品集',
      '唱歌记录',
      '小鲸鱼 AR',
      '镜头模式',
      '工作模式',
    ]);
    expect(shared, contains('const ModelDialogueLobbyPage()'));
    expect(shared, contains('const SingingRecordsPage()'));
    expect(shared, contains("MethodChannel('ai_companion/whale_ar')"));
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
