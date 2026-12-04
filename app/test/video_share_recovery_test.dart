import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_task.dart';
import 'package:flutter/foundation.dart';
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final host =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AppDatabase db;
  late SharedVideoTask task;
  late Map<String, dynamic> manifest;
  final calls = <MethodCall>[];
  void mock(Future<Object?> Function(MethodCall c) behavior) {
    host.setMockMethodCallHandler(WifiVideoClient.channel, (c) async {
      calls.add(c);
      if (c.method == 'loadJob') return jsonEncode(manifest);
      if (c.method == 'saveJob') {
        manifest = jsonDecode(c.arguments['value']);
        return null;
      }
      return behavior(c);
    });
  }

  setUp(() async {
    sqfliteFfiInit();
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls.clear();
    manifest = {
      'id': 'video-a',
      'phase': 'paused',
      'bv': 'BV1234567890',
      'title': 'A',
      'number': 1,
      'cid': 10,
      'part': 'A1',
      'seconds': 120,
      'link': 'BV1234567890',
      'note': '看26秒',
      'at': DateTime.now().millisecondsSinceEpoch,
      'uniform': false,
      'mobile': true,
      'checkpoint': {
        'duration': 120000,
        'segments': ['已分析第一分钟'],
        'frames': 6,
      },
    };
    task = SharedVideoTask(database: db);
  });
  tearDown(() async {
    task.dispose();
    await db.closeForTesting();
    debugDefaultTargetPlatformOverride = null;
    host.setMockMethodCallHandler(WifiVideoClient.channel, null);
  });
  for (final muxed in [true, false]) {
    test(
      'complete tracks can resume without a fresh Bilibili address (muxed=$muxed)',
      () async {
        mock((c) async {
          if (c.method == 'begin') return 'video-session';
          if (c.method == 'downloadPlan')
            return {
              'complete': true,
              'revision': 1,
              'html5': muxed,
              'muxed': muxed,
              'audioComplete': !muxed,
              'bytes': 1024,
            };
          if (c.method == 'request')
            throw StateError('cached media should not request playurl');
          return null;
        });
        final reader = await VideoReader.begin(job: 'video-a');
        try {
          const part = VideoPart(1, 10, 'A1', 120);
          final media = await reader.downloadBiliVideo(
            const VideoListing('BV1234567890', 'A', [part], 1),
            part,
            status: (_) {},
          );
          expect(media.transfer['cached'], true);
          expect(media.tracks.muxed, muxed);
          expect(media.transfer['audioCached'], !muxed);
          expect(media.transfer['needsAudioLookup'], false);
          expect(calls.map((c) => c.method), isNot(contains('download')));
        } finally {
          await reader.close();
        }
      },
    );
  }
  test(
    'gallery selection after a completed metered share starts with its own permission and note',
    () async {
      manifest.addAll({
        'phase': 'completed',
        'reply': 'A 已读',
        'segments': ['A 的记录'],
        'metrics': '',
        'checkpoint': {},
      });
      mock((c) async {
        if (c.method == 'pickLocal')
          return {
            'uri': 'content://media/new-video',
            'filename': 'B.mp4',
            'duration': 55000,
            'bytes': 1024,
          };
        return null;
      });
      await task.initialize();
      expect(task.phase, 'completed');
      await task.pickLocal((_) async => false);
      expect(task.isLocal, true);
      expect(task.phase, 'idle');
      expect(task.displayTitle, 'B');
      expect(task.mobile, false);
      expect(task.note.text, isEmpty);
    },
  );
  test(
    'changing cellular preference for gallery selection does not query Bilibili',
    () async {
      manifest.addAll({
        'phase': 'completed',
        'reply': 'A 已读',
        'segments': ['A 的记录'],
        'metrics': '',
        'checkpoint': {},
      });
      mock((c) async {
        if (c.method == 'pickLocal')
          return {
            'uri': 'content://media/gallery',
            'filename': 'C.mp4',
            'duration': 55000,
            'bytes': 1024,
          };
        if (c.method == 'begin') return 'gallery-preview';
        if (c.method == 'availableSpace') return 1 << 30;
        if (c.method == 'downloadPlan')
          return {'complete': false, 'revision': 1, 'html5': false};
        if (c.method == 'request')
          return {'status': 404, 'body': Uint8List(0), 'location': ''};
        return null;
      });
      await task.initialize();
      await task.pickLocal((_) async => false);
      await task.setMobile(true);
      expect(calls.map((c) => c.method), isNot(contains('request')));
    },
  );
  test(
    'an explicit missing video or part cannot use another recording and minutes identify the right segment',
    () async {
      final at = DateTime.now();
      final r = VideoRecords(db);
      final minutes = List.generate(8, (i) => 'minute-$i');
      await r.complete(
        '',
        {
          'id': 'part-one',
          'at': at.millisecondsSinceEpoch - 2000,
          'source': 'bili',
          'title': '空镜',
          'bv': 'BV1234567890',
          'number': 1,
          'part': '上集',
          'seconds': 480,
          'note': '',
          'reply': '总述',
          'followup': false,
        },
        minutes,
        [],
      );
      String? selected;
      int? frame;
      var unresolved = false;
      Future<String> ask(String q) {
        selected = null;
        frame = null;
        unresolved = false;
        return r.chatContext(
          q,
          at,
          onSelected: (id) => selected = id,
          onAmbiguous: () => unresolved = true,
          onReviewTarget: (h, time, scope) => frame = time,
        );
      }

      expect(await ask('我之前分享的视频《雪山》讲了什么？'), isNot(contains('总述')));
      expect(selected, isNull);
      expect(
        await ask('帮我看 https://www.bilibili.com/video/BV1234567890/?p=2 的第26秒'),
        isEmpty,
      );
      expect(unresolved, isTrue);
      expect(frame, isNull);
      for (final time in ['第5分钟', '05:00']) {
        expect(await ask('请帮我看空镜的${time}画面'), contains('minute-5'));
        expect(frame, 300000);
      }
    },
  );
}
