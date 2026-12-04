import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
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
    'ordinary feedback reads the finished recording after the earlier acknowledgement',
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
      final client = DeepSeekClient(
        streamClientFactory: () => MockClient((request) async {
          final body = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
          for (final message in body['messages'] as List) {
            final content = message['content'];
            if (message['role'] == 'system' &&
                content is String &&
                content.contains('【App 唱歌记录】')) {
              facts.add(content);
            }
          }
          final delta = jsonEncode({
            'choices': [
              {
                'delta': {'content': '「好呀。」'},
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
      Future<void> send(String text, String id) async {
        facts.clear();
        expect(
          await chat.sendText(
            text,
            requestedMessageId: id,
            singingRequest: SingingRequest.parse(text),
          ),
          isTrue,
          reason: chat.error,
        );
      }

      try {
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
        await send('唱一首《晨雾》', 'request');
        // Model submission is independent of the worker. Publish the final WAV
        // and row between two normal chat turns, as the native worker can do.
        final song = service.jobs.single;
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
