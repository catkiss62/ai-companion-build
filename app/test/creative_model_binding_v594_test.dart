import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/background_cost_policy.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/m_plan_quota.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_model_binding.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/creative/creative_worker.dart';
import 'package:ai_companion_localfirst/core/creative/creative_workspace.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'creative_agent_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final secure = SecureConfig.instance;
  const endpoint = 'https://first.example/v1/chat/completions';
  const plan = FirstChannelPlan(enabled: true, apiKey: 'subscription-secret',
    model: 'sub-chat', workModel: 'sub-art');
  late AppDatabase db;
  late CreativeStore store;
  late DateTime clock;
  final sent = <http.Request>[];
  setUp(() async {
    sent.clear();
    clock = DateTime.utc(2026, 10, 12, 12);
    FlutterSecureStorage.setMockInitialValues({
      'deepseek_api_key': 'official-secret', 'deepseek_chat_endpoint': endpoint,
    });
    await plan.save(secure);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CreativeStore(db);
    await db.setSettingsAtomically({
      'deepseek_model': 'chat-model', 'deepseek_reasoning_effort': 'low',
      'creative_work_model': 'art-model', 'creative_work_effort': 'max',
      BackgroundCostPolicy.enabledKey: '0',
    });
  });
  tearDown(() => db.closeForTesting());

  Future<Map<String, dynamic>> commission() => store.commission(
    deepThinking: true, requestId: 'task', messageId: 'message',
    brief: '一盏灯', requestQuote: '请制作一个点亮按钮', latestText: '请制作一个点亮按钮');

  Future<void> tick({bool rejectPlan = false, DateTime? defer}) =>
      CreativeWorker(db, now: () => clock, clientFactory: (abort) =>
        DeepSeekClient(abortWhen: abort, streamClientFactory: () => MockClient((r) async {
          sent.add(r);
          if (defer != null) throw BackgroundCostDeferred(defer);
          if (rejectPlan && r.url.toString() == FirstChannelPlan.endpoint) {
            return http.Response('{"base_resp":{"status_code":2053}}', 429);
          }
          return fixture.response(fixture.sse([fixture.plan()]));
        }))).runOnce();

  void expectCall(http.Request r, String url, String key, String model) {
    expect(r.url.toString(), url);
    expect(r.headers['authorization'], 'Bearer $key');
    final body = jsonDecode(r.body) as Map;
    expect(body['model'], model);
    expect(body['reasoning_effort'], 'max');
    expect(body['tools'], isNotEmpty);
  }

  for (final reject in [false, true]) {
    test('work keeps own model and effort, plan rejected=$reject', () async {
      final initial = await commission();
      expect(initial['work_pair_v1'], isNotEmpty);
      await tick(rejectPlan: reject);
      expect(sent, hasLength(reject ? 2 : 1));
      expectCall(sent.first, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
      if (reject) expectCall(sent.last, endpoint, 'official-secret', 'art-model');
      final result = await store.get(initial['id'] as String);
      expect(result['model'], 'art-model');
      expect(result['attempts'], 1);
      expect(result['tool_calls'], 1);
      final trace = (result['agent_trace'] as List).whereType<Map>()
          .singleWhere((e) => e['kind'] == 'model');
      expect(trace['actual_model'], reject ? 'art-model' : 'sub-art');
      expect(trace['used_plan'], !reject);
      expect(jsonEncode(result), isNot(contains('-secret')));
    });
  }


  test('review changing credits alone keeps a live work pairing',() async {
    final work = await commission();
    final binding = await CreativeModelBinding.resolve(db,work,followsFirst:true);
    expect(binding.role,FirstChannelRole.work);
    await FirstChannelPlan(enabled:true,apiKey:plan.apiKey,model:plan.model,
        workModel:plan.workModel,allowCredits:!plan.allowCredits).save(secure);
    final updated = await CreativeModelBinding.resolve(db,work,followsFirst:true);
    expect(updated.role,FirstChannelRole.work);
    expect(updated.fingerprint, (await FirstChannelPlan.read(secure)).fingerprint);
    // Current credit policy must be respected, even for work created before
    // the user changed it. Use only the injected weekly allowance.
    await MPlanQuota.read(plan.apiKey, clientFactory: () => MockClient((_) async =>
      http.Response(jsonEncode({'model_remains': [
        {'model_name':'general', 'current_weekly_status':1,
          'current_weekly_used_percent':25}
      ]}), 200)));
    addTearDown(() => MPlanQuota.invalidate(plan.apiKey));
    expect(MPlanQuota.cached(plan.apiKey)?.remainingPercent, 75);
    await tick();
    expectCall(sent.single, FirstChannelPlan.endpoint, plan.apiKey, plan.workModel);
  });

  test('independent profile never uses plan, even when URL and key match', () async {
    await secure.writeWorkConfiguration(independent: true,
        endpoint: endpoint, apiKey: 'official-secret');
    final initial = await commission();
    expect(initial['work_pair_v1'], isEmpty);
    await secure.writeWorkConfiguration(independent: false);
    await tick();
    expectCall(sent.single, endpoint, 'official-secret', 'art-model');
    final id = initial['id'] as String;
    await store.stop(id);
    await store.resume(id);
    final resumed = await store.get(id);
    expect(resumed['api_profile_id'], isNot(initial['api_profile_id']));
    expect(resumed['work_pair_v1'], isNotEmpty);
    clock = clock.add(const Duration(hours: 1));
    await tick();
    expect(sent, hasLength(2));
    expectCall(sent.last, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
  });

  for (final change in ['legacy', 'subscription', 'official', 'model', 'unpaired']) {
    test('deferred work never inherits a new configuration ($change)', () async {
      if (change == 'unpaired') {
        await const FirstChannelPlan(enabled: true, apiKey: 'subscription-secret',
            model: 'sub-chat').save(secure);
      }
      final initial = await commission();
      switch (change) {
        case 'legacy':
          final old = Map<String, dynamic>.of(initial)..remove('work_pair_v1');
          expect(await store.write(initial, old), isTrue);
        case 'subscription':
          await const FirstChannelPlan(enabled: true, apiKey: 'other-secret',
              model: 'sub-chat', workModel: 'sub-art').save(secure);
        case 'official':
          await secure.writeApiKey('other-key');
        case 'model':
          await db.setSetting('creative_work_model', 'new-work');
        case 'unpaired':
          await plan.save(secure);
      }
      await tick();
      expectCall(sent.single, endpoint, 'official-secret', 'art-model');
    });
  }

  test('a missing archived credential pauses without borrowing another key', () async {
    final initial = await commission();
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'replacement-secret'});
    await plan.save(secure);
    await tick();
    expect(sent, isEmpty);
    expect((await store.get(initial['id'] as String))['status'], 'paused');
  });

  test('automatic deferral preserves attempts and tool progress until the next slot', () async {
    await store.setAutonomyEnabled(true);
    final work = store.autonomousWork({
      'id': 'lamp', 'brief': '一盏灯', 'motive': '想留下暖色',
      'evidence': <Object?>[], 'status': 'building',
    }, clock, model: 'art-model', effort: 'max');
    work.addAll((await CreativeModelBinding.capture()).fields('art-model'));
    expect(await store.write({}, work), isTrue);
    final id = work['id'] as String;
    final until = clock.add(const Duration(hours: 2));
    await tick(defer: until);
    expectCall(sent.single, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
    final delayed = await store.get(id);
    expect(delayed['status'], 'queued');
    expect(delayed['attempts'], 0);
    expect(delayed['model_turns'], 0);
    expect(delayed['tool_calls'], 0);
    expect(delayed['retry_at'], until.millisecondsSinceEpoch);
    final state = CreativeContract.decode(await db.getSetting(CreativeWorkspace.key(id)));
    expect(state['request_inflight'], isFalse);
    await tick();
    expect(sent, hasLength(1));
    clock = until;
    await tick();
    expect(sent, hasLength(2));
    expect((await store.get(id))['tool_calls'], 1);
  });
}
