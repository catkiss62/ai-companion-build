import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'night event on a narrow high-text-scale screen, waiting never implies arrival',
    (tester) async {
      tester.view.physicalSize = const Size(320, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final start = DateTime.utc(2026, 12, 31, 15, 30).millisecondsSinceEpoch;
      final end = DateTime.utc(2026, 12, 31, 17).millisecondsSinceEpoch;
      var extended = 0, stopped = 0;
      Future<void> show(
        int now, {
        bool running = false,
        bool arrived = false,
      }) async {
        final data = IslandSession({
          'ref': 'r',
          'begin_ms': start,
          'end_ms': end,
          'elapsed_ms': 0,
          'duration_ms': 0,
          'heartbeat': running ? now : 0,
          'state': running ? 'running' : 'scheduled',
          'arrived': arrived ? 1 : 0,
          'profile': '{}',
          'aim': '和新朋友们一起去广场参加今晚的跨年活动',
        });
        await tester.pumpWidget(
          MaterialApp(
            theme: CompanionAppTheme.dark(),
            home: Scaffold(
              body: MediaQuery(
                data: const MediaQueryData(textScaler: TextScaler.linear(1.45)),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: IslandSessionCard(
                    session: data,
                    now: now,
                    onExtend: () => extended++,
                    onStop: () => stopped++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
      }

      await show(start - 60000);
      expect(find.text('距开始 0:01:00'), findsOneWidget);
      expect(find.text('取消预约'), findsOneWidget);
      await show(start, running: true);
      expect(find.textContaining('等待行程回执'), findsOneWidget);
      expect(find.textContaining('已确认抵达'), findsNothing);
      expect(find.text('剩余 1:30:00'), findsOneWidget);
      await tester.tap(find.text('延长'));
      await tester.tap(find.text('提前结束'));
      expect([extended, stopped], [1, 1]);
      await show(end - 300000, running: true, arrived: true);
      expect(find.textContaining('已确认抵达'), findsOneWidget);
      await show(end);
      expect(find.text('延长'), findsNothing);
      expect(find.textContaining('时间已到'), findsOneWidget);
    },
  );
}
