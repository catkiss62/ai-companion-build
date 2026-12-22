import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_task.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:ai_companion_localfirst/features/video/video_visual_review.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final host = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final channel = WifiVideoClient.channel;
  late AppDatabase db;
  late Map<String, dynamic> saved;
  late List<String> calls;
  late SharedVideoTask task;

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    task = SharedVideoTask(database: db);
    calls = [];
    saved = {
      'id': 'r16-paused', 'at': 123, 'phase': 'paused',
      'bv': 'BV1abcDefGhi', 'title': '测试视频',
      'number': 2, 'cid': 91, 'part': '下集', 'seconds': 120,
      'link': 'BV1abcDefGhi?p=2', 'note': '看结尾',
      'mobile': false, 'uniform': true,
      'checkpoint': {
        'duration': 120000, 'segments': ['第一分钟已分析'],
      },
    };
  });
  tearDown(() async {
    VideoVisualReview.invalidate();
    task.dispose();
    await db.closeForTesting();
    debugDefaultTargetPlatformOverride = null;
    host.setMockMethodCallHandler(channel, null);
  });

  Future<void> signal(int revision) async {
    await host.handlePlatformMessage(channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall('networkChanged', revision)), null);
  }

  Future<void> until(bool Function() ready) async {
    for (var i = 0; i < 500 && !ready(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ready(), isTrue);
  }

  test('frame comparison resets for a new part, URL, or selected local source', () async {
    var selections = 0;
    host.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'begin': throw PlatformException(code: 'network');
        case 'pickLocal':
          return {
            'duration': 120000, 'bytes': 100,
            'uri': 'content://test/${++selections}', 'filename': '片段$selections.mp4',
          };
        default: return null;
      }
    });
    // Distinct partitions even when their titles and durations coincide.
    const parts = [VideoPart(1, 90, '片段', 120), VideoPart(2, 91, '片段', 120)];
    task.listing = VideoListing('BV1abcDefGhi', '测试视频', parts, 1);
    task.part = parts.first;
    task.setUniform(true);
    task.choose(90);
    expect(task.uniform, isTrue);
    task.choose(91);
    await until(() => !task.busy);
    expect(task.uniform, isFalse);
    task.setUniform(true);
    task.link.text = 'BV1newDefGhi';
    task.resetInput();
    expect(task.uniform, isFalse);
    await task.pickLocal((_) async => true);
    expect(task.isLocal, isTrue);
    task.setUniform(true);
    task.note.text = '第一条';
    await task.pickLocal((_) async => true);
    expect(selections, 2);
    expect(task.note.text, isEmpty);
    expect(task.uniform, isFalse);
    task.resetInput();
  });

  test('a denied foreground service parks without network retries and resumes only once', () async {
    host.setMockMethodCallHandler(channel, (c) async {
      calls.add(c.method);
      switch (c.method) {
        case 'loadJob': return jsonEncode(saved);
        case 'saveJob': saved = jsonDecode(c.arguments['value']); return null;
        case 'network': return true;
        case 'begin':
          expect(c.arguments['job'], 'r16-paused');
          throw PlatformException(code: 'foreground');
        default: return null;
      }
    });
    await task.initialize();
    expect(task.uniform, isTrue);
    await task.resume();
    expect(task.waitingForForeground, isTrue);
    expect(task.shortStatus, contains('回到应用'));
    expect(task.panelStatus, isNot(contains('Wi-Fi')));
    expect(saved['waitForeground'], isTrue);
    final before = calls.length;
    await signal(1);
    await signal(2);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(calls.length, before);
    task.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await until(() => calls.where((c) => c == 'finishJob').length == 2);
    task.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await signal(3);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(calls.where((c) => c == 'begin'), hasLength(2));
    expect(calls.where((c) => c == 'network'), hasLength(1));
    expect(saved['checkpoint']['segments'], ['第一分钟已分析']);
    expect(saved['uniform'], isTrue);
    await task.cancel();
    expect(task.uniform, isFalse);
    task.didChangeAppLifecycleState(AppLifecycleState.paused);
    task.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await signal(4);
    expect(calls.where((c) => c == 'begin'), hasLength(2));
    expect(calls, contains('clearJob'));
  });

  test('loss during download releases the session, backs off and leaves completed minutes intact', () async {
    var connected = false;
    final delays = <int>[];
    final timersObserved = Completer<void>();
    host.setMockMethodCallHandler(channel, (c) async {
      calls.add(c.method);
      switch (c.method) {
        case 'loadJob': return jsonEncode(saved);
        case 'saveJob': saved = jsonDecode(c.arguments['value']); return null;
        case 'network': return connected;
        case 'begin':
          expect(c.arguments['mobile'], isFalse);
          if (connected) throw PlatformException(code: 'foreground');
          return 'active';
        case 'downloadPlan': throw PlatformException(code: 'network');
        case 'waitForNetwork': expect(c.arguments['mobile'], isFalse); return null;
        default: return null;
      }
    });
    await task.initialize();
    await runZoned(() async {
      await task.resume();
      await timersObserved.future.timeout(const Duration(seconds: 3));
    }, zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        if (task.phase == 'waiting' && duration >= const Duration(seconds: 5) &&
            const [5, 10, 20, 40, 60].contains(duration.inSeconds)) {
          delays.add(duration.inSeconds);
          if (delays.length < 6) {
            return parent.createTimer(zone, const Duration(milliseconds: 1), callback);
          }
          if (!timersObserved.isCompleted) timersObserved.complete();
        }
        return parent.createTimer(zone, duration, callback);
      },
    ));
    expect(delays, [5, 10, 20, 40, 60, 60]);
    expect(calls, containsAllInOrder(['begin', 'end', 'waitForNetwork']));
    expect(calls.where((c) => c == 'begin'), hasLength(1));
    connected = true;
    await signal(12);
    await until(() => task.waitingForForeground && calls.contains('finishJob'));
    expect(calls.where((c) => c == 'begin'), hasLength(2));
    expect(saved['checkpoint']['segments'], ['第一分钟已分析']);
    expect(calls, isNot(contains('frames')));
    await task.pause();
    expect(task.phase, 'paused');
    expect(saved.containsKey('waitForeground'), isFalse);
    await task.cancel();
  });

  for (final reuse in [false, true]) {
    test('expired Bili track is reusable only by explicit choice (reuse=$reuse)', () async {
      final header = <String, dynamic>{
        'id': 'remote', 'source': 'bili', 'title': '测试视频',
        'bv': 'BV1abcDefGhi', 'cid': 91, 'part': '下集', 'number': 2,
        'seconds': 120, 'note': '', 'reply': '旧记录',
        'at': DateTime.now().subtract(const Duration(hours: 26)).millisecondsSinceEpoch,
        'reviewMobile': true,
      };
      expect(await VideoRecords(db).complete('', header, ['第一分钟'], []), isTrue);
      String? retained;
      final acquired = Completer<void>(), finishAcquire = Completer<void>();
      bool holdSession = false;
      final drafts = <String>[];
      final probed = <String>[];
      host.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        final args = call.arguments as Map;
        switch (call.method) {
          case 'cachedVideoFrame':
            probed.add(args['job'] as String);
            if (holdSession && args['job'] == retained) return Uint8List.fromList([1, 2, 3]);
            return null; // Simulate a decoding miss and avoid cloud vision.
          case 'hasCachedVideo': return retained != null && args['job'] == retained;
          case 'beginReview':
            expect(args['mobile'], isTrue);
            drafts.add(args['job'] as String);
            if (holdSession) {
              acquired.complete();
              await finishAcquire.future;
            }
            return 'session';
          case 'downloadPlan': return {'html5': false};
          case 'request':
            expect(Uri.parse(args['url']).queryParameters['cid'], '91');
            return {'status': 200, 'location': '', 'body': Uint8List.fromList(utf8.encode(jsonEncode({
              'code': 0, 'data': {'cid': 91, 'durl': [{'url': 'https://example.bilivideo.com/clip'}]},
            })))};
          case 'download': return {'bytes': 16 * 1024 * 1024};
          case 'duration': return 120000;
          case 'cacheReviewVideo':
            retained = args['job'];
            final now = DateTime.now().millisecondsSinceEpoch;
            expect(args['reviewUntil'], inInclusiveRange(now + 1, now + 600000));
            return true;
          case 'deleteCachedVideo':
            expect(args['job'], retained);
            retained = null;
            return null;
          default: return null;
        }
      });
      if (reuse) VideoVisualReview.setReuse('', header, true);
      expect(VideoVisualReview.reusing('', header), reuse);
      expect(VideoVisualReview.reusing('new', header), isFalse);
      expect(VideoVisualReview.reusing('', {...header, 'cid': 92}), isFalse);
      expect(VideoVisualReview.reusing('', {...header, 'id': 'other'}), isFalse);
      final review = VideoVisualReview(db);
      for (final at in [24000, 26000]) {
        final result = await review.read(
          header: header, scope: '', timeMs: at, question: '请看这个位置', current: () async => true,
        );
        expect(result.recognized, isNull);
        expect(result.observation, contains('未取得画面'));
      }
      expect(calls.where((m) => m == 'download'), hasLength(reuse ? 1 : 2));
      expect(calls.where((m) => m == 'clearJob'), hasLength(reuse ? 1 : 2));
      expect(calls.where((m) => m == 'cacheReviewVideo'), hasLength(reuse ? 1 : 0));
      expect(probed.last, reuse ? drafts.first : header['id']);
      expect(calls, isNot(contains('saveJob')));
      if (reuse) {
        holdSession = true;
        final pending = review.read(
          header: header, scope: '', timeMs: 28000, question: '请核对画面', current: () async => true,
        );
        await acquired.future.timeout(const Duration(seconds: 5));
        VideoVisualReview.setReuse('', header, false);
        finishAcquire.complete();
        expect((await pending).observation, contains('分享或当前对话已变更'));
        expect(calls.where((m) => m == 'download'), hasLength(1));
      }
      VideoVisualReview.invalidate(scope: '', id: 'remote');
      await Future<void>.delayed(Duration.zero);
      expect(VideoVisualReview.reusing('', header), isFalse);
      expect(retained, isNull);
    });
  }
}
