import 'dart:convert';
import 'dart:io';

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
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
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

  const island = SemanticToolRoute(kind: 'island', available: true, multiStep: true);
  const withdrawn = '别核对山谷最近一竿';
  const factsQuestion = '山谷里的草莓浇了吗，是你浇的吗';
  for (final (question, route) in const [
    (withdrawn, SemanticToolRoute(kind: 'game_record', available: true)),
    (factsQuestion, island),
    ('好，再去查查', island),
    ('我说的是山谷，不是鱼缸岛', island),
    ('查错了，不是鱼缸岛，是山谷', island),
    ('帮我查山谷最新鱼获', island),
    ('是查拉拉米山谷', island),
    ('是查拉拉米山谷', SemanticToolRoute(kind: 'island', available: true, uncertain: true)),
    ('是查山谷的', SemanticToolRoute(available: true)),
    ('好，再去查查', SemanticToolRoute()),
  ]) {
    final declined = question == withdrawn;
    test(declined ? 'R29.7.13 已有上轮山谷话题，本轮拒绝优先于记录预判' :
        'R29.7.2 山谷续问 $question 预判 ${route.available ? route.kind : "缺失"} 歧义=${route.uncertain} 只读原来源', () async {
      final root = await Directory.systemTemp.createTemp('game-route-');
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
      final offered = <String>[];
      var sawUnbound = false;
      final client = DeepSeekClient(
        secureConfig: secure,
        client: MockClient((_) async => http.Response('{}', 503)),
        streamClientFactory: () => MockClient((request) async {
          final body = jsonDecode(request.body) as Map;
          for (final tool in body['tools'] as List? ?? const []) {
            offered.add(tool['function']['name'] as String);
          }
          final unbound = jsonEncode(body['messages'])
              .contains(const FishingFailure('unbound').message);
          sawUnbound = sawUnbound || unbound;
          final helper = (body['tools'] as List? ?? const []).isEmpty &&
              (body.containsKey('max_tokens') || body.containsKey('max_completion_tokens'));
          final delta = {'content': unbound ? '「要先确认绑定，我还没查到。」' :
              declined && !helper ? '「好，那就不看了。」' : '{}'};
          final frame = jsonEncode({'choices': [{'delta': delta, 'finish_reason': 'stop'}]});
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
      await db.insertMessage(ChatMessage(id: 'prior-user', role: 'user',
          content: '拉拉米山谷最近一竿是什么？', createdAt: now.subtract(const Duration(minutes: 2))));
      await db.insertMessage(ChatMessage(id: 'prior-answer', role: 'assistant',
          content: '「暂时没查到。」', createdAt: now.subtract(const Duration(minutes: 1))));
      if (!route.available) {
        // A cancelled correction must not replace the last completed subject.
        final interrupted = await db.createGenerationTurn(
          user: ChatMessage(id: 'cancelled', role: 'user', content: '是查鱼缸岛的',
              createdAt: now.subtract(const Duration(seconds: 20))),
          assistantMessageId: 'unused', model: 'fixture-first', reasoningEffort: 'high',
        );
        expect(await db.cancelGenerationJobByUser(interrupted.id), isTrue);
        expect(await db.messageById('cancelled'), isNull);
      }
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
      expect(replayed?.multiStep, route.multiStep);
      expect(replayed?.uncertain, route.uncertain);
      final outcomes = await (await db.database).query('agent_tool_outcomes', columns: ['tool_id', 'status']);
      if (declined) {
        expect(outcomes, isEmpty);
        expect(offered, isNot(contains('valley_latest_fishing')));
        expect(sawUnbound, isFalse, reason: '拒读不应生成或注入山谷未绑定回执');
      } else {
        expect(outcomes, [{
          'tool_id': question == factsQuestion ? 'valley.saved_facts' : 'valley.latest_fishing',
          'status': 'no_result',
        }]);
        expect(offered, isEmpty, reason: '有明确来源，不应另开岛上行动或游戏选择');
        expect(sawUnbound, isTrue, reason: '正文必须收到本轮未绑定的真实结果');
      }
      expect((await db.messageById('u'))?.content, question);
    });
  }
}
