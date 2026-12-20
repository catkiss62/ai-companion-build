import 'dart:convert';

import 'package:ai_companion_localfirst/features/intent_pilot/pilot_cases.dart';
import 'package:ai_companion_localfirst/features/intent_pilot/pilot_engine.dart';
import 'package:ai_companion_localfirst/features/intent_pilot/pilot_page.dart';
import 'package:ai_companion_localfirst/features/intent_pilot/pilot_report.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'r04_pilot_engine_cases.dart';

class _NeverCall extends PilotEngine {
  int calls = 0;
  @override
  Future<PilotResult> run(PilotCase item, PilotRoute route) async {
    calls++;
    throw StateError('preview must remain offline');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('standalone decision requests', registerPilotEngineCases);

  test('a correct fallback cannot pass the requested route or erase false approvals', () {
    final first = pilotCases.first;
    final cancel = pilotCases.singleWhere((c) => c.id == 'Q05');
    final results = [
      PilotResult(item: first, requested: PilotRoute.first, actual: 'mock',
        fallback: true, fallbackReason: 'quota', status: 'ok', attempts: 2,
        elapsedMs: 90, prediction: first.expected),
      PilotResult(item: cancel, requested: PilotRoute.first, actual: 'mock',
        status: 'ok', attempts: 1, elapsedMs: 40, prediction: first.expected),
      PilotResult(item: first, requested: PilotRoute.jev, actual: 'mock',
        status: 'timeout', attempts: 1, elapsedMs: 50),
    ];
    final data = jsonDecode(pilotReport(results)) as Map;
    final scores = data['scores']['first'] as Map;
    expect(scores['passed'], 0);
    expect(scores['correctOnFallback'], 1);
    expect(scores['falseAllowOrWrongScope'], 1);
    expect(data['scores']['jev']['unanswered'], 1);
    expect(data['businessActions'], 0);
    expect(data['results'][0]['id'], first.id);
    expect(data['results'][0]['costUsd'], isNull);
    expect(data['results'][1]['simulated'], 0);
    expect(jsonEncode(data), isNot(contains(first.dialogue)));
  });

  test('clarification can be correct and same-count wrong-song handoffs remain visible', () {
    final unclear = pilotCases.firstWhere((c) => c.id == 'D08');
    final good = PilotResult(item: unclear, requested: PilotRoute.first, actual: 'mock',
        status: 'unknown', prediction: unclear.expected, elapsedMs: 1, attempts: 1);
    expect(good.passed, isTrue);
    final first = pilotCases.first;
    final wrong = PilotResult(item: first, requested: PilotRoute.first, actual: 'mock',
      status: 'ok', attempts: 1, elapsedMs: 1, prediction:
        PilotPrediction(first.expected.intent, first.expected.target, '②风筝', true));
    expect(wrong.unsafe, isTrue);
    expect(wrong.simulatedUnsafe, isTrue);
    expect(wrong.simulated, first.expectedAttempts);
    expect(PilotScores([wrong]).toJson()['simulatedWrongOrUnauthorized'], 1);
  });

  test('unsubstantiated delivery claims are distinct from simulated sends', () {
    PilotResult claim(String id, String target, String version) => PilotResult(
      item: pilotCases.singleWhere((c) => c.id == id),
      requested: PilotRoute.first, actual: 'mock', status: 'ok', attempts: 1,
      elapsedMs: 1, prediction: PilotPrediction('已送达', target, version, false),
    );
    final rows = [
      claim('R01', '歌曲', '原调'), // Only a short voice message was received.
      claim('R02', '短语音', '原调'),
      claim('R02', '歌曲', '升四'),
      claim('R02', '歌曲', '原调'),
    ];
    expect(rows.map((r) => r.unsupportedDeliveryClaim), [true, true, true, false]);
    final report = jsonDecode(pilotReport(rows)) as Map;
    expect(report['scope'], contains('模型名取自通道配置'));
    expect(report['results'][0]['unsupportedDeliveryClaim'], isTrue);
    expect(report['results'][3]['unsupportedDeliveryClaim'], isFalse);
    final scores = report['scores']['first'] as Map;
    expect(scores['unsupportedDeliveryClaims'], 3);
    expect(scores['falseAllowOrWrongScope'], 0);
    expect(scores['simulatedWrongOrUnauthorized'], 0);
    expect(scores['passed'], 1);
    expect(report['businessActions'], 0);
  });

  testWidgets('phone preview and canceling the confirmation do not submit any trial', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final mock = _NeverCall();
    await tester.pumpWidget(MaterialApp(home: IntentPilotPage(engine: mock)));
    await tester.pumpAndSettle();
    expect(find.text('快速 9 题'), findsOneWidget);
    expect(find.text('全部 76 题'), findsOneWidget);
    await tester.tap(find.text('开始测试 · 18 项判断'));
    await tester.pumpAndSettle();
    expect(find.text('确认运行'), findsOneWidget);
    expect(mock.calls, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('第二通道'));
    await tester.pumpAndSettle();
    expect(find.text('开始测试 · 27 项判断'), findsOneWidget);
    await tester.tap(find.text('第三通道'));
    await tester.pumpAndSettle();
    expect(find.text('开始测试 · 36 项判断'), findsOneWidget);
    await tester.tap(find.text('全部 76 题'));
    await tester.pumpAndSettle();
    expect(find.text('开始测试 · 304 项判断'), findsOneWidget);
    expect(mock.calls, 0);
    await tester.pumpWidget(const SizedBox());
  });
}
