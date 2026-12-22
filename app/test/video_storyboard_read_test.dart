import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'one visual request carries all pages, selected time and subtitle strip; resume only summarizes',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = await Directory.systemTemp.createTemp('video-storyboard-');
      await databaseFactory.setDatabasesPath(dir.path);
      FlutterSecureStorage.setMockInitialValues({
        'deepseek_api_key': 'fixture',
      });
      final host =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final frames = <int?>[];
      final requests = <List<String>>[];
      final budgets = <int>[];
      final captions = <String>[];
      var truncate = 0, omitUsage = false;
      var gaps = false, decodeCount = 0, uploadCount = 0;
      String? interruptNext;
      var invalidateOnSend = false, owned = true;
      Uint8List image(int value) => Uint8List.fromList([value]);
      host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        switch (call.method) {
          case 'begin':
            return 'video';
          case 'duration':
            return 32200;
          case 'embeddedSubtitles':
            if (gaps) {
              return {'cues': [
                for (int i = 1; i <= 5; i++)
                  {'start': i * 5000, 'end': i * 5000 + 1000, 'text': '第$i条字幕'},
              ]};
            }
            return <String, dynamic>{'cues': []};
          case 'audio':
            if (gaps) {
              decodeCount++;
              return {'state': 'wav', 'wav': Uint8List(32044)};
            }
            return {'state': 'silence'};
          case 'subtitleStrip':
            return {'image': image(4)};
          case 'frames':
            frames.add(call.arguments['focus'] as int?);
            return {
              'times': [330, 26000, 31830],
              'images': [image(1), image(2)],
              if (frames.last != null) 'detail': image(3),
              'pageTimes': [
                [330, 26000],
                [31830],
              ],
              'ranges': [
                [330, 330, 330],
                [25000, 27250, 26000],
                [31830, 31830, 31830],
              ],
              'sizes': ['1200×368', '600×368'],
              'sourceSize': '1280×720',
              'detected': 3,
              'candidates': 129,
            };
          case 'request':
            final url = call.arguments['url'] as String;
            final stop = interruptNext;
            if (stop != null && call.arguments['subscriptionVision'] == true) {
              interruptNext = null;
              if (invalidateOnSend) owned = false;
              throw PlatformException(code: stop);
            }
            if (url.endsWith('/tools/asr') || url.endsWith('/speech_to_text')) {
              uploadCount++;
              return {'status': url.endsWith('/tools/asr') ? 403 : 404,
                'location': '', 'body': Uint8List(0)};
            }
            final json = jsonDecode(
              utf8.decode((call.arguments['body'] as Uint8List)),
            );
            budgets.add((json['max_tokens'] ?? json['max_completion_tokens']) as int);
            final truncated = truncate > 0;
            if (truncated) truncate--;
            final items = (json['messages'] as List).last['content'] as List;
            requests.add([
              for (final item in items)
                if (item['type'] == 'image_url')
                  item['image_url']['url'] as String,
            ]);
            captions.add(items.first['text'] as String);
            return {
              'status': 200,
              'location': '',
              'body': Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'choices': [
                      {
                        if (truncated) 'finish_reason': 'length',
                        'message': {
                          'content': jsonEncode({'summary': '第26秒有角色静止镜头'}),
                        },
                      },
                    ],
                    if (!omitUsage || !truncated)
                      'usage': {'prompt_tokens': 123},
                  }),
                ),
              ),
            };
          default:
            return null;
        }
      });
      addTearDown(() async {
        host.setMockMethodCallHandler(WifiVideoClient.channel, null);
        await AppDatabase.instance.closeForTesting();
        await dir.delete(recursive: true);
      });
      const part = VideoPart(1, 1, '短片', 32);
      const video = VideoListing('local', '短片', [part], 1);
      Future<VideoReading> read(
        Map<String, dynamic> from,
        Future<void> Function(Map<String, dynamic>)? save, {
        String note = '读一下第26秒的字幕',
      }) async {
        final reader = await VideoReader.begin(
          localUri: 'content://test/1', current: () async => owned,
        );
        try {
          return await reader.read(
            video,
            part,
            note,
            false,
            (_) {},
            local: true,
            checkpoint: from,
            save: save,
          );
        } finally {
          await reader.close();
        }
      }

      Map<String, dynamic> checkpoint = {};
      final result = await read({}, (value) async => checkpoint = value);
      expect(frames, [26000]);
      expect(budgets, [8192,4096]);
      expect(requests, [
        [
          for (final code in [1, 2, 3, 4])
            'data:image/jpeg;base64,${base64Encode(image(code))}',
        ],
        isEmpty,
      ]);
      expect(captions.first, contains('最后一张'));
      expect(result.evidence.single, contains('画面采样（毫秒）：330, 26000, 31830'));
      expect(result.evidence.single, contains('分镜分页（格数）：2, 1'));
      expect(result.metrics, contains('分镜 2 页'));
      expect(result.metrics, contains('输入 token 246'));
      final resumed = await read(checkpoint, null);
      expect(frames, [26000]);
      expect(requests.last, isEmpty);
      expect(requests, hasLength(3));
      expect(resumed.evidence, result.evidence);
      expect(resumed.metrics, contains('分镜 2 页'));
      await read({}, null, note: '那只鲸鱼在26秒停了一下');
      await read({}, null, note: '第26秒后面的画面里有只鲸鱼');
      await read({}, null, note: '看一下结尾');
      await read({}, null, note: '倒计时26秒后提醒我');
      await read({}, null, note: '分别对比两个视频第26秒的结尾');
      expect(frames, [26000, 26000, 26000, 29700, null, null]);

      // R16. A truncated response consumes a request, even though it cannot
      // contribute a minute note. The final text summary has its own receipt.
      truncate = 1;
      final expanded = await read({}, (value) async => checkpoint = value);
      expect(budgets.sublist(budgets.length - 3), [8192, 16384, 4096]);
      expect(expanded.metrics, contains('成功 2 次 · 请求尝试 3 次'));
      expect(expanded.metrics, contains('订阅 0 次 · 官方 3 次'));
      expect(expanded.metrics, contains('输入 token 369'));
      expect(checkpoint['tokens'], 246);
      final afterRetry = await read(checkpoint, null);
      expect(afterRetry.metrics, contains('输入 token 369'));
      expect(afterRetry.metrics, contains('请求尝试 3 次'));
      final oldCheckpoint = Map<String, dynamic>.of(checkpoint)
        ..removeWhere((key, _) => key.endsWith('Attempts') || key == 'oldCalls')
        ..['reports'] = 1
        ..['tokens'] = 123;
      final fromOld = await read(oldCheckpoint, null);
      expect(fromOld.metrics, contains('旧时段 1 次成功，来源及重试未知'));
      expect(fromOld.metrics, contains('输入 token 合计未知（已知 246）'));

      truncate = 2;
      omitUsage = true;
      await expectLater(read({}, (value) async => checkpoint = value), throwsFormatException);
      expect(checkpoint['officialAttempts'], 2);
      expect(checkpoint['segments'], isEmpty);
      expect(checkpoint['frames'], 0);
      expect(checkpoint['evidence'], isEmpty);
      expect(checkpoint['pendingAudio'], isNotEmpty);
      final recovered = await read(checkpoint, null);
      expect(recovered.metrics, contains('成功 2 次 · 请求尝试 4 次'));
      expect(recovered.metrics, contains('输入 token 合计未知（已知 246，2 次未返回）'));
      expect(recovered.evidence, hasLength(1));

      await const FirstChannelPlan(enabled: true, apiKey: 'plan-fixture')
          .save(SecureConfig.instance);
      gaps = true;
      final onPlan = await read({}, null);
      expect(decodeCount, 1);
      expect(uploadCount, 2);
      expect(onPlan.metrics, contains('转写请求 2 次'));
      expect(onPlan.evidence.single, contains('第5条字幕'));
      expect(onPlan.metrics, contains('订阅 2 次 · 官方 0 次'));
      expect(onPlan.metrics, contains('输入 token 246'));

      // These stops suppress provider fallback but keep the task eligible to
      // resume. Preserve attempts, never fabricate a minute or an ASR result.
      for (final audio in [false, true]) {
        gaps = audio;
        final code = audio ? 'foreground' : 'network';
        interruptNext = code;
        checkpoint = {};
        await expectLater(read({}, (value) async => checkpoint = value),
            throwsA(isA<PlatformException>().having((e) => e.code, 'code', code)));
        expect(interruptNext, isNull);
        expect(checkpoint['planAttempts'], audio ? 0 : 1);
        expect(checkpoint['officialAttempts'], 0);
        expect(checkpoint['audioAttempts'], audio ? 1 : 0);
        expect(checkpoint['calls'], 0);
        expect(checkpoint['frames'], 0);
        expect(checkpoint['segments'], isEmpty);
        expect(checkpoint['evidence'], isEmpty);
        expect(checkpoint['pendingAudio'], audio ? isEmpty : isNotEmpty);
        final next = await read(checkpoint, null);
        expect(next.segments, hasLength(1));
        expect(next.metrics, contains(audio ? '转写请求 3 次' : '订阅 3 次 · 官方 0 次'));
      }

      // Even a resumable transport error cannot write back after a restore.
      invalidateOnSend = true;
      interruptNext = 'network';
      var staleWrites = 0;
      await expectLater(read({}, (_) async {
        if (!owned) staleWrites++;
      }), throwsA(isA<PlatformException>()));
      expect(owned, isFalse);
      expect(staleWrites, 0);
      await const FirstChannelPlan().save(SecureConfig.instance);
    },
  );
}
