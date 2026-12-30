import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/agent/turn_task_intent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/ai/nsfw_context_router.dart';
import 'package:ai_companion_localfirst/core/ai/playful_self_judge.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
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

  const workId = '1c51b7ea502a479b93cb80bc';
  const requestId = 'before-this-turn';
  const stop = TurnTaskIntent(
    available: true, creativeAction: 'stop', workTargetKind: 'existing',
    workId: workId, requestId: requestId,
  );
  const none = TurnTaskIntent(available: true);
  const make = '请帮我新做一个独立的星空贺卡网页作品。';
  const chat = '今天心情真好。';
  const controlEdit = '请给《星空贺卡》加个暂停键。';
  const explicitStop = '请停止制作《星空贺卡》。';
  for (final (question, intent, deep) in const [
    ('不要停止制作《星空贺卡》，让它继续做。', stop, false),
    ('贺卡《星空贺卡》不用做修改。', stop, false),
    ('贺卡《星空贺卡》不要再做修改。', stop, true),
    ('你觉得《星空贺卡》怎么样？只评价一下。', stop, false),
    (controlEdit, none, true),
    (controlEdit, stop, true),
    (explicitStop, stop, false),
    (make, none, true),
    (make, none, false),
    (chat, none, false),
  ]) {
    test('R29.7.4 $question 深度 $deep 预判 ${intent.creativeAction}', () async {
      final editingControl = question == controlEdit;
      final stopping = question == explicitStop;
      final hasWork = intent.creativeAction == 'stop' || editingControl;
      final submit = question == make && deep;
      final root = await Directory.systemTemp.createTemp('action-route-');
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
          // Even a literal quote that omits a preceding negation cannot
          // authorize a stop, should an incorrect menu still expose it.
          final tool = hasWork ? 'creative_work_stop' : 'creative_work_commission';
          // Simulate a planner returning stop even when only a revision
          // is offered. The action still has to pass the real execution path.
          final ask = (hasWork || submit) && !issued &&
              (names.contains(tool) || (editingControl && names.contains('creative_work_commission')));
          if (ask) issued = true;
          final helper = names.isEmpty &&
              (body.containsKey('max_tokens') || body.containsKey('max_completion_tokens'));
          final delta = ask
              ? {'tool_calls': [
                  {
                    'index': 0,
                    'id': 'fixture-action',
                    'type': 'function',
                    'function': {
                      'name': tool,
                      'arguments': jsonEncode(hasWork ? {
                        'work_id': workId,
                        'request_quote': question.substring(question.startsWith('不要') ? 2 : 0),
                      } : {
                        'target_kind': 'new_work',
                        'brief': '制作一个独立星空贺卡网页。',
                        'request_quote': question,
                      }),
                    },
                  },
                ]}
              : {'content': helper ? '{}' : '「好呀。」'};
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
      final works = CreativeStore(db);
      await db.setSetting('deep_thinking_enabled', deep ? '1' : '0');
      if (hasWork) {
        // A visible active target with the exact request id in the cached
        // classification. A stale or missing target would hide the regression.
        await db.setSetting(CreativeStore.key(workId), jsonEncode({
          'schema': 1, 'id': workId, 'request_id': requestId,
          'origin': 'commission', 'visibility': 'shared', 'status': 'queued',
          'title': '星空贺卡', 'brief': '制作星空贺卡', 'message_id': 'prior-reply',
          'updated': now.millisecondsSinceEpoch, 'versions': [],
        }));
        expect((await works.list(pendingOnly: true)).single['request_id'], requestId);
      }
      const route = SemanticToolRoute(available: true);
      final job = await db.createGenerationTurn(
        user: ChatMessage(id: 'u', role: 'user', content: question, createdAt: now),
        assistantMessageId: 'a', model: 'fixture-first', reasoningEffort: 'high', deepThinking: deep,
      );
      final source = (await ConversationSourceStore.captureMessage(await db.database, 'u'))!;
      final identity = {'turn_id': 'u', 'source_key': '${source.contentHash}:${source.revision}'};
      await db.setSettingsAtomically({
        'nsfw_route_turn_id': 'u',
        'nsfw_route_source_key_v2': identity['source_key']!,
        'route_tool_intent_v1': jsonEncode({...identity, 'route': route.toJson()}),
        'route_task_intent_v1': jsonEncode({...identity,
          'intent': intent.toJson()}),
      });
      final offline = JevDecisionGateway(enabledReader: () async => false);
      TurnTaskIntent? replayed;
      final result = await DurableGenerationRunner(
        db: db, client: client,
        secureConfig: secure,
        nsfwRouter: NsfwContextRouter(db: db, client: client, jevGateway: offline),
        selfJudge: PlayfulSelfJudge(client: client, jevGateway: offline,
            fallbackClassifier: (_, __) async => null),
      ).run(job, onNsfwRoute: (decision) {
        replayed = decision.taskIntent;
      }).timeout(const Duration(seconds: 25));
      expect(result.status, 'completed', reason: result.error?.toString());
      expect(replayed?.available, isTrue);
      expect(replayed?.creativeAction, intent.creativeAction);
      expect(replayed?.workId, intent.workId);
      expect(job.deepThinking, deep);
      final offered = menus.expand((menu) => menu).toSet();
      if (editingControl) {
        expect(issued, isTrue);
        expect(offered, contains('creative_work_commission'));
        expect(offered, isNot(contains('creative_work_stop')));
      }
      if (question == make) {
        expect(offered.contains('creative_work_commission'), deep);
      }
      if (question == chat) {
        expect(offered, everyElement('agent_request'));
        expect(await db.getSetting('agent_v2_last_planning_rounds') ?? '0', '0');
      }
      // Check persisted effects, not just the generated message or menu.
      final all = await works.list(includePrivate: true);
      expect(all, hasLength(hasWork || submit ? 1 : 0));
      if (hasWork) {
        expect(all.single['status'], stopping ? 'paused' : 'queued');
        expect(all.single['request_id'], requestId);
        expect(all.single['id'], workId);
      }
      if (stopping) {
        expect(issued, isTrue);
        expect(all.single['preempt'], 'user_stop');
      }
      if (submit) {
        expect(issued, isTrue);
        expect(all.single['status'], 'queued');
        expect(all.single['creation_kind'], 'new');
        expect(all.single['user_message_id'], 'u');
        expect(all.single['request_quote'], question);
      }
      final written = await (await db.database).query(
        'agent_tool_outcomes', columns: ['tool_id', 'status'],
        where: 'tool_id IN (?, ?) AND status = ?',
        whereArgs: ['creative_work.stop', 'creative_work.commission', 'succeeded'],
      );
      if (stopping) {
        expect(written.single['tool_id'], 'creative_work.stop');
      } else if (submit) {
        expect(written.single['tool_id'], 'creative_work.commission');
      } else {
        expect(written, isEmpty);
      }
      expect((await db.messageById('u'))?.content, question);
    });
  }
}
