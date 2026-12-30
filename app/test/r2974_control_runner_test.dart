import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/agent/turn_execution_store.dart';
import 'package:ai_companion_localfirst/core/agent/turn_task_intent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/ai/nsfw_context_router.dart';
import 'package:ai_companion_localfirst/core/ai/playful_self_judge.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_timed_play_task.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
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

  const game = 'fishing';
  const session = 'session-fishing';
  const restore = '只恢复这局游戏。';
  const restoreWithoutPlay = '只恢复这局游戏，不用玩半小时。';
  const omitted = '请暂停这局游戏。';
  for (final (question, operation) in const [
    ('你觉得这局的画面怎么样？只评价一下。', 'pause'),
    ('不要恢复这局游戏，也别再玩十分钟。', 'resume'),
    (restore, 'resume'),
    (restoreWithoutPlay, 'resume'),
    (omitted, 'pause'),
  ]) {
    test('R29.7.4 回放旧游戏目标 $operation · $question', () async {
      final resume = operation == 'resume';
      final review = question == omitted;
      final allowed = question == restore || question == restoreWithoutPlay || review;
      final initial = resume ? CedarActivityPhase.paused : CedarActivityPhase.active;
      final root = await Directory.systemTemp.createTemp('control-route-');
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
        'cedar_toy_token': 'offline-only',
      });
      final secure = SecureConfig.forTesting(const FlutterSecureStorage());
      var remoteAttempts = 0;
      var reviews = 0;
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
          // A bad tool choice must not revive a superseded control goal.
          final ask = !issued && names.contains('cedar_toy_manage_activity');
          if (ask) issued = true;
          final helper = names.isEmpty &&
              (body.containsKey('max_tokens') || body.containsKey('max_completion_tokens'));
          final delta = ask
              ? {'tool_calls': [
                  {
                    'index': 0, 'id': 'control', 'type': 'function',
                    'function': {
                      'name': 'cedar_toy_manage_activity',
                      'arguments': jsonEncode({'operation': operation, 'game': game}),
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
        jsonClientFactory: () => MockClient((request) async {
          var reply = '{}';
          if (request.body.contains('conflicting_intent')) {
            reviews++;
            if (review && request.body.contains(session)) {
              reply = jsonEncode({'task_game': 'pause', 'task_game_target': 'g0',
                'task_duration': 'none'});
            }
          }
          return http.Response(jsonEncode({'choices': [
            {'message': {'content': reply}, 'finish_reason': 'stop'},
          ]}), 200);
        }),
      );
      addTearDown(client.close);
      await db.tryAcquireLocalLease('chat_turn_lease');
      addTearDown(() async {
        await db.releaseLocalLease('chat_turn_lease');
      });

      final now = DateTime.now();
      final activity = CedarToyActivityStore(db);
      final before = CedarGameSession(
        id: session, gameId: game, gameTitle: '钓鱼', guide: '钓鱼指南',
        guideComplete: true, guideCheckedAt: now, mode: CedarParticipationMode.solo,
        phase: initial, updatedAt: now, lastAction: 'cast', lastOutcome: '钓到鲫鱼',
        pauseSource: resume ? 'local_pause' : '',
      );
      await db.setSettingsAtomically({
        'cedar_toy_enabled': '1',
        'cedar_toy_autonomy_enabled': '1',
        CedarToyActivityStore.userControlRevisionKey: 'before',
        ...CedarToyActivityStore.stateSettingValues(CedarToyActivityState(
          activeGameId: game, sessions: {game: before}, updatedAt: now,
        )),
      });
      expect((await activity.loadState()).activeSession?.phase, initial);
      final job = await db.createGenerationTurn(
        user: ChatMessage(id: 'u', role: 'user', content: question, createdAt: now),
        assistantMessageId: 'a', model: 'fixture-first', reasoningEffort: 'high',
      );
      final source = (await ConversationSourceStore.captureMessage(await db.database, 'u'))!;
      final identity = {'turn_id': 'u', 'source_key': '${source.contentHash}:${source.revision}'};
      final intent = review ? const TurnTaskIntent(available: true) : TurnTaskIntent(
        available: true, gameAction: operation, sessionId: session, gameId: game,
        durationText: question == restoreWithoutPlay ? '半小时' : resume && !allowed ? '十分钟' : '',
        minutes: question == restoreWithoutPlay ? 30 : resume && !allowed ? 10 : 0,
      );
      // Old schema-2 saves could authorize resume, play and a timer in
      // one turn. Seed them directly so the test survives changes to goals().
      final legacy = [
        if (review)
          const TurnTaskGoal(turnId: 'u', slot: TurnEffectSlot.creativeCommission,
            description: '原作品目标', target: {'target_kind': 'new_work'})
        else
          TurnTaskGoal(turnId: 'u', slot: TurnEffectSlot.cedarControl,
            description: '原游戏控制', target: {
              'operation': operation, 'game_id': game, 'session_id': session,
            }),
        if (resume) ...[
          const TurnTaskGoal(turnId: 'u', slot: TurnEffectSlot.cedarForegroundWrite,
            description: '旧推进目标', target: {'game_id': game}),
          TurnTaskGoal(turnId: 'u', slot: TurnEffectSlot.cedarTimedRegistration,
            description: '旧计时目标', durationText: question == restoreWithoutPlay ? '半小时' : '十分钟',
            minutes: question == restoreWithoutPlay ? 30 : 10,
            target: {'game_id': game, 'user_control_revision': 'before'}),
        ],
      ];
      const route = SemanticToolRoute(available: true);
      await db.setSettingsAtomically({
        'nsfw_route_turn_id': 'u',
        'nsfw_route_source_key_v2': identity['source_key']!,
        'route_tool_intent_v1': jsonEncode({...identity, 'route': route.toJson()}),
        'route_task_intent_v1': jsonEncode({...identity, 'intent': intent.toJson()}),
        'cedar_route_certain_v1': '1',
        'cedar_route_intent_v1': resume ? 'act_now' : 'chat',
        '${TurnExecutionStore.goalPrefix}u': jsonEncode({
          'schema': 2, 'user_source': source.toJson(),
          'goals': [for (final g in legacy) g.toJson()],
        }),
      });
      final offline = JevDecisionGateway(enabledReader: () async => false);
      TurnTaskIntent? replayed;
      final result = await DurableGenerationRunner(
        db: db, client: client,
        secureConfig: secure,
        cedarClientFactory: (_) {
          remoteAttempts++;
          throw StateError('Session control must stay local');
        },
        nsfwRouter: NsfwContextRouter(db: db, client: client, jevGateway: offline),
        selfJudge: PlayfulSelfJudge(client: client, jevGateway: offline,
            fallbackClassifier: (_, __) async => null),
      ).run(job, onNsfwRoute: (decision) {
        replayed = decision.taskIntent;
      }).timeout(const Duration(seconds: 25));
      expect(result.status, 'completed', reason: result.error?.toString());
      expect(result.notice ?? '', isNot(contains('定时任务未登记')));
      expect(replayed?.available, isTrue);
      expect(replayed?.gameAction, intent.gameAction);
      expect(replayed?.sessionId, intent.sessionId);
      expect(reviews, review ? 1 : 0);
      expect(replayed?.minutes, intent.minutes);
      final after = (await activity.loadState()).activeSession!;
      expect(after.id, session);
      expect(after.phase, review ? CedarActivityPhase.paused : allowed ? CedarActivityPhase.active : initial);
      expect(after.lastAction, before.lastAction);
      expect(after.lastOutcome, before.lastOutcome);
      expect(after.events, isEmpty);
      final effects = TurnExecutionStore(db);
      final receipt = await effects.readEffect('u', TurnEffectSlot.cedarControl);
      if (allowed) {
        expect(receipt?.committed, isTrue);
        expect(receipt?.result['operation'], operation);
        expect(receipt?.result['sessionId'], session);
        expect(receipt?.result['gameId'], game);
      } else {
        expect(receipt, isNull);
        expect(await db.getSetting(CedarToyActivityStore.userControlRevisionKey), 'before');
      }
      expect(remoteAttempts, 0);
      expect(await effects.readEffect('u', TurnEffectSlot.creativeCommission), isNull);
      expect(await effects.remoteHistory('u'), isEmpty);
      expect(await effects.readEffect('u', TurnEffectSlot.cedarTimedRegistration), isNull);
      expect(await db.getSetting(CedarTimedPlayTaskStore.pendingKey) ?? '', isEmpty);
      expect(await db.getSetting(CedarTimedPlayTaskStore.activeKey) ?? '', isEmpty);
    });
  }
}
