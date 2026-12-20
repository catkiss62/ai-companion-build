import 'tts_text_processor_test.dart' as auditEntry6;
import 'tts_structured_stream_parser_test.dart' as auditEntry5;
import 'tts_sentence_segmenter_test.dart' as auditEntry4;
import 'tts_queued_segment_packer_test.dart' as auditEntry3;
import 'tts_provider_status_test.dart' as auditEntry2;
import 'tts_policy_test.dart' as auditEntry1;
import 'tts_genie_policy_test.dart' as auditEntry0;
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('batch7 tts_genie_policy',auditEntry0.main);
  group('batch7 tts_policy',auditEntry1.main);
  group('batch7 tts_provider_status',auditEntry2.main);
  group('batch7 tts_queued_segment_packer',auditEntry3.main);
  group('batch7 tts_sentence_segmenter',auditEntry4.main);
  group('batch7 tts_structured_stream_parser',auditEntry5.main);
  group('batch7 tts_text_processor',auditEntry6.main);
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
      Uint8List image(int value) => Uint8List.fromList([value]);
      host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        switch (call.method) {
          case 'begin':
            return 'video';
          case 'duration':
            return 32200;
          case 'embeddedSubtitles':
            return <String, dynamic>{'cues': []};
          case 'audio':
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
            final json = jsonDecode(
              utf8.decode((call.arguments['body'] as Uint8List)),
            );
            budgets.add(json["max_tokens"] as int);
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
                        'message': {
                          'content': jsonEncode({'summary': '第26秒有角色静止镜头'}),
                        },
                      },
                    ],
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
        final reader = await VideoReader.begin(localUri: 'content://test/1');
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
    },
  );
}
