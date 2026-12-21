import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/app_delivery_writer.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/nsfw_context_router.dart';
import 'package:ai_companion_localfirst/core/ai/playful_self_judge.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/core/reference/world_book_history_policy.dart';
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
    'access_401', 'access_403', 'access_429', 'access_503',
    'manual_plan', 'plan_to_official', 'plan_draft', 'second_draft',
    'second_to_plan', 'second_to_official',
    'official_error_draft', 'second_error_draft', 'plan_error_draft', 'tool_error',
    'role_same', 'role_off', 'role_switch', 'role_leave_draft',
    'role_change_draft', 'role_plain_draft', 'role_restart_draft',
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
      final third = scenario == 'third_after_plan';
      final manual = scenario == 'manual_plan';
      final secondFallback = scenario == 'second_to_plan' || scenario == 'second_to_official';
      final planFallback = scenario == 'plan_to_official' || scenario == 'second_to_official';
      final second = scenario == 'second_draft' || scenario == 'second_error_draft' || secondFallback;
      final draft = scenario.endsWith('_draft');
      final access = scenario.startsWith('access_') ? int.parse(scenario.substring(7)) : null;
      final roleCase = scenario.startsWith('role_');
      final routing = <String>[], replies = <String>[];
      const ordinaryMarker = '日常检验橙花';
      const userMarker = '寄送剧情墨兰';
      const actorMarker = '虚构邮局白桦';
      const roleA = '蓝星站长';
      const roleB = '金星领航员';
      final expectsRoleA = roleCase && !const {'role_off', 'role_switch', 'role_plain_draft'}.contains(scenario);
      Future<String> activate(String marker) => db.saveReferenceDocumentWithChunks(
          name: marker, kind: 'text', rawContent: '扮演$marker', chunks: const [],
          entryType: 'roleplay', activationMode: 'manual', manualActive: true);
      final interrupted = scenario.startsWith('tool_') || scenario == 'thought_eof';
      await secure.writeApiKey('official-fixture');
      await secure.writeEndpoint(planFallback ? DeepSeekClient.defaultEndpoint
          : 'https://official.invalid/v1/chat/completions');
      await const FirstChannelPlan(enabled: true, apiKey: 'plan-fixture', model: 'Plan-Selected').save(secure);
      if (scenario == 'official_error_draft' || access != null) await const FirstChannelPlan().save(secure);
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
        if (roleCase && jsonEncode(body['messages']).contains('RECENT_CONTEXT:')) {
          return _events({'content':'{"mode":"daily","interaction":"ordinary"}'});
        }
        if (host != 'third.invalid' &&
            (body.containsKey('max_tokens') || body.containsKey('max_completion_tokens'))) {
          return _events({'content':'{}'});
        }
        calls.add(body['model'] as String);
        if (access != null && request.headers['Authorization'] != 'Bearer changed-fixture') {
          return http.Response('{"error":{"message":"401 429 not-a-real-key"}}', access);
        }
        if (roleCase) replies.add(jsonEncode(body['messages']));
        if (host == 'third.invalid') return _events({'content':'「我在听，继续聊。」'});
        if (third) return _events({'content':'内部规划已经结束。'});
        if (secondFallback && host == 'second.invalid') {
          if (scenario == 'second_to_plan') {
            return http.Response('data: {"error":{"code":429,"message":"private upstream detail"}}\n\n'
                'data: [DONE]\n\n', 200, headers: {'content-type': 'text/event-stream'});
          }
          return http.Response('{"error":{"message":"private upstream detail"}}', 429);
        }
        if (planFallback && host == 'api.minimax.cn') {
          return http.Response('{"base_resp":{"status_code":2056}}', 429);
        }
        const errorTail = 'data: {"error":{"code":503,"message":"fixture error"},"choices":[]}\n\n'
            'data: [DONE]\n\n';
        if (scenario.endsWith('_error_draft')) {
          // A finished sentence and even an apparent stop are not proof of
          // success when the provider explicitly rejects the stream.
          return _events({'content':'「我在听，继续聊。」'}, tail: errorTail);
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
          }, finish: null, tail: scenario == 'tool_error' ? errorTail : scenario == 'tool_eof' ? '' :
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
      final runner = DurableGenerationRunner(db: db, client: client, secureConfig: secure, selfJudge: judge,
        nsfwRouter: !roleCase ? null : NsfwContextRouter(db: db, client: client,
          jevGateway: JevDecisionGateway(
            enabledReader: () async => true, keyReader: () async => 'fixture',
            clientFactory: () => MockClient((request) async {
              final state = (jsonDecode(utf8.decode(request.bodyBytes)) as Map)['state'] as Map;
              routing.add(state['recent_context'] as String);
              return http.Response('{}', 400); // Exercise the existing offline fallback too.
            }),
          )));

      try {
        await db.setSettingsAtomically({
          'deepseek_model':'current-official', 'tts_enabled':'0', 'auto_tts':'0',
          'emotion_sound_enabled':'0', 'cedar_toy_enabled':'0', 'post_turn_queue_enabled':'0',
          'daily_continuity_enabled':'0', 'memory_fading_enabled':'0', 'memory_consolidation_enabled':'0',
          'relationship_continuity_enabled':'0', 'personality_learning_enabled':'0',
        });
        String firstCard = '', firstSession = '';
        if (roleCase) {
          firstCard = await activate(roleA);
          firstSession = (await db.activeInteractionSession())!.id;
          final stamp = WorldBookTurnContext(roleplaySessionId: firstSession,
            sources: [WorldBookSourceRef(documentId: firstCard, entryType: 'roleplay', version: 1)]);
          final now = DateTime.now();
          for (final (id, role, text, ago) in [
            ('ou', 'user', ordinaryMarker, 5), ('oa', 'assistant', '是橙花呀。', 4),
            ('ru', 'user', userMarker, 3), ('ra', 'assistant', actorMarker, 2),
          ]) {
            await db.insertMessage(ChatMessage(id: id, role: role, content: text,
              worldBookContextJson: id == 'ra' ? stamp.encode() : '',
              createdAt: now.subtract(Duration(seconds: ago))));
          }
          if (!expectsRoleA) await db.setWorldBookManualActive(firstCard, false);
          if (scenario == 'role_switch') await activate(roleB);
        }
        await db.tryAcquireLocalLease('chat_turn_lease');
        final job = await db.createGenerationTurn(
          user: ChatMessage(id: 'u', role: 'user', createdAt: DateTime.now(),
            content: third ? '帮我上网搜一下 REDMI K80 Ultra 的公开资料' : '继续聊吧'),
          assistantMessageId: 'a', model: 'job-official', reasoningEffort: 'high');
        // Keep only the router decision deterministic. All transport and
        // generation, draft and confirmation code below is production code.
        final source = (await ConversationSourceStore.captureMessage(await db.database, 'u'))!;
        if (!roleCase) await db.setSettingsAtomically({
          'nsfw_route_turn_id':'u',
          'nsfw_route_source_key_v2':'${source.contentHash}:${source.revision}',
        });
        if (manual) expect(await db.selectDeepSeekForGeneration(job.id), isTrue);
        final result = await runner.run(job).timeout(const Duration(seconds: 30));
        if (access != null) {
          final failed = (await db.generationJobById(job.id))!;
          if (access == 429 || access == 503) {
            expect(result.status, 'retry_wait', reason: '${result.error}');
            expect(failed.nextRetryAt, isNotNull);
            expect(await db.resumeAfterFirstChannelSave(), 0);
            return;
          }
          expect(result.status, 'failed', reason: '${result.error}');
          expect(failed.lastError, GenerationJob.accessDenied);
          expect(failed.resumeReason, GenerationJob.accessPaused);
          expect(failed.nextRetryAt, isNull);
          expect(await db.wakeRetryableGenerationJobs(), 0);
          expect(await db.nextRecoverableGenerationJob(), isNull);
          expect(await db.messageById('u'), isNotNull);
          expect(await db.messageById('a'), isNull);
          if (access == 403) {
            expect(await db.cancelGenerationJobByUser(job.id), isTrue);
            expect(await db.resumeAfterFirstChannelSave(), 0);
            expect(await db.messageById('u'), isNull);
            return;
          }
          await secure.saveFirstProfile('changed-fixture', 'https://official.invalid/v1/chat/completions');
          expect(await db.resumeAfterFirstChannelSave(), 1);
          expect(await db.resumeAfterFirstChannelSave(), 0);
          final recovered = await runner.run((await db.generationJobById(job.id))!);
          expect(recovered.status, 'completed', reason: '${recovered.error}');
          expect(calls, ['job-official', 'job-official']);
          return;
        }
        if (roleCase) {
          expect(result.status, draft ? 'incomplete' : 'completed', reason: '${result.error}');
          for (final sent in [routing.single, replies.single]) {
            expect(sent, contains(ordinaryMarker));
            expect(sent.contains(userMarker), expectsRoleA);
            expect(sent.contains(actorMarker), expectsRoleA);
          }
          expect(replies.single.contains(roleA), expectsRoleA);
          expect(replies.single.contains(roleB), scenario == 'role_switch');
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
          'plan_to_official' || 'second_to_official' => 'job-official',
          'second_draft' || 'second_error_draft' => 'second-selected',
          'official_error_draft' => 'job-official',
          'third_after_plan' => 'third-selected',
          _ => 'Plan-Selected',
        };
        if (draft) {
          expect(result.status, 'incomplete', reason: '${result.error}');
          expect(result.assistant!.model, expected);
          if (scenario.endsWith('_error_draft')) {
            expect(calls, [expected]);
            // The existing draft renderer may break a line at punctuation.
            // All text, punctuation and quotes must survive once, in order.
            expect(result.assistant!.content.replaceAll('\n', ''), '「我在听，继续聊。」');
            expect((await db.generationJobById(job.id))!.partialContent, result.assistant!.content);
            expect((await db.generationJobById(job.id))!.status, 'awaiting_confirmation');
          }
          expect((await db.generationJobById(job.id))!.model, 'job-official');
          expect((await db.generationDraftSource(job.id))!.model, expected);
          expect(await db.messageById('a'), isNull);
          expect(await db.nextRecoverableGenerationJob(), isNull);
          if (roleCase) {
            final details = await db.generationDraftDetails(job.id);
            expect(details.worldBookContextJson, result.assistant!.worldBookContextJson);
            final captured = WorldBookTurnContext.decode(details.worldBookContextJson);
            expect(captured.roleplaySessionId, expectsRoleA ? firstSession : '');
            if (expectsRoleA) expect(captured.roleplaySources.single.documentId, firstCard);
            if (scenario == 'role_leave_draft') {
              await db.setWorldBookManualActive(firstCard, false);
            } else {
              await activate(roleB);
            }
            if (scenario == 'role_restart_draft') {
              expect(await db.restartGenerationDraft(job.id), isTrue);
              expect(await db.getSetting(GenerationReplySource.draftKey(job.id)), isNull);
              final replacement = await runner.run((await db.generationJobById(job.id))!);
              expect(replacement.status, 'incomplete', reason: '${replacement.error}');
              expect(routing, hasLength(2));
              expect(routing.last, isNot(contains(userMarker)));
              final replacementStamp = WorldBookTurnContext.decode(replacement.assistant!.worldBookContextJson);
              expect(replacementStamp.roleplaySessionId, (await db.activeInteractionSession())!.id);
              expect(replacementStamp.roleplaySessionId, isNot(firstSession));
              return;
            }
          }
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
        if (roleCase) {
          final stored = (await db.messageById('a'))!;
          expect(stored.worldBookContextJson, result.assistant!.worldBookContextJson);
          final role = expectsRoleA || scenario == 'role_switch';
          final ordinary = WorldBookHistoryPolicy.withoutRoleplayTurns(await db.recentMessages(limit: 10));
          for (final id in ['u', 'a']) {
            expect(ordinary.any((m) => m.id == id), !role);
            final qualified = await ConversationSourceStore.qualifyMessage(await db.database, id);
            expect(qualified!.eligibility,
                role ? ConversationSourceEligibility.roleplay : ConversationSourceEligibility.ordinary);
          }
          expect(route.containsKey('worldBookContext'), isFalse);
        }
        expect(jsonEncode(route), isNot(contains('-fixture')));
        if (manual) expect(route['reason'], 'manual_deepseek');
        if (expected == 'Plan-Selected') expect(route['provider'], FirstChannelPlan.provider);
        if (planFallback) expect(route['provider'], 'deepseek');
        expect(calls, [
          if (secondFallback) ...['second-selected', 'second-selected'],
          if (third || planFallback) 'Plan-Selected', expected,
        ]);
        if (manual || secondFallback || planFallback) {
          final provider = planFallback ? 'DeepSeek' : 'M Plan';
          expect(result.notice, contains('第一通道（$provider · $expected）'));
          expect(result.notice, isNot(contains('private upstream detail')));
          if (!planFallback) expect(result.notice, isNot(contains('DeepSeek')));
        }
        if (secondFallback) {
          expect(route['reason'], 'api_failure_fallback');
          expect(result.notice, contains('第二通道调用失败（请求受限（429））'));
        }
        if (manual) {
          final reopened = (await db.restartLatestCompletedReply('a'))!;
          expect(await db.cancelGenerationJobByUser(job.id), isTrue);
          final late = await runner.run(reopened);
          expect(late.status, 'cancelled_by_user');
          expect(late.assistant, isNull);
          expect(await db.messageById('a'), isNull);
          expect(await db.messageById('u'), isNull);
          expect(calls, [expected]);
        }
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
