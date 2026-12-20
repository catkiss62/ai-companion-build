import 'singing_model_lock_test.dart' as auditEntry6;
import 'singing_performance_test.dart' as auditEntry5;
import 'singing_checkpoint_resume_test.dart' as auditEntry4;
import 'singing_chat_request_test.dart' as auditEntry3;
import 'singing_chat_delivery_test.dart' as auditEntry2;
import 'singing_authority_revision_test.dart' as auditEntry1;
import 'singing_job_lifecycle_test.dart' as auditEntry0;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';

import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/video_dialogue.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('batch7 singing_job_lifecycle',auditEntry0.main);
  group('batch7 singing_authority_revision',auditEntry1.main);
  group('batch7 singing_chat_delivery',auditEntry2.main);
  group('batch7 singing_chat_request',auditEntry3.main);
  group('batch7 singing_checkpoint_resume',auditEntry4.main);
  group('batch7 singing_performance',auditEntry5.main);
  group('batch7 singing_model_lock',auditEntry6.main);
  TestWidgetsFlutterBinding.ensureInitialized();
  test('one early cue leaves audible gaps available for transcription', () {
    expect(
      uncoveredVideoDialogue(0, 32000, const [
        VideoSubtitle(1, 3.5, '早'),
        VideoSubtitle(2, 4, '重叠'),
        VideoSubtitle(30, 31, '晚'),
      ]),
      [(start: 4000, end: 30000)],
    );
  });

  test(
    'cross-minute captions merge, a short uncaptioned clip still gets ASR',
    () {
      expect(
        uncoveredVideoDialogue(60000, 65000, const [
          VideoSubtitle(59, 62, '跨分钟'),
          VideoSubtitle(62.4, 65, '续'),
        ]),
        isEmpty,
      );
      expect(uncoveredVideoDialogue(0, 1700, const []), [
        (start: 0, end: 1700),
      ]);
    },
  );

  test('sample without end time is retained as text but cannot hide a gap', () {
    const cue = VideoSubtitle(
      24.1,
      24.101,
      '画面',
      language: 'zh',
      endKnown: false,
    );
    expect(
      videoSubtitleLine(cue, local: true),
      contains('0:24.100 起，结束未知 相册内嵌字幕·zh'),
    );
    expect(uncoveredVideoDialogue(0, 32000, const [cue]), [
      (start: 0, end: 32000),
    ]);
    expect(
      videoSubtitleLine(
        const VideoSubtitle(1.2, 2.6, 'TEXT', language: 'en'),
        local: false,
      ),
      '[0:01.200–0:02.600 本 P 站方字幕·en] TEXT',
    );
  });

  test(
    'only nonempty ASR counts, partial minute survives retry without recharging',
    () async {
      final cache = <String, dynamic>{};
      final errors = <Object>[];
      final saved = <int>[];
      var reads = 0;
      const gaps = [
        (start: 1000, end: 6000),
        (start: 7000, end: 15000),
        (start: 20000, end: 33000),
        (start: 34000, end: 40000),
        (start: 45000, end: 50000),
      ];
      Future<({String words, String notes, int transcribed})> run() =>
          collectVideoDialogue(
            local: true,
            cues: const [VideoSubtitle(0, 1, '开头', language: 'zh')],
            gaps: gaps,
            canDecode: true,
            cache: cache,
            checkpoint: () async {
              saved.add(cache.length);
            },
            readAudio: (gap) async {
              reads++;
              return switch (gap.start) {
                1000 => {'state': 'silence'},
                7000 => {'state': 'noTrack'},
                20000 || 34000 => {
                  'state': 'wav',
                  'wav': Uint8List.fromList([gap.start ~/ 1000]),
                },
                _ => throw StateError('decode failed'),
              };
            },
            transcribe: (wav) async => wav[0] == 20 ? '   ' : '实际听到的词',
            reportError: (_, e) => errors.add(e),
          );
      final first = await run();
      expect(first.transcribed, 1);
      expect(first.words, contains('[0:34–0:40 音轨转写·逐句时间未知] 实际听到的词'));
      expect(first.notes, contains('静音'));
      expect(first.notes, contains('无音轨'));
      expect(first.notes, contains('未识别到文字'));
      expect(first.notes, contains('转写或解码失败'));
      expect(saved, [1, 2, 3, 4]);
      expect(await run(), first);
      expect(reads, 6);
      expect(errors, hasLength(2));
    },
  );

  test(
    'gallery reads embedded text before audio and crops only the requested subtitle interval',
    () async {
      final host =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final gaps = <(int, int)>[];
      final strips = <(int, int)>[];
      final calls = <String>[];
      host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'begin':
            return 'local';
          case 'duration':
            return 32000;
          case 'embeddedSubtitles':
            return {
              'language': 'zh',
              'cues': [
                {'start': 0, 'end': 15000, 'text': '原片第一句'},
                {'start': 20000, 'end': 32000, 'text': '原片第二句'},
              ],
            };
          case 'audio':
            gaps.add((
              call.arguments['start'] as int,
              call.arguments['end'] as int,
            ));
            return {'state': 'noTrack'};
          case 'subtitleStrip':
            strips.add((
              call.arguments['start'] as int,
              call.arguments['end'] as int,
            ));
            return {};
          case 'frames':
            throw PlatformException(code: 'stop_before_model');
          default:
            return null;
        }
      });
      addTearDown(
        () => host.setMockMethodCallHandler(WifiVideoClient.channel, null),
      );
      for (final note in ['', '第26秒字幕写了什么']) {
        final reader = await VideoReader.begin(
          localUri: 'content://fixture/video',
        );
        try {
          const part = VideoPart(1, 0, '相册', 32);
          await expectLater(
            reader.read(
              const VideoListing('local', '无声字幕短片', [part], 1),
              part,
              note,
              false,
              (_) {},
              local: true,
            ),
            throwsA(
              isA<PlatformException>().having(
                (e) => e.code,
                'test stop',
                'stop_before_model',
              ),
            ),
          );
        } finally {
          await reader.close();
        }
      }
      expect(gaps, [(15000, 20000), (15000, 20000)]);
      expect(strips, [(23500, 28501)]);
      expect(calls, isNot(contains('request')));
    },
  );
}
