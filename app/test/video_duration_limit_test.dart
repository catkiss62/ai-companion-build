import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_task.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  final host =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AppDatabase db;
  late SharedVideoTask task;
  late List<String> calls;
  late int actualMs;
  int? playUrlMs;
  Map<String, dynamic>? manifest;
  Completer<void>? holdDuration;
  late int shares, clients;
  late List<String> errors;
  const note = '帮我看一下最后那个动作';

  void selectPart(int seconds) {
    final selected = VideoPart(2, 42, '第二集', seconds);
    task.part = selected;
    task.listing = VideoListing('BVfixture', '两集', [
      const VideoPart(1, 1, '第一集', 3600),
      selected,
    ], 2);
  }

  Future<void> share() =>
      task.read(onShared: () => shares++, onDurationExceeded: errors.add);

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    actualMs = 1800000;
    playUrlMs = null;
    manifest = null;
    holdDuration = null;
    calls = [];
    shares = clients = 0;
    errors = [];
    host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'loadJob':
          return manifest == null ? null : jsonEncode(manifest);
        case 'saveJob':
          manifest = jsonDecode(call.arguments['value']);
          return null;
        case 'pickLocal':
          return {
            'uri': 'content://test/selected',
            'filename': '片段.mp4',
            'duration': actualMs,
          };
        case 'begin':
          return 'session';
        case 'request':
          final uri = Uri.parse(call.arguments['url']);
          final data = uri.path.endsWith('playurl')
              ? {
                  'cid': 42,
                  if (playUrlMs != null) 'timelength': playUrlMs,
                  'dash': {
                    'video': [
                      {'baseUrl': 'https://example.com/track'},
                    ],
                  },
                }
              : <String, dynamic>{};
          return {
            'status': 200,
            'location': '',
            'body': Uint8List.fromList(
              utf8.encode(jsonEncode({'code': 0, 'data': data})),
            ),
          };
        case 'download':
          return {'bytes': 128};
        case 'duration':
          await holdDuration?.future;
          return actualMs;
        case 'frames':
          throw PlatformException(
            code: 'source_changed',
            message: '测试在模型调用前结束',
          );
        default:
          return null;
      }
    });
    task = SharedVideoTask(
      database: db,
      createReplyClient: (_) {
        clients++;
        throw StateError('测试禁止远程回复');
      },
    );
    task.note.text = note;
  });

  tearDown(() async {
    task.dispose();
    await db.closeForTesting();
    host.setMockMethodCallHandler(WifiVideoClient.channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'gallery 30:00.001 stays a draft with the actual duration and note',
    () async {
      actualMs++;
      await task.pickLocal((_) async => false);
      expect(task.part?.seconds, 1800);
      await share();
      expect(errors.single, contains('30:00.001'));
      expect(task.note.text, note);
      expect(task.phase, 'idle');
      expect(task.showCard, isFalse);
      expect(shares, 0);
      expect(clients, 0);
      expect(calls, ['pickLocal']);
      expect(await db.getSetting(VideoRecords.current), isNull);
    },
  );

  test('selected Bilibili P reports 30:01 and never starts a job', () async {
    selectPart(1801);
    await share();
    expect(errors.single, contains('30:01'));
    expect(task.part?.cid, 42);
    expect(task.note.text, note);
    expect(shares, 0);
    expect(clients, 0);
    expect(calls, isEmpty);
    expect(await db.getSetting(VideoRecords.current), isNull);
  });

  test('play URL can identify an excessive P before downloading', () async {
    selectPart(1800);
    playUrlMs = 1800345;
    await share();
    expect(errors.single, contains('30:00.345'));
    expect(shares, 0);
    expect(clients, 0);
    expect(task.showCard, isFalse);
    expect(calls, isNot(contains('download')));
    expect(calls, isNot(contains('saveJob')));
    expect(calls, isNot(contains('frames')));
  });

  test(
    'a short P can be shared immediately when another P is too long',
    () async {
      selectPart(60);
      actualMs = 60000;
      await share();
      expect(shares, 1);
      expect(errors, isEmpty);
      expect(manifest?['cid'], 42);
      expect(
        calls,
        containsAllInOrder(['saveJob', 'begin', 'duration', 'frames']),
      );
    },
  );

  test(
    'cancel during verification cannot publish the late duration result',
    () async {
      selectPart(1800);
      holdDuration = Completer<void>();
      final attempt = share();
      while (!calls.contains('duration')) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await task.cancel();
      holdDuration!.complete();
      await attempt;
      expect(shares, 0);
      expect(clients, 0);
      expect(errors, isEmpty);
      expect(task.note.text, note);
      expect(task.phase, 'idle');
      expect(await db.getSetting(VideoRecords.current), isNull);
      expect(calls, isNot(contains('saveJob')));
      expect(calls, isNot(contains('frames')));
    },
  );

  for (final allowed in [true, false]) {
    test(
      'whole-second Bilibili boundary waits for the track (allowed=$allowed)',
      () async {
        selectPart(1800);
        task.sizeInfo = const BiliTracks([], [], false, durationMs: 1800000);
        actualMs += allowed ? 0 : 1;
        holdDuration = Completer<void>();
        final attempt = share();
        while (!calls.contains('duration')) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        expect(calls, isNot(contains('saveJob')));
        expect(await db.getSetting(VideoRecords.current), isNull);
        expect(task.showCard, isFalse);
        expect(shares, 0);
        expect(clients, 0);
        holdDuration!.complete();
        await attempt;
        if (allowed) {
          expect(shares, 1);
          expect(errors, isEmpty);
          expect(manifest?['durationMs'], 1800000);
          expect(calls, containsAllInOrder(['duration', 'saveJob', 'frames']));
        } else {
          expect(errors.single, contains('30:00.001'));
          expect(task.note.text, note);
          expect(await db.getSetting(VideoRecords.current), isNull);
          expect(shares, 0);
          expect(clients, 0);
          expect(calls, isNot(contains('saveJob')));
          expect(calls, isNot(contains('frames')));
        }
      },
    );
  }

  test(
    'gallery exact 30:00 can share immediately before reading starts',
    () async {
      await task.pickLocal((_) async => false);
      await share();
      expect(errors, isEmpty);
      expect(shares, 1);
      expect(
        calls,
        containsAllInOrder(['saveJob', 'begin', 'duration', 'frames']),
      );
      expect(manifest?['durationMs'], actualMs);
    },
  );

  test(
    'reader rejects a longer actual track before ASR or image analysis',
    () async {
      selectPart(1799);
      actualMs++;
      final reader = await VideoReader.begin();
      try {
        await expectLater(
          reader.read(task.listing!, task.part!, '', false, (_) {}),
          throwsA(isA<VideoDurationExceeded>()),
        );
        expect(reader.modelCalls, 0);
        expect(reader.asrMs, 0);
        expect(calls, isNot(contains('frames')));
      } finally {
        await reader.close();
      }
    },
  );

  for (final completed in [false, true]) {
    test('legacy long video recovery preserves completed=$completed', () async {
      manifest = {
        'id': 'old',
        'at': 123,
        'phase': completed ? 'completed' : 'running',
        'bv': 'test',
        'title': '旧资料',
        'number': 2,
        'cid': 42,
        'part': '第二集',
        'seconds': 1800,
        'link': 'test?p=2',
        'note': note,
        'mobile': false,
        'uniform': false,
        'checkpoint': {'duration': 1800001},
        if (completed) ...{
          'reply': '之前已读完',
          'segments': ['原有结果'],
          'metrics': '',
        },
      };
      await task.initialize();
      expect(task.note.text, note);
      expect(calls, isNot(contains('begin')));
      expect(clients, 0);
      if (completed) {
        expect(task.phase, 'completed');
        expect(task.result?.reply, '之前已读完');
        expect(task.showCard, isTrue);
      } else {
        expect(manifest?['phase'], 'canceled');
        expect(task.phase, 'idle');
        expect(task.error, contains('30:00.001'));
        expect(task.showCard, isFalse);
        expect(await db.getSetting(VideoRecords.current), isNull);
      }
    });
  }
}
