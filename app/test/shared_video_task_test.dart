import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_panel.dart'
    show SharedVideoProgress, showSharedVideo;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_task.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final host =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Map<String, dynamic> saved;
  late List<String> calls;
  late Completer<String> begin;
  late AppDatabase db;
  setUp(() async {
    sqfliteFfiInit();
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls = [];
    begin = Completer<String>();
    saved = {
      'id': 'a',
      'at': 123,
      'phase': 'paused',
      'bv': 'test',
      'title': '标题',
      'number': 2,
      'cid': 42,
      'part': '第二集',
      'seconds': 120,
      'link': 'test?p=2',
      'note': '看结尾',
      'mobile': false,
      'uniform': false,
      'checkpoint': {
        'duration': 120000,
        'segments': ['首段已分析'],
      },
    };
    host.setMockMethodCallHandler(WifiVideoClient.channel, (
      MethodCall c,
    ) async {
      calls.add(c.method);
      switch (c.method) {
        case 'loadJob':
          return jsonEncode(saved);
        case 'saveJob':
          saved = jsonDecode(c.arguments['value']);
          return null;
        case 'begin':
          return begin.future;
        case 'network':
          return false;
        default:
          return null;
      }
    });
  });
  tearDown(() async {
    await db.closeForTesting();
    debugDefaultTargetPlatformOverride = null;
    host.setMockMethodCallHandler(WifiVideoClient.channel, null);
  });
  test(
    'manual pause survives process recovery and a network permission change',
    () async {
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await task.initialize();
      expect(task.part!.cid, 42);
      await task.setMobile(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, isNot(contains('begin')));
      expect(saved['phase'], 'paused');
      expect(saved['mobile'], isTrue);
      expect(saved['checkpoint']['segments'], ['首段已分析']);
      final work = task.resume();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, contains('begin'));
      await task.cancel();
      begin.complete('superseded-session');
      await work;
      expect(saved['phase'], 'canceled');
      expect(calls, containsAllInOrder(['saveJob', 'clearJob', 'end']));
      expect(task.showCard, isFalse);
      expect(task.result, isNull);
    },
  );
  test(
    'a running job waits for permitted network after restart and can be canceled',
    () async {
      saved['phase'] = 'running';
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await task.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(task.phase, 'waiting');
      expect(calls, contains('network'));
      expect(calls, isNot(contains('begin')));
      await task.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(saved['phase'], 'canceled');
      expect(calls.last, 'clearJob');
    },
  );
  test(
    'committed restore retires old media, fences late completion and cold +528 cards',
    () async {
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await task.initialize();
      expect(task.percent, 62);
      await expectLater(db.importAll({}), throwsFormatException);
      expect(task.showCard, isTrue);
      final pending = task.resume();
      while (!calls.contains('begin')) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      final snapshot = await db.exportAll();
      await db.importAll(snapshot);
      expect(task.cardTime.value, isNull);
      expect(task.percent, 0);
      begin.complete('old-session');
      await pending;
      expect(task.phase, 'idle');
      expect(task.link.text, isEmpty);
      expect(calls, contains('discardBeforeScope'));
      saved.remove('scope');
      saved['phase'] = 'completed';
      final reopened = SharedVideoTask(database: db);
      addTearDown(reopened.dispose);
      await reopened.initialize();
      expect(reopened.showCard, isFalse);
      expect(reopened.result, isNull);
    },
  );
  test(
    'completed result hides progress while preserving its card on ordinary restart',
    () async {
      saved.addAll({
        'phase': 'completed',
        'reply': '结尾',
        'segments': ['一段'],
        'metrics': '摘要',
      });
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await task.initialize();
      expect(task.pending, isFalse);
      expect(task.showCard, isTrue);
      expect(task.result?.reply, '结尾');
    },
  );
  testWidgets(
    'progress opens the same panel, completion hides it, bottom action clears system UI',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 850);
      tester.view.viewPadding = const FakeViewPadding(bottom: 42);
      tester.view.padding = const FakeViewPadding(bottom: 42);
      addTearDown(tester.view.reset);
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await tester.runAsync(task.initialize);
      debugDefaultTargetPlatformOverride = null;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  SharedVideoProgress(task: task),
                  TextButton(
                    onPressed: () => showSharedVideo(context, task),
                    child: const Text('打开'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('62%'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('分享视频'), findsOneWidget);
      await tester.tap(find.byTooltip('返回聊天'));
      await tester.pumpAndSettle();
      task.phase = 'completed';
      task.notifyListeners();
      await tester.pump();
      expect(find.text('62%'), findsNothing);
      task.resetInput();
      await tester.tap(find.text('打开'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pumpAndSettle();
      final action = find.widgetWithText(FilledButton, '读取分 P');
      expect(tester.getBottomRight(action).dy, lessThanOrEqualTo(808));
      tester.view.padding = FakeViewPadding.zero;
      tester.view.viewInsets = const FakeViewPadding(bottom: 260);
      await tester.pumpAndSettle();
      expect(tester.getBottomRight(action).dy, lessThanOrEqualTo(590));
      await tester.tap(find.byTooltip('返回聊天'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
    },
  );
}
