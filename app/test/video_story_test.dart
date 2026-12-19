import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:ai_companion_localfirst/features/video/video_story.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('跨组长片压缩后仍有开头、结尾和每段原文，按时序分配空间', () {
    final minutes = [
      for (var i = 0; i < 30; i++)
        '画面$i/船上交接钥匙${"海浪🐳" * 200}末尾$i/',
    ];
    final source = [
      for (var i = 0; i < 30; i++)
        '来源：[$i:04–$i:59 音轨转写·逐句时间未知] 角色$i/${i == 4 ? "船长" : "对白" * 400}收尾$i/\n画面采样（毫秒）：123456',
    ];
    final body = VideoStory.material(minutes, source, '合并后的文字');
    expect(body, contains('合并后的文字'));
    expect(body, contains('角色4/船长收尾4/'));
    expect(body, isNot(contains('123456')));
    expect(body, isNot(contains('\uFFFD')));
    expect(body.runes.length, lessThan(9200));
    for (var i = 0; i < 30; i++) {
      expect(body, contains('画面$i/'));
      expect(body, contains('末尾$i/'));
      expect(body, contains('角色$i/'));
      expect(body, contains('收尾$i/'));
    }
    expect(VideoStory.history([]), isEmpty);
    expect(VideoStory.material(['静默镜头'], [], '静默镜头'),
        isNot(contains('音轨原文')));
  });

  test('压缩与首尾摘录都漏掉段落中间的同一句时，保留各自的说话对象', () {
    final gap = '草地' * 2000;
    final notes = [
      '${gap}小鸟的纸条「雨停之前别走远」$gap',
      '${gap}无关镜头「雨停之后再回家」$gap',
      '${gap}邮差对白“雨停之前别走远”$gap',
    ];
    final result = VideoStory.material(notes, [], '雨天寻人');
    expect(result, contains('小鸟的纸条「雨停之前别走远」'));
    expect(result, contains('邮差对白“雨停之前别走远”'));
    expect(result, isNot(contains('雨停之后再回家')));
  });

  test('三段画面、对白和角色互换在同一组请求中关联，断点仅补整片总结', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final dir = await Directory.systemTemp.createTemp('story-video-');
    await databaseFactory.setDatabasesPath(dir.path);
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test'});
    final host = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    final prompts = <String>[];
    final systems = <String>[];
    final focuses = <int?>[];
    var duration = 150000;
    final observations = [
      '0:07 小鸟给邮差看纸条「等我回来」。',
      '1:32 暴风雨后邮差被困树上。',
      '2:14 邮差向小鸟举起同一句纸条。',
      '开头和结尾互换了等候的人。',
    ];
    host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'begin':
          return 'clip';
        case 'duration':
          return duration;
        case 'embeddedSubtitles':
          return {'cues': [
            {'start': 0, 'end': 60, 'text': '不要走远'},
            {'start': 60, 'end': 120, 'text': '今晚有风暴'},
            {'start': 120, 'end': 150, 'text': '风停了'},
          ]};
        case 'frames':
          focuses.add(call.arguments['focus'] as int?);
          return {
            'times': [call.arguments['start'] as int],
            'images': [Uint8List.fromList([1])],
          };
        case 'request':
          final request = jsonDecode(utf8.decode(call.arguments['body'] as Uint8List));
          final messages = request['messages'] as List;
          systems.add(messages.first['content'] as String);
          prompts.add(messages.last['content'][0]['text'] as String);
          return {
            'status': 200, 'location': '',
            'body': Uint8List.fromList(utf8.encode(jsonEncode({
              'choices': [
                {'finish_reason': 'stop', 'message': {
                  'content': jsonEncode({'summary': observations[prompts.length <= 3 ? prompts.length-1 : 3]}),
                }},
              ],
            }))),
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
    const part = VideoPart(1, 1, '纸条', 150);
    const video = VideoListing('local', '纸条', [part], 1);
    Map<String, dynamic> checkpoint = {};
    Future<VideoReading> run() async {
      final reader = await VideoReader.begin(localUri: 'content://test/clip');
      try {
        return await reader.read(video, part, '留意7秒和二分十四', false, (_) {},
            local: true, checkpoint: checkpoint,
            save: (data) async { checkpoint = data; });
      } finally {
        await reader.close();
      }
    }
    final first = await run();
    expect(focuses, [7000, null, 134000]);
    expect(prompts, hasLength(4));
    expect(prompts.first, isNot(contains('前情摘录')));
    expect(prompts[1], contains(observations.first));
    expect(prompts[2], contains(observations.first));
    expect(prompts[2], contains(observations[1]));
    expect(first.segments.last, isNot(contains(observations.first)));
    expect(systems.last, contains('跨时段'));
    expect(prompts.last, contains('今晚有风暴'));
    expect(prompts.last, contains(observations[2]));
    expect(prompts.last, isNot(contains('画面采样（毫秒）')));
    expect(first.reply, observations.last);
    final before = prompts.last;
    calls.clear();
    final resumed = await run();
    expect(prompts, hasLength(5));
    expect(prompts.last, before);
    expect(resumed.metrics, contains('字幕 3 条'));
    expect(calls, ['begin', 'duration', 'request', 'end']);
    duration = 149000;
    await expectLater(run(), throwsA(isA<PlatformException>()));
    expect(prompts, hasLength(5));
  });
}
