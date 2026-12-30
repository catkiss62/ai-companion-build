import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/agent/turn_task_intent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/ai/nsfw_context_router.dart';
import 'package:ai_companion_localfirst/core/ai/playful_self_judge.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/model_dialogue/model_dialogue_repository.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('R29.7.7 暂离且尚无归档的对谈，摘要不回填末尾发言，明确要原话仍可读取', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    const id = 'view-check';
    const line = '仅存在于发言中的蓝色玻璃球';
    await db.setSetting('${ModelDialogueRepository.roomPrefix}$id', jsonEncode({
      'version': 1, 'id': id, 'status': 'paused', 'title': '阅读范围', 'topic': '收藏',
    }));
    await db.setSetting('${ModelDialogueRepository.messagePrefix}$id:1', jsonEncode({
      'id': 'line', 'room_id': id, 'sequence': 1, 'speaker': 'deepseek',
      'text': line, 'model': 'fixture', 'created_at': 1700000000000,
    }));
    final runner = AgentToolRunner(db: db, android: AndroidBridge.instance);
    Future<AgentToolResult> read(String text, String view) async {
      final plan = AgentToolPlan(calls: [
        AgentToolCall(toolId: 'room_history.read', reasonTag: 'semantic_room_recall',
            arguments: {'kind': 'model_dialogue', 'room_id': id, 'view': view}),
      ]);
      return (await runner.runPlan(plan, latestUserText: text, userMessageId: 'ask',
          requireExplicitRoomTarget: true)).single;
    }
    for (final text in ['查看模型对谈摘要，不要读取原文', '查看模型对谈，只要摘要']) {
      final result = await read(text, 'transcript');
      expect(result.status, AgentToolStatus.succeeded);
      expect(result.promptData, contains('"view":"summary"'));
      expect(result.promptData, contains('"message_count":1'));
      expect(result.promptData, isNot(contains(line)));
    }
    final original = await read('查看模型对谈，给我原话，不要摘要', 'summary');
    expect(original.promptData, contains(line));
    expect((await read('不用查模型对谈', 'transcript')).status, AgentToolStatus.blocked);
  });

  const memory = '请查一下长期记忆里我喜欢的颜色';
  const none = SemanticToolRoute(available: true);
  for (final (question, route) in const [
    (memory, none),
    (memory, SemanticToolRoute(kind: 'web', available: true, singleRead: true)),
    ('你的记忆不错，继续聊吧', none),
    ('不用查，聊聊记忆', none),
  ]) {
    test('R29.7.3 $question 预判 ${route.kind}', () async {
      final lookup = question == memory;
      final root = await Directory.systemTemp.createTemp('read-route-');
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root.path);
      const channel = MethodChannel('ai_companion/system');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        PathProviderPlatform.instance = previousPaths;
        await root.delete(recursive: true);
      });
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      FlutterSecureStorage.setMockInitialValues({
        'deepseek_api_key': 'fixture',
        'chat_api_provider': 'deepseek',
      });
      final secure = SecureConfig.forTesting(const FlutterSecureStorage());
      final menus = <List<String>>[];
      var issued = false;
      final client = DeepSeekClient(
        secureConfig: secure,
        client: MockClient((_) async => http.Response('{}', 503)),
        streamClientFactory: () => MockClient((request) async {
          final body = jsonDecode(request.body) as Map;
          final names = [
            for (final tool in body['tools'] as List? ?? const [])
              tool['function']['name'] as String,
          ];
          if (names.isNotEmpty) menus.add(names);
          // Only issue the native call if it was actually offered this round.
          final ask = lookup && !issued && names.contains('memory_search');
          if (ask) issued = true;
          final helper = names.isEmpty &&
              (body.containsKey('max_tokens') || body.containsKey('max_completion_tokens'));
          final delta = ask
              ? {'tool_calls': [
                  {
                    'index': 0,
                    'id': 'lookup',
                    'type': 'function',
                    'function': {
                      'name': 'memory_search',
                      'arguments': jsonEncode({'query': '喜欢的颜色'}),
                    },
                  },
                ]}
              : {'content': helper ? '{}' : lookup ? '「还没找到记录。」' : '「好呀。」'};
          final frame = jsonEncode({
            'choices': [{'delta': delta, 'finish_reason': ask ? 'tool_calls' : 'stop'}],
          });
          return http.Response.bytes(
            utf8.encode('data: $frame\n\ndata: [DONE]\n\n'), 200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          );
        }),
        jsonClientFactory: () => MockClient((_) async => http.Response(
          jsonEncode({'choices': [{'message': {'content': '{}'}, 'finish_reason': 'stop'}]}), 200,
        )),
      );
      addTearDown(client.close);
      await db.tryAcquireLocalLease('chat_turn_lease');
      addTearDown(() async {
        await db.releaseLocalLease('chat_turn_lease');
      });

      final now = DateTime.now();
      final job = await db.createGenerationTurn(
        user: ChatMessage(id: 'u', role: 'user', content: question, createdAt: now),
        assistantMessageId: 'a', model: 'fixture-first', reasoningEffort: 'high',
      );
      final source = (await ConversationSourceStore.captureMessage(await db.database, 'u'))!;
      final identity = {'turn_id': 'u', 'source_key': '${source.contentHash}:${source.revision}'};
      await db.setSettingsAtomically({
        'nsfw_route_turn_id': 'u',
        'nsfw_route_source_key_v2': identity['source_key']!,
        'route_tool_intent_v1': jsonEncode({...identity, 'route': route.toJson()}),
        'route_task_intent_v1': jsonEncode({...identity,
          'intent': const TurnTaskIntent(available: true).toJson()}),
      });
      final offline = JevDecisionGateway(enabledReader: () async => false);
      SemanticToolRoute? replayed;
      final result = await DurableGenerationRunner(
        db: db, client: client,
        secureConfig: secure,
        nsfwRouter: NsfwContextRouter(db: db, client: client, jevGateway: offline),
        selfJudge: PlayfulSelfJudge(client: client, jevGateway: offline,
            fallbackClassifier: (_, __) async => null),
      ).run(job, onNsfwRoute: (decision) {
        replayed = decision.toolRoute;
      }).timeout(const Duration(seconds: 25));
      expect(result.status, 'completed', reason: result.error?.toString());
      expect(replayed?.kind, route.kind);
      expect(replayed?.available, route.available);
      expect(replayed?.singleRead, route.singleRead);
      final outcomes = await (await db.database).query(
        'agent_tool_outcomes', columns: ['tool_id', 'status'],
      );
      if (lookup) {
        expect(menus, isNotEmpty);
        expect(menus.first, contains('memory_search'));
        expect(menus.expand((menu) => menu), isNot(contains('public_web_search')));
        expect(outcomes, [{'tool_id': 'memory.search', 'status': 'succeeded'}]);
      } else {
        // Chat may still offer the writer's optional agent_request entry.
        expect(menus.expand((menu) => menu), everyElement('agent_request'));
        expect(await db.getSetting('agent_v2_last_planning_rounds') ?? '0', '0');
        expect(outcomes, isEmpty);
      }
      expect((await db.messageById('u'))?.content, question);
    });
  }
}
