import 'package:ai_companion_localfirst/core/illustration/illustration_client.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_job.dart';
import 'package:ai_companion_localfirst/core/illustration/illustration_cue.dart';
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

  const artCases={
    'art_yes':'帮我画一张海边的插画',
    'art_no':'不要画一张海边的插画',
    'art_cancel':'帮我画一张海边的插画，算了，取消',
    'art_discuss':'如果让你画一张海边的插画，你会怎么构图？',
    'art_only':'我只是想聊聊怎么画一张海边的插画',
    'art_veto':'帮我画一张海边的插画，先不要生成',
    'art_old':'上次你画给我的海边插画真好看',
    'art_style':'帮我画一张蓝钟花，使用成熟画风',
    'art_long':'帮我画一张蓝钟花，使用成熟画风',
  };
  for (final scenario in [
    ...artCases.keys,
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
      final artText=artCases[scenario];
      if(artText!=null){
        await secure.writeIllustration(const IllustrationConnection(baseUrl:'https://illustration.invalid',apiKey:'synthetic',enabled:true,autonomous:false));
        expect(await db.tryAcquireLocalLease('illustration_worker_lease_until'),isTrue);
        if(scenario=='art_long'){
          final at=DateTime.now().subtract(const Duration(minutes:2));
          await db.insertMessage(ChatMessage(id:'old_u',role:'user',content:List.filled(60,'我昨天说过海边的天气不错，').join(),createdAt:at));
          await db.insertMessage(ChatMessage(id:'old_a',role:'assistant',content:List.filled(70,'我也想和你一起看看那里的风景。').join(),createdAt:at.add(const Duration(seconds:1))));
        }
      }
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
        if(artText!=null){
          return _events({'content':scenario=='art_long'||scenario=='art_style'
            ?'「那我来构图。」<illustrate>花朵和沙滩</illustrate>':'「我们先聊聊构图，暂时不动笔。」'});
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
            content: artText ?? (third ? '帮我上网搜一下 REDMI K80 Ultra 的公开资料' : '继续聊吧')),
          assistantMessageId: 'a', model: 'job-official', reasoningEffort: 'high');
        // Keep only the router decision deterministic. All transport and
        // generation, draft and confirmation code below is production code.
        final source = (await ConversationSourceStore.captureMessage(await db.database, 'u'))!;
        await db.setSettingsAtomically({
          'nsfw_route_turn_id':'u',
          'nsfw_route_source_key_v2':'${source.contentHash}:${source.revision}',
        });
        if (manual) expect(await db.selectDeepSeekForGeneration(job.id), isTrue);
        final result = await runner.run(job).timeout(const Duration(seconds: 30));
        if(artText!=null){
          final key=IllustrationJob.keyFor(IllustrationSource.chat,'a');
          final state=IllustrationJob.decode(await db.getSetting(key));
          final caption=(await db.messageById('a'))?.content;
          print('AUD5 art route=$scenario input=$artText status=${result.status} explicit=${IllustrationCue.explicitRequest(artText)} task=${state?["state"]} caption=$caption intent=${state?["intent"]} context=${state?["context"]?.toString().length} currentStyle=${state?["context"]?.toString().contains("成熟画风")}');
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
