import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:ai_companion_localfirst/features/singing/singing_chat_records.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/singing_wave.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => '$root/cache';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'ordinary chat resolves segment replies on their original job and reads the real finished recording',
    () async {
      final dir = await Directory.systemTemp.createTemp('singing-chat-test-');
      databaseFactory = databaseFactoryFfi;
      await databaseFactory.setDatabasesPath(dir.path);
      final db = AppDatabase.instance;
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(dir.path);
      FlutterSecureStorage.setMockInitialValues({
        'deepseek_api_key': 'fixture',
      });
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const system = MethodChannel('ai_companion/system');
      messenger.setMockMethodCallHandler(
        system,
        (call) async => call.method == 'runtimeProcessEpoch' ? 'test' : null,
      );
      final service = SingingService.instance;
      final facts = <String>[];
      final submittedToolNames = <String>[];
      var singingCapability = false;
      final client = DeepSeekClient(
        streamClientFactory: () => MockClient((request) async {
          final body = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
          for (final tool in body['tools'] as List? ?? const []) {
            submittedToolNames.add(tool['function']['name'] as String);
          }
          for (final message in body['messages'] as List) {
            final content = message['content'];
            if (message['role'] == 'system' &&
                content is String &&
                content.contains('App 导入歌声模型后'))
              singingCapability = true;
            if (message['role'] == 'system' &&
                content is String &&
                content.contains('【App 唱歌记录】')) {
              facts.add(content);
            }
          }
          final delta = jsonEncode({
            'choices': [
              {
                'delta': {
                  'content':
                      facts.any((fact) => fact.contains('awaiting_segment'))
                      ? '「想唱哪一段？告诉我起止时间，也可以选整首。」'
                      : '「好呀。」',
                },
                'finish_reason': 'stop',
              },
            ],
          });
          return http.Response.bytes(
            utf8.encode('data: $delta\n\ndata: [DONE]\n\n'),
            200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          );
        }),
      );
      final chat = ChatController(
        db: db,
        client: client,
        externalRecoveryOrchestrator: true,
      );
      Future<void> send(
        String text,
        String id, {
        SingingRequest? panel,
        bool enqueue = true,
      }) async {
        facts.clear();
        submittedToolNames.clear();
        singingCapability = false;
        expect(
          await chat.sendText(
            text,
            requestedMessageId: id,
            singingRequest: enqueue
                ? panel ?? SingingRequest.parse(text)
                : null,
          ),
          isTrue,
          reason: chat.error,
        );
      }

      try {
        // Restore a paused job before the singleton starts, as on an App restart.
        // No model pack is installed, so this test can verify the choice without
        // making a live music request or invoking the Android renderer.
        final original = ChatMessage(
          id: 'segment-original',
          role: 'user',
          content: '只唱《晴窗》的副歌',
          createdAt: DateTime.now().subtract(const Duration(minutes: 1)),
        );
        final pending = SingingJob(
          id: SingingJob.idForRequest(original.id),
          requestId: original.id,
          attempt: '00000000-0000-0000-0000-000000000001',
          scope: '',
          title: '晴窗',
          createdAt: original.createdAt.millisecondsSinceEpoch,
          aCappella: false,
          status: 'awaiting_segment',
          segmentMode: 'chorus',
          pitchMode: 'octave',
        );
        await db.insertMessage(original);
        await db.setSetting(
          'singing_record_v1:${pending.id}',
          jsonEncode(pending.toMap()),
        );
        await service.initialize();
        await db.setSettingsAtomically({
          for (final key in [
            'tts_enabled',
            'auto_tts',
            'auto_memory',
            'cedar_toy_enabled',
            'daily_continuity_enabled',
            'post_turn_queue_enabled',
            'emotion_sound_enabled',
          ])
            key: '0',
        });
        await send('《晴窗》的副歌唱好了吗？', 'ask-segment');
        expect(facts.any((s) => s.contains('awaiting_segment')), isTrue);
        await send('可以', 'unsure-segment');
        expect(service.byId(pending.id)?.attempt, pending.attempt);
        expect(service.forRequest('unsure-segment'), isNull);
        expect(facts.any((s) => s.contains('awaiting_segment')), isTrue);
        await send('0:45 到 1:10', 'choose-segment');
        final chosen = service.forRequest('choose-segment')!;
        expect(chosen.id, pending.id);
        expect(chosen.segmentMode, 'custom');
        expect(chosen.segmentStartMs, 45000);
        expect(chosen.segmentEndMs, 70000);
        expect(chosen.pitchMode, 'octave');
        expect(chosen.attempt, isNot(pending.attempt));
        expect(
          facts.any((s) => s.contains('晴窗') && s.contains('[45000,70000]')),
          isTrue,
        );

        await send('唱一首《晨雾》', 'request');
        // Model submission is independent of the worker. Publish the final WAV
        // and row between two normal chat turns, as the native worker can do.
        final song = service.forRequest('request')!;
        final file = File(
          '${dir.path}/singing/songs/${song.id}.${song.attempt}.wav',
        );
        await file.parent.create(recursive: true);
        await file.writeAsBytes(testSingingWave());
        final finished = song.update(
          status: 'completed',
          stage: '已完成',
          durationMs: 100,
          outputPath: file.path,
          error: '',
        );
        await db.setSetting(
          'singing_record_v1:${song.id}',
          jsonEncode(finished.toMap()),
        );

        await send('不错，豪汀', 'feedback');
        expect(
          facts.any((s) => s.contains('晨雾') && s.contains('completed')),
          isTrue,
        );
        await file.delete();
        await send('刚才那首歌还能听吗', 'missing');
        expect(facts.any((s) => s.contains('本机没有可播放的成品文件')), isTrue);
        await send('我出门买菜了', 'unrelated');
        expect(facts, isEmpty);
        expect(singingCapability, isTrue);
        expect(submittedToolNames, isNotEmpty);

        // Re-check the actual final model input. A rejection deliberately
        // has no job, but must keep its reason through the final refresh.
        await send('唱这条链接里的歌：https://music.163.com/playlist?id=123', 'bad-list');
        expect(facts.last, contains('请发单曲链接'));
        final refreshed = await SingingChatRecords(db).acknowledgement('bad-list');
        expect(refreshed.prompt, contains('请发单曲链接'));
        expect(submittedToolNames, isEmpty);
        expect(await db.getSetting('${AppDatabase.pendingSongPrefix}bad-list'), isNull);
        await send('唱 BV1234567890?p=1 P2', 'part-conflict');
        expect(facts.last, contains('只保留一个分 P'));
        expect(await db.getSetting('${AppDatabase.pendingSongPrefix}part-conflict'), isNull);

        // Submit the same Bilibili link text and structured request as the panel.
        // A missing installed pack is a real singing failure, never a web task.
        const link = 'https://www.bilibili.com/video/BV1234567890';
        const card = SingingRequest('', aCappella: false, sourceLink: link);
        await send(card.panelText, 'bili-panel', panel: card);
        expect(facts.last, contains('等待导入模型'));
        expect(submittedToolNames, isEmpty);

        // A recovered turn may already have a selected recording by the time
        // it enters ordinary generation. Bind precisely that receipt to its link.
        const id = 'resolved-bili-card';
        final linked = SingingJob(
          id: SingingJob.idForRequest(id),
          requestId: id,
          attempt: song.attempt,
          scope: '',
          title: '分享的歌曲',
          sourceLink: link,
          createdAt: DateTime.now().millisecondsSinceEpoch,
          aCappella: false,
          sourceTitle: '烂奇迹',
          status: 'running',
          stage: '正在准备音轨',
        );
        await db.setSetting(
          'singing_record_v1:${linked.id}',
          jsonEncode(linked.toMap()),
        );
        // Simulate recovery from the persisted receipt rather than a fresh submission.
        await send(card.panelText, id, enqueue: false);
        expect(
          facts.last,
          allOf(
            contains('点歌卡与以下任务一一对应'),
            contains(linked.id),
            contains('烂奇迹'),
            contains('正在准备音轨'),
          ),
        );
        expect(submittedToolNames, isEmpty);

        await send('看看这个网页有什么资料：$link', 'separate-web');
        expect(submittedToolNames, isNotEmpty);
        expect(facts, isEmpty);
      } finally {
        await chat.stopSpeech();
        chat.dispose();
        service.dispose();
        await db.setSetting('active_brain', '0');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        client.close();
        messenger.setMockMethodCallHandler(system, null);
        await db.closeForTesting();
        PathProviderPlatform.instance = previousPaths;
        await dir.delete(recursive: true);
      }
    },
  );
}
