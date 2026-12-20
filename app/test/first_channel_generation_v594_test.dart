import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/memory/local_semantic_index.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/core/reference/world_book_history_policy.dart';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/app_delivery_writer.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/playful_self_judge.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/generation_job.dart';
import 'package:ai_companion_localfirst/core/personality/playful_form_state.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override Future<String?> getApplicationSupportPath() async => path;
  @override Future<String?> getTemporaryPath() async => path;
}

http.Response _events(Map<String, Object?> delta, {String? finish = 'stop', String? tail}) {
  final json = jsonEncode({
    'choices': [{'delta': delta, 'finish_reason': finish}],
    'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
  });
  return http.Response.bytes(
    utf8.encode('data: $json\n\n${tail ?? 'data: [DONE]\n\n'}'),
    200, headers: {'content-type':'text/event-stream; charset=utf-8'},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  for (final usePlan in [false, true]) {
    test('delivery snapshots first profile before saving other settings, plan=$usePlan', () async {
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final secure = SecureConfig.instance;
      await secure.writeChatProvider(ChatApiProvider.deepSeek);
      await secure.saveFirstProfile('first-before', usePlan
          ? ChatApiProvider.aiWangYouEndpoint
          : 'https://first-before.invalid/v1/chat/completions');
      if (usePlan) {
        // An endpoint alone must never turn an explicit first-channel
        // selection into the relay or bypass the subscription.
        await const FirstChannelPlan(enabled:true, apiKey:'plan-key', model:'plan-id').save(secure);
      }
      final calls = <String>[];
      final client = DeepSeekClient(secureConfig:secure, streamClientFactory:() => MockClient((r) async {
        final body = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
        final matches = r.headers['authorization'] == (usePlan ? 'Bearer plan-key' : 'Bearer first-before');
        calls.add('${r.url.host} ${body['model']} $matches');
        return _events({'content':'「我在听。」'});
      }));
      addTearDown(client.close);
      final result = await writeAppDelivery(
        db:db, client:client, model:DeepSeekModelProfile.flash,
        messages:const [{'role':'user','content':'在吗'}], current:() async => true,
        lane:'creative_delivery', executionId:'fixture',
        onAttempt:() async {
          await secure.saveFirstProfile('first-after', 'https://first-after.invalid/v1/chat/completions');
          await secure.writeChatProvider(ChatApiProvider.aiWangYouGemini);
        },
      );
      final expectedModel = usePlan ? 'plan-id' : DeepSeekModelProfile.flash.apiName;
      final host = usePlan ? 'api.minimax.cn' : 'first-before.invalid';
      expect(calls, ['$host $expectedModel true']);
      expect(result.model, expectedModel);
    });
  }

  for (final scenario in [
    'roleplay_ok', 'roleplay_draft',
    'manual_plan', 'plan_to_official', 'plan_draft', 'second_draft',
    'third_after_plan', 'tool_eof', 'tool_bad_tail', 'tool_done_partial', 'thought_eof',
  ]) {
    test('first-channel durable generation / $scenario', () async {
      final root = await Directory.systemTemp.createTemp('first-generation-');
      final paths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root.path);
      const bridge = MethodChannel('ai_companion/system');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(bridge,
          (call) async => call.method == 'runtimeProcessEpoch' ? 'fixture-process' : null);
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      FlutterSecureStorage.setMockInitialValues({});
      final secure = SecureConfig.forTesting(const FlutterSecureStorage());
      final roleplay = scenario.startsWith('roleplay_');
      var promptSawBook = false;
      final third = scenario == 'third_after_plan';
      final manual = scenario == 'manual_plan';
      final second = scenario == 'second_draft';
      final draft = scenario.endsWith('_draft');
      final interrupted = scenario.startsWith('tool_') || scenario == 'thought_eof';
      await secure.writeApiKey('official-fixture');
      await secure.writeEndpoint('https://official.invalid/v1/chat/completions');
      await const FirstChannelPlan(enabled: true, apiKey: 'plan-fixture', model: 'Plan-Selected').save(secure);
      if (manual || third) {
        await secure.writeThirdChannel(const ThirdChannelConfig(enabled: true, modelName: 'third-selected',
            baseUrl: 'https://third.invalid/v1', apiKey: 'third-fixture'));
      }
      if (manual || second) {
        await secure.writeChatProvider(ChatApiProvider.aiWangYouGemini);
        await secure.writeAiWangYouApiKey('second-fixture');
        await secure.writeAiWangYouEndpoint('https://second.invalid/v1/chat/completions');
        await secure.writeAiWangYouModel('second-selected');
      }

      final calls = <String>[];
      Future<http.Response> reply(http.Request request) async {
        if (request.url.path == '/health') return http.Response('{"status":"ok"}', 200);
        final body = jsonDecode(request.body) as Map;
        final host = request.url.host;
        if (host != 'third.invalid' &&
            (body.containsKey('max_tokens') || body.containsKey('max_completion_tokens'))) {
          return _events({'content':'{}'});
        }
        if (roleplay && jsonEncode(body['messages']).contains('AUDIT612_MAGIC_FOREST')) {
          promptSawBook = true;
        }
        calls.add(body['model'] as String);
        if (host == 'third.invalid') return _events({'content':'「我在听，继续聊。」'});
        if (third) return _events({'content':'内部规划已经结束。'});
        if (scenario == 'plan_to_official' && host == 'api.minimax.cn') {
          return http.Response('{"base_resp":{"status_code":2056}}', 429);
        }
        if (draft) {
          return _events({'content':'「窗外刚刚'}, finish: null, tail: 'data: {bad-json\n\n');
        }
        if (scenario == 'thought_eof') {
          return _events({'reasoning_content':'内部片段'}, finish: null, tail: '');
        }
        if (scenario.startsWith('tool_')) {
          return _events({
            'content':'不要把这段文字当作可确认的正文。',
            'tool_calls':[{'index':0, 'id':'partial', 'function':{
              'name':'agent_request','arguments':'{"goal":"未结束',
            }}],
          }, finish: null, tail: scenario == 'tool_eof' ? '' :
              scenario == 'tool_done_partial' ? null : 'data: {bad-json\n\n');
        }
        return _events({'content':'「我想先安静地看看窗外。」'});
      }

      final client = DeepSeekClient(secureConfig: secure,
        thirdClientFactory: () => ThirdChannelClient(clientFactory: () => MockClient(reply)),
        streamClientFactory: () => MockClient(reply),
        jsonClientFactory: () => MockClient((_) async => http.Response(jsonEncode({
          'choices': [{'message':{'content':'{}'}, 'finish_reason':'stop'}],
        }), 200)));
      final judge = PlayfulSelfJudge(client: client,
        jevGateway: JevDecisionGateway(enabledReader: () async => false),
        fallbackClassifier: (_, text) async => PlayfulSelfActivity.none);
      final runner = DurableGenerationRunner(db: db, client: client, secureConfig: secure, selfJudge: judge);
      try {
        await db.setSettingsAtomically({
          'deepseek_model':'current-official', 'tts_enabled':'0', 'auto_tts':'0',
          'emotion_sound_enabled':'0', 'cedar_toy_enabled':'0', 'post_turn_queue_enabled':'0',
          'daily_continuity_enabled':'0', 'memory_fading_enabled':'0', 'memory_consolidation_enabled':'0',
          'relationship_continuity_enabled':'0', 'personality_learning_enabled':'0',
        });
        await db.tryAcquireLocalLease('chat_turn_lease');
        final job = await db.createGenerationTurn(
          user: ChatMessage(id: 'u', role: 'user', createdAt: DateTime.now(),
            content: roleplay ? '我住在银叶城南街。' : third ? '帮我上网搜一下 REDMI K80 Ultra 的公开资料' : '继续聊吧'),
          assistantMessageId: 'a', model: 'job-official', reasoningEffort: 'high');
        // Keep only the router decision deterministic. All transport and
        // generation, draft and confirmation code below is production code.
        final source = (await ConversationSourceStore.captureMessage(await db.database, 'u'))!;
        await db.setSettingsAtomically({
          'nsfw_route_turn_id':'u',
          'nsfw_route_source_key_v2':'${source.contentHash}:${source.revision}',
        });
        if (roleplay) {
          await db.setSettingsAtomically({'reference_library_enabled':'1', 'post_turn_queue_enabled':'1'});
          final doc = await db.upsertReferenceDocument(id:'audit-card',name:'早场',kind:'roleplay',
            rawContent:'AUDIT612_MAGIC_FOREST', entryType:'roleplay',activationMode:'manual');
          await db.setWorldBookManualActive(doc,true);
        }
        if (manual) expect(await db.selectDeepSeekForGeneration(job.id), isTrue);
        final result = await runner.run(job).timeout(const Duration(seconds: 30));
        if (roleplay) {
          final before=await db.activeInteractionSession();
          final draftKind=result.status;
          final end=draft && result.status=='incomplete' ? await runner.confirmIncompleteDraft(job.id) : result;
          final message=await db.messageById('a');
          final saved=WorldBookTurnContext.decode(message?.worldBookContextJson ?? '');
          await db.setWorldBookManualActive('audit-card',false);
          final retained=WorldBookHistoryPolicy.withoutRoleplayTurns(await db.recentMessages(limit:6));
          final pending=await (await db.database).query('post_turn_jobs',where:'assistant_message_id = ?',whereArgs:['a']);

          FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only'});
          final sim=await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:false));
          var requests=0;
          Future<http.Response> handler(http.Request request)async{
            requests++;
            return http.Response.bytes(utf8.encode(jsonEncode({'choices':[{'message':{'content':jsonEncode({'memories':[
              {'kind':'user_profile','content':'用户住在银叶城南街','importance':.94,'confidence':.95,
               'subject_key':'user.home.location','semantic':'current_fact','actor':'user','owner':'user',
               'action':'append','user_evidence_quote':'我住在银叶城南街'}
            ]})},'finish_reason':'stop'}]})),200,headers:{'content-type':'application/json; charset=utf-8'});
          }
          final auditClient=DeepSeekClient(client:MockClient(handler),jsonClientFactory:()=>MockClient(handler),
            streamClientFactory:()=>MockClient(handler),runCostRecorder:(e)async{});
          try {
            await sim.setSettingsAtomically({'auto_memory':'1','personality_learning_enabled':'0',
              'memory_fading_enabled':'0','memory_consolidation_enabled':'0','daily_continuity_enabled':'0'});
            await sim.insertMessage((await db.messageById('u'))!);
            await sim.insertMessage(message!);
            await MemoryExtractor(db:sim,client:auditClient,desireEngine:DesireEngine(sim)).extractSimulationTurn(
              (await sim.messageById('u'))!,(await sim.messageById('a'))!);
            final rows=await sim.listMemories();
            final hits=await sim.relevantMemories('我住在银叶城南街吗',retrievalMode:'explicitRecall',recordRecall:false,promptAdmission:true);
            print('AUD3 carry=$scenario promptBook=$promptSawBook session=${before!=null} initial=$draftKind end=${end.status} savedBook=${saved.hasRoleplay} visible=${retained.any((m)=>m.id=="a")} pending=${pending.length} requests=$requests fact=${rows.any((m)=>m.content.contains("银叶城"))} hit=${hits.any((m)=>m.content.contains("银叶城"))}');
          }finally{auditClient.close();await sim.close();}
          expect(calls,isNotEmpty);
          return;
        }
        if (interrupted) {
          expect(result.status, 'failed', reason: '${result.error}');
          expect(calls, ['Plan-Selected']);
          expect(await db.messageById('a'), isNull);
          expect(await db.generationDraftSource(job.id), isNull);
          final failed = (await db.generationJobById(job.id))!;
          expect(failed.nextRetryAt, isNull);
          expect(failed.lastError, isNot(contains('未结束')));
          expect(await db.nextRecoverableGenerationJob(), isNull);
          return;
        }
        final expected = switch (scenario) {
          'plan_to_official' => 'job-official',
          'second_draft' => 'second-selected',
          'third_after_plan' => 'third-selected',
          _ => 'Plan-Selected',
        };
        if (draft) {
          expect(result.status, 'incomplete', reason: '${result.error}');
          expect(result.assistant!.model, expected);
          expect((await db.generationJobById(job.id))!.model, 'job-official');
          expect((await db.generationDraftSource(job.id))!.model, expected);
          expect(await db.messageById('a'), isNull);
          expect(await db.nextRecoverableGenerationJob(), isNull);
          // New settings must not relabel an earlier answer on confirmation.
          await const FirstChannelPlan().save(secure);
          await secure.writeAiWangYouModel('changed-after-draft');
          final confirmed = await runner.confirmIncompleteDraft(job.id);
          expect(confirmed.status, 'completed', reason: '${confirmed.error}');
          expect(await db.getSetting(GenerationReplySource.draftKey(job.id)), isNull);
        } else {
          expect(result.status, 'completed', reason: '${result.error}');
        }
        expect((await db.messageById('a'))!.model, expected);
        final route = jsonDecode((await db.getSetting('generation_final_route_v1'))!) as Map;
        expect(route['model'], expected);
        expect(route['contentIncluded'], isFalse);
        expect(jsonEncode(route), isNot(contains('-fixture')));
        if (manual) expect(route['reason'], 'manual_deepseek');
        if (expected == 'Plan-Selected') expect(route['provider'], FirstChannelPlan.provider);
        if (scenario == 'plan_to_official') expect(route['provider'], 'deepseek');
        expect(calls, [if (third || scenario == 'plan_to_official') 'Plan-Selected', expected]);
      } finally {
        client.close();
        messenger.setMockMethodCallHandler(bridge, null);
        await db.releaseLocalLease('chat_turn_lease');
        await db.closeForTesting();
        FlutterSecureStorage.setMockInitialValues({});
        PathProviderPlatform.instance = paths;
        if (await root.exists()) await root.delete(recursive: true);
      }
    });
  }
}
