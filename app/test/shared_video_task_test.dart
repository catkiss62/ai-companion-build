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
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';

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
    'pause accepted before network session exists is durable and starts no next request',
    () async {
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await task.initialize();
      final reading = task.resume();
      while (!calls.contains('begin')) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(task.canPause, false);
      expect(task.canRequestPause, true);
      await task.pause();
      await task.pause();
      expect(saved['pauseRequested'], true);
      begin.complete('delayed-session');
      await reading;
      expect(task.phase, 'paused');
      expect(saved['checkpoint']['segments'], ['首段已分析']);
      expect(calls, isNot(contains('request')));
      saved['phase'] = 'running';
      saved['pauseRequested'] = true;
      final reopened = SharedVideoTask(database: db);
      addTearDown(reopened.dispose);
      await reopened.initialize();
      expect(reopened.phase, 'paused');
      expect(calls.where((c) => c == 'begin'), hasLength(1));
    },
  );

  test(
    'pause during analysis saves that minute and resume starts the next minute',
    () async {
      final windows = <int>[];
      final frames = [Completer<void>(), Completer<void>()];
      final started = [Completer<void>(), Completer<void>()];
      saved['checkpoint'] = {};
      host.setMockMethodCallHandler(WifiVideoClient.channel, (c) async {
        switch (c.method) {
          case 'loadJob':
            return jsonEncode(saved);
          case 'saveJob':
            saved = jsonDecode(c.arguments['value']);
            return null;
          case 'begin':
            return 'reading';
          case 'request':
            final url = Uri.parse(c.arguments['url']);
            final data = url.path.endsWith('playurl')
                ? {
                    'dash': {
                      'video': [
                        {'baseUrl': 'https://example.com/video'},
                      ],
                    },
                  }
                : {};
            return {
              'status': 200,
              'location': '',
              'body': Uint8List.fromList(
                utf8.encode(jsonEncode({'code': 0, 'data': data})),
              ),
            };
          case 'download':
            return {'bytes': 512, 'resumed': false};
          case 'duration':
            return 120000;
          case 'frames':
            final minute = (c.arguments['start'] as int) ~/ 60000;
            windows.add(minute);
            started[minute].complete();
            await frames[minute].future;
            return {
              'times': [minute * 60000 + 1],
            };
          default:
            return null;
        }
      });
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await task.initialize();
      for (var i = 0; i < 2; i++) {
        final reading = task.resume();
        await started[i].future.timeout(const Duration(seconds: 5));
        expect(task.canRequestPause, true);
        await task.pause();
        expect(task.pauseRequested, true);
        frames[i].complete();
        await reading;
        expect(task.phase, 'paused');
        expect(saved['checkpoint']['segments'], hasLength(i + 1));
      }
      expect(windows, [0, 1]);
    },
  );

  test('reader tries HTML5 once on a fresh video-track refusal and resumes the same format', () async {
    const part = VideoPart(2, 42, '第二集', 51);
    const video = VideoListing('BV17x411w7KC', '标题', [part], 2);
    for (final resumeMp4 in [false, true]) {
      final formats = <String>[];
      final downloads = <bool>[];
      host.setMockMethodCallHandler(WifiVideoClient.channel, (c) async {
        switch (c.method) {
          case 'begin':
            return 'session';
          case 'hasHtml5Video':
            return resumeMp4;
          case 'request':
            final url = Uri.parse(c.arguments['url']);
            Map data = {};
            if (url.path.endsWith('playurl')) {
              expect(url.queryParameters['cid'], '42');
              final format = url.queryParameters['fnval']!;
              formats.add(format);
              data = format == '0'
                  ? {
                      'durl': [
                        {'url': 'https://media.bilivideo.com/mp4'},
                      ],
                    }
                  : {
                      'dash': {
                        'video': [
                          {'baseUrl': 'https://media.bilivideo.com/dash'},
                        ],
                      },
                    };
            }
            return {
              'status': 200,
              'location': '',
              'body': Uint8List.fromList(
                utf8.encode(jsonEncode({'code': 0, 'data': data})),
              ),
            };
          case 'download':
            final html5 = c.arguments['html5'] == true;
            downloads.add(html5);
            if (!html5) throw PlatformException(code: 'video_track_denied');
            expect(c.arguments['page'], 2);
            return {'bytes': 256};
          case 'duration':
            return 3000;
          default:
            return null;
        }
      });
      final reader = await VideoReader.begin();
      try {
        await expectLater(
          reader.read(video, part, '', false, (_) {}),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('时长'),
            ),
          ),
        );
      } finally {
        await reader.close();
      }
      expect(formats, resumeMp4 ? ['0'] : ['16', '0']);
      expect(downloads, resumeMp4 ? [true] : [false, true]);
    }
  });

  test(
    'catalog accepts pause immediately and resumes without sharing',
    () async {
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      saved['phase'] = 'canceled';
      await task.initialize();
      final catalog = task.resolve();
      await task.pause();
      expect(task.pauseRequested, true);
      begin.complete('catalog');
      await catalog;
      expect(task.phase, 'catalogPaused');
      expect(calls, isNot(contains('request')));
      expect(task.id, isEmpty);
      await task.cancel();
      expect(task.phase, 'idle');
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
  test('a video source is retained after archiving and clearing it keeps the reading', () async {
    saved.addAll({
      'phase': 'completed', 'reply': '结尾', 'segments': ['仍能查到这一段'], 'metrics': '摘要',
      'completedAt': DateTime.now().millisecondsSinceEpoch,
    });
    final task = SharedVideoTask(database: db);
    addTearDown(task.dispose);
    var cached = false;
    final retaining = Completer<void>(), retained = Completer<void>();
    host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
      calls.add(call.method);
      final args = call.arguments as Map?;
      switch (call.method) {
        case 'loadJob':
          return jsonEncode(saved);
        case 'cacheCompletedVideo':
          final times = await task.records.readTimes('', ['a']);
          expect(args?['completedAt'], times['a']);
          expect(times['a'], isNotNull);
          retaining.complete();
          await retained.future;
          cached = true;
          return true;
        case 'clearVideoCache':
          cached = false;
          break;
        case 'deleteCachedVideo':
          expect(await task.records.readTimes('', ['a']), isEmpty);
          expect(args?['job'], 'a');
          break;
      }
      return null;
    });
    final initializing = task.initialize();
    await retaining.future;
    expect(task.locked, isTrue);
    await task.read();
    expect(calls, isNot(contains('saveJob')));
    retained.complete();
    await initializing;
    expect(cached, isTrue);
    expect(calls, containsAllInOrder(['cacheCompletedVideo', 'clearJob']));
    await task.clearCachedSources('');
    expect(cached, isFalse);
    expect(await task.records.segments('a'), contains('仍能查到这一段'));
    await task.deleteRecord('a', '');
    expect(calls, contains('deleteCachedVideo'));
    // A late completed manifest cannot recreate the deleted archive or its cache.
    final reopened = SharedVideoTask(database: db);
    addTearDown(reopened.dispose);
    await reopened.initialize();
    expect(calls.where((method) => method == 'cacheCompletedVideo'), hasLength(1));
  });

  for (final legacy in [false, true]) {
    test('late recovery archives text without restarting the source TTL (legacy=$legacy)', () async {
      final expired = DateTime.now().subtract(const Duration(hours: 26)).millisecondsSinceEpoch;
      saved.addAll({
        'phase': 'completed',
        'reply': '结尾',
        'segments': ['保存这段资料'],
        'metrics': '摘要',
        'at': expired - const Duration(minutes: 20).inMilliseconds,
        if (!legacy) 'completedAt': expired,
      });
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await task.initialize();
      expect((await task.records.readTimes('', ['a']))['a'], legacy ? saved['at'] : expired);
      expect(await task.records.segments('a'), contains('保存这段资料'));
      expect(calls, isNot(contains('cacheCompletedVideo')));
      expect(calls, contains('clearJob'));
    });
  }

  test('startup checks cached IDs by completion time and restore fences old clear actions', () async {
    final task = SharedVideoTask(database: db);
    addTearDown(task.dispose);
    for (final job in ['recent', 'expired']) {
      await task.records.complete('', {...saved, 'id': job}, [], []);
    }
    const key = '${VideoRecords.headers}expired';
    final expired = jsonDecode((await db.getSetting(key))!) as Map<String, dynamic>;
    expired['read_at'] = DateTime.now().subtract(const Duration(hours: 25)).millisecondsSinceEpoch;
    await db.setSetting(key, jsonEncode(expired));
    final cached = {'recent', 'expired'};
    host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
      calls.add(call.method);
      if (call.method == 'pruneVideoCache') {
        final inspected = cached.toList();
        cached.add('justCompleted');
        return inspected;
      }
      if (call.method == 'deleteCachedVideo') {
        cached.remove(call.arguments['job']);
      }
      return null;
    });
    await task.initialize();
    expect(cached, {'recent', 'justCompleted'});
    expect(calls, containsAllInOrder(['pruneVideoCache', 'deleteCachedVideo', 'loadJob']));
    final snapshot = await db.exportAll();
    await db.importAll(snapshot);
    await task.clearCachedSources('');
    expect(calls, contains('discardBeforeScope'));
    expect(calls, isNot(contains('clearVideoCache')));
    expect(await task.records.readTimes('', ['recent']), isEmpty);
    expect((await task.records.readTimes(task.archiveScope, ['recent'])).keys, contains('recent'));
  });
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
