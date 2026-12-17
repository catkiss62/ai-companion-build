import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/background_cost_policy.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/m_plan_quota.dart';
import 'package:ai_companion_localfirst/core/creative/creative_autonomy_policy.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_model_binding.dart';
import 'package:ai_companion_localfirst/core/creative/creative_route_log.dart';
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

  Future<void> tick({http.Response? planReply, DateTime? defer}) =>
      CreativeWorker(db, now: () => clock, clientFactory: (abort) =>
        DeepSeekClient(abortWhen: abort, streamClientFactory: () => MockClient((r) async {
          sent.add(r);
          if (defer != null) throw BackgroundCostDeferred(defer);
          if (planReply != null && r.url.toString() == FirstChannelPlan.endpoint) return planReply;
          return fixture.response(fixture.sse([fixture.plan()]));
        }))).runOnce();

  Future<Map<String, dynamic>> workspace(String id) async =>
      CreativeContract.decode(await db.getSetting(CreativeWorkspace.key(id)));

  http.Response denial(int code, {int status = 429}) =>
      http.Response(jsonEncode({'base_resp': {'status_code': code}}), status);

  void expectCall(http.Request r, String url, String key, String model) {
    expect(r.url.toString(), url);
    expect(r.headers['authorization'], 'Bearer $key');
    final body = jsonDecode(r.body) as Map;
    expect(body['model'], model);
    expect(body['reasoning_effort'], 'max');
    expect(body['tools'], isNotEmpty);
  }

  for (final code in [null, 2053, 2067]) {
    test('work keeps own model and effort, quota denial=$code', () async {
      final initial = await commission();
      expect(initial['work_pair_v1'], isNotEmpty);
      final reject = code != null;
      await tick(planReply: code == null ? null : denial(code));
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
      final log = (await CreativeRouteLog.recent(db)).single;
      expect(log['decision'], reject ? 'exhausted' : 'subscription');
      expect(log['plan_attempts'], 1);
      expect(log['official_attempts'], reject ? 1 : 0);
      if (reject) expect(log['reason'], '$code');
      expect(jsonEncode(log), isNot(contains('-secret')));
    });
  }

  test('explicitly turning the plan off allows the verified current official profile', () async {
    final initial = await commission();
    await const FirstChannelPlan().save(secure);
    await tick();
    expectCall(sent.single, endpoint, 'official-secret', 'art-model');
    expect((await store.get(initial['id'] as String))['tool_calls'], 1);
  });


  test('review changing credits alone keeps a live work pairing',() async {
    final work = await commission();
    final binding = await CreativeModelBinding.resolve(db,work,profileId:work['api_profile_id'] as String);
    expect(binding.role,FirstChannelRole.work);
    await FirstChannelPlan(enabled:true,apiKey:plan.apiKey,model:plan.model,
        workModel:plan.workModel,allowCredits:!plan.allowCredits).save(secure);
    final updated = await CreativeModelBinding.resolve(db,work,profileId:work['api_profile_id'] as String);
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

  test('stale independent settings are ignored for new work and manual resume', () async {
    await const FlutterSecureStorage().write(key: 'creative_work_connection_v1',
        value: jsonEncode({'mode':'independent','endpoint':endpoint,'key':'official-secret'}));
    final initial = await commission();
    expect(initial['work_pair_v1'], isNotEmpty);
    await tick();
    expectCall(sent.single, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
    final id = initial['id'] as String;
    await store.stop(id);
    await store.resume(id);
    final resumed = await store.get(id);
    expect(resumed['api_profile_id'], initial['api_profile_id']);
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
      expect(sent, isEmpty);
      final id = initial['id'] as String;
      final paused = await store.get(id);
      expect(paused['status'], 'paused');
      expect(paused['attempts'], 0);
      expect(paused['model_turns'], 0);
      expect(paused['tool_calls'], 0);
      expect(paused['note'], isNotEmpty);
      await store.resume(id);
      await tick();
      expectCall(sent.single, FirstChannelPlan.endpoint,
          change == 'subscription' ? 'other-secret' : plan.apiKey, 'sub-art');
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

  test('two early disconnects park the work without replaying file writes', () async {
    final id = (await commission())['id'] as String;
    await tick(planReply: fixture.response(fixture.sse([
      fixture.plan(), fixture.write(fixture.repaired),
    ])));
    final before = await store.get(id);
    final saved = await workspace(id);
    expect(CreativeWorkspace.files(saved)['index.html'], fixture.repaired);
    expect(before['committed_mutations'], 1);
    sent.clear();
    await tick(planReply: fixture.response(''));
    expect(sent, hasLength(2));
    final waiting = await store.get(id);
    expect(waiting['status'], 'queued');
    expect(waiting['note'], contains('自动重试'));
    expect(waiting['plan_waits'], 1);
    final log = (await CreativeRouteLog.recent(db)).first;
    expect(log['decision'], 'deferred');
    expect(log['plan_attempts'], 2);
    expect(log['official_attempts'], 0);
    for (final key in ['attempts', 'model_turns', 'agent_step', 'agent_trace',
                       'tool_calls', 'committed_mutations']) {
      expect(waiting[key], before[key], reason: key);
    }
    expect(await workspace(id), saved);
    final firstDelay = (waiting['retry_at'] as int) - clock.millisecondsSinceEpoch;
    expect(firstDelay, greaterThan(0));
    await tick();
    expect(sent, hasLength(2));
    clock = clock.add(Duration(milliseconds: firstDelay));
    await tick(planReply: fixture.response(''));
    expect(sent, hasLength(4));
    final twice = await store.get(id);
    expect(twice['plan_waits'], 2);
    final nextDelay = (twice['retry_at'] as int) - clock.millisecondsSinceEpoch;
    expect(nextDelay, greaterThan(firstDelay));
    expect(await workspace(id), saved);
    clock = clock.add(Duration(milliseconds: nextDelay));
    await tick();
    expect(sent, hasLength(5));
    for (final request in sent) {
      expectCall(request, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
    }
    final continued = await store.get(id);
    expect(continued['plan_waits'] ?? 0, 0);
    expect(continued['model_turns'], 2);
    expect(continued['tool_calls'], 3);
    expect(continued['committed_mutations'], 1);
    expect(CreativeWorkspace.files(await workspace(id))['index.html'], fixture.repaired);
  });

  for (final kind in ['resource restriction', 'free-text number']) {
    test('$kind does not authorize paid work, including after a cooldown is cached', () async {
      final id = (await commission())['id'] as String;
      final response = kind == 'resource restriction'
          ? denial(2056)
          : http.Response('{"error":{"message":"request rejected at 2053 tokens"}}', 429);
      await tick(planReply: response);
      expectCall(sent.single, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
      final waiting = await store.get(id);
      expect(waiting['status'], 'queued');
      expect(waiting['model_turns'], 0);
      clock = DateTime.fromMillisecondsSinceEpoch(waiting['retry_at'] as int, isUtc: true);
      await tick(planReply: response);
      expect((await store.get(id))['status'], 'queued');
      for (final r in sent) {
        expectCall(r, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
      }
      for (final row in await CreativeRouteLog.recent(db)) {
        expect(row['official_attempts'], 0);
      }
    });
  }

  test('rate limiting waits, and manual resume resets the local backoff', () async {
    final id = (await commission())['id'] as String;
    await tick(planReply: denial(2062));
    expectCall(sent.single, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
    final waiting = await store.get(id);
    expect(waiting['status'], 'queued');
    expect(waiting['retry_at'], greaterThan(clock.millisecondsSinceEpoch));
    expect(waiting['plan_waits'], 1);
    expect(waiting['attempts'], 0);
    expect((await workspace(id))['failures'], 0);
    await store.stop(id);
    await store.resume(id);
    final resumed = await store.get(id);
    expect(resumed['status'], 'queued');
    expect(resumed['retry_at'], 0);
    expect(resumed['plan_waits'] ?? 0, 0);
  });

  final permanent = <String, http.Response>{
    for (final code in [1004, 1039, 2013])
      'business error $code': denial(code, status: 200),
    for (final status in [400, 413, 422])
      'HTTP $status without a business code': http.Response('{"error":{"message":"invalid request"}}', status),
    for (final finish in ['length', 'content_filter'])
      'empty first frame with $finish': fixture.response(
        'data: {"choices":[{"delta":{},"finish_reason":"$finish"}]}\n\ndata: [DONE]\n\n'),
  };
  for (final entry in permanent.entries) {
    test('${entry.key} pauses without replay or paid fallback', () async {
      final id = (await commission())['id'] as String;
      await tick(planReply: entry.value);
      expectCall(sent.single, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
      final paused = await store.get(id);
      expect(paused['status'], 'paused');
      expect(paused['retry_at'], 0);
      expect(paused['attempts'], 0);
      expect(paused['model_turns'], 0);
      expect(paused['tool_calls'], 0);
      expect((await workspace(id))['request_inflight'], isFalse);
      final row = (await CreativeRouteLog.recent(db)).single;
      expect(row['decision'], 'paused');
      expect(row['official_attempts'], 0);
      clock = clock.add(const Duration(days: 1));
      await tick();
      expect(sent, hasLength(1));
    });
  }

  for (final (status, code) in [(429, 2062), (429, 2056), (400, 2064)]) {
    test('HTTP $status with business error $code waits for another subscription attempt', () async {
      final id = (await commission())['id'] as String;
      await tick(planReply: denial(code, status: status));
      expect(sent, isNotEmpty);
      for (final request in sent) {
        expectCall(request, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
      }
      final waiting = await store.get(id);
      expect(waiting['status'], 'queued');
      expect(waiting['retry_at'], greaterThan(clock.millisecondsSinceEpoch));
      expect(waiting['attempts'], 0);
      expect(waiting['tool_calls'], 0);
      final row = (await CreativeRouteLog.recent(db)).single;
      expect(row['decision'], 'deferred');
      expect(row['official_attempts'], 0);
    });
  }

  test('unknown business errors wait only up to the worker failure limit', () async {
    final id = (await commission())['id'] as String;
    for (var attempt = 1; attempt <= CreativeWorker.maxFailures; attempt++) {
      await tick(planReply: denial(2999, status: 200));
      final saved = await store.get(id);
      expect(saved['attempts'], 0);
      expect(saved['model_turns'], 0);
      expect(saved['tool_calls'], 0);
      if (attempt < CreativeWorker.maxFailures) {
        expect(saved['status'], 'queued', reason: 'failure $attempt');
        expect(saved['retry_at'], greaterThan(clock.millisecondsSinceEpoch));
        clock = DateTime.fromMillisecondsSinceEpoch(saved['retry_at'] as int, isUtc: true);
      } else {
        expect(saved['status'], 'paused');
        expect(saved['retry_at'], 0);
      }
    }
    clock = clock.add(const Duration(days: 1));
    await tick();
    expect(sent, hasLength(CreativeWorker.maxFailures));
    final rows = await CreativeRouteLog.recent(db);
    expect(rows, hasLength(CreativeWorker.maxFailures));
    expect(rows.first['decision'], 'paused');
    expect(rows.skip(1).map((row) => row['decision']), everyElement('deferred'));
    for (final request in sent) {
      expectCall(request, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
    }
  });

  test('automatic retry after a rate-limited manual resume is logged separately', () async {
    final id = (await commission())['id'] as String;
    await store.stop(id);
    await store.resume(id);
    await tick(planReply: denial(2062));
    final waiting = await store.get(id);
    expect(waiting['status'], 'queued');
    final first = (await CreativeRouteLog.recent(db)).single;
    expect(first['manual_resume'], isTrue);
    expect(first['automatic_retry'], isNot(isTrue));
    clock = DateTime.fromMillisecondsSinceEpoch(waiting['retry_at'] as int, isUtc: true);
    // The shared account cooldown uses wall time, unlike the injected worker clock.
    await secure.writePlanBackoff('account', null);
    await tick();
    expect(sent, hasLength(2));
    expectCall(sent.last, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
    expect((await store.get(id))['tool_calls'], 1);
    final rows = await CreativeRouteLog.recent(db);
    expect(rows, hasLength(2));
    expect(rows.first['manual_resume'], isNot(isTrue));
    expect(rows.first['automatic_retry'], isTrue);
    expect(rows.last['manual_resume'], isTrue);
  });

  test('an unsupported work model pauses immediately and explains how to resume', () async {
    final id = (await commission())['id'] as String;
    await tick(planReply: denial(2068, status: 400));
    expectCall(sent.single, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
    final paused = await store.get(id);
    expect(paused['status'], 'paused');
    expect(paused['preempt'], 'subscription_config');
    expect(paused['attempts'], 0);
    expect(paused['note'], contains('订阅模型'));
    expect(paused['note'], contains('手动继续'));
    expect((await workspace(id))['request_inflight'], isFalse);
    clock = clock.add(const Duration(days: 1));
    await tick();
    expect(sent, hasLength(1));
  });

  test('a partial streamed tool is never retried inline or committed', () async {
    final id = (await commission())['id'] as String;
    await tick(planReply: fixture.response(fixture.sse(
      [fixture.write(fixture.repaired)], finish: null, done: false)));
    expectCall(sent.single, FirstChannelPlan.endpoint, plan.apiKey, 'sub-art');
    final work = await store.get(id);
    expect(work['attempts'], 1);
    expect(work['tool_calls'], 0);
    expect(work['committed_mutations'], 0);
    final saved = await workspace(id);
    expect(saved['failures'], 1);
    expect(saved['pending'], isEmpty);
    expect(CreativeWorkspace.files(saved), isEmpty);
  });

  Future<String> privateWork() async {
    await store.setAutonomyEnabled(true);
    final work = store.autonomousWork({
      'id': 'lamp', 'brief': '一盏灯', 'motive': '想留下暖色',
      'evidence': <Object?>[], 'status': 'building',
    }, clock, model: 'art-model', effort: 'max');
    work.addAll((await CreativeModelBinding.capture()).fields('art-model'));
    expect(await store.write({}, work), isTrue);
    return work['id'] as String;
  }

  test('a private work can rebind from settings without exposing the draft', () async {
    final id = await privateWork();
    await const FirstChannelPlan(enabled: true, apiKey: 'new-secret',
        model: 'sub-chat', workModel: 'new-art').save(secure);
    await tick();
    expect(sent, isEmpty);
    expect((await store.get(id))['preempt'], 'subscription_config');
    final choice = (await store.restoreChoices()).single;
    expect(choice.id, id);
    expect(choice.label, isNot(contains('一盏灯')));
    expect(choice.label, isNot(contains('想留下暖色')));
    expect(await store.resumeImported(choice), isTrue);
    expect(await store.restoreChoices(), isEmpty);
    await tick();
    expectCall(sent.single, FirstChannelPlan.endpoint, 'new-secret', 'new-art');
    final log = (await CreativeRouteLog.recent(db)).first;
    expect(log['manual_resume'], isTrue);
    expect(log['creation_kind'], 'autonomous');
    expect(log['private'], isTrue);
  });

  test('automatic deferral preserves attempts and tool progress until the next slot', () async {
    final id = await privateWork();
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

  test('route diagnostics separate a resumed work from a later edit and count final usage once', () async {
    final work = await commission();
    expect(work['creation_kind'], 'new');
    final id = work['id'] as String;
    expect(await store.write(work, {...work, 'status': 'paused', 'plan_waits': 4}), isTrue);
    await store.resume(id);
    final resumed = await store.get(id);
    expect(resumed['resumed_at'], isA<int>());
    expect(resumed.containsKey('plan_waits'), isFalse);
    final fence = (await db.captureBrainWorkFence())!;
    final session = FirstChannelSession()
      ..routeModel = 'deepseek-v4-pro'
      ..routeProvider = 'deepseek'
      ..routeDecision = 'exhausted'
      ..routeReason = '2067'
      ..fallbackReason = '额度已用尽且未开启平台积分扣除'
      ..planAttempts = 1
      ..officialAttempts = 1;
    const usage = DeepSeekUsageEvent(lane: 'creative_build', executionId: 'private-execution',
      inputTokens: 550, outputTokens: 38, reasoningTokens: 5, cacheHitTokens: 500,
      cacheMissTokens: 50, cacheUsageAvailable: true, streaming: true,
      promptShape: DeepSeekPromptShape(messages: [], toolCount: 0, toolCharacters: 0, toolHash: 'private-hash'));
    Future<void> log() => CreativeRouteLog.record(db, lane: 'creative_build', session: session,
      work: {...resumed, 'attempts': 1, 'trigger_source': 'background_poll'}, usage: usage, fence: fence);
    await Future.wait([log(), log()]);
    final row = ((await store.diagnostics())['recent_routes'] as List).single as Map;
    expect(row['work_id'], id);
    expect(row['manual_resume'], true);
    expect(row['trigger_source'], 'background_poll');
    expect(row['provider'], 'deepseek');
    expect(row['model'], 'deepseek-v4-pro');
    expect(row['decision'], 'exhausted');
    expect(row['reason'], '2067');
    expect(row['official_attempts'], 1);
    expect(row['plan_attempts'], 1);
    expect(row['usage_available'], true);
    expect(row['input_tokens'], 550);
    expect(row['output_tokens'], 38);
    expect(row['cache_hit_tokens'], 500);
    expect(jsonEncode(row), isNot(contains('private-')));

    await store.stop(id);
    final edit = await store.commission(deepThinking: true, requestId: 'new-edit',
      messageId: 'edit-card', brief: '改成蓝灯', requestQuote: '蓝灯', latestText: '改成蓝灯', workId: id);
    expect(edit['creation_kind'], 'edit');
    expect(edit.containsKey('resumed_at'), false);
    await CreativeRouteLog.record(db, lane: 'creative_build', session: FirstChannelSession()
      ..routeDecision = 'subscription'..routeProvider = 'minimax_plan'..planAttempts = 1,
      work: {...edit, 'attempts': 1}, fence: fence);
    final next = (await CreativeRouteLog.recent(db)).first;
    expect(next['creation_kind'], 'edit');
    expect(next['request_hash'], isNot(row['request_hash']));
    expect(next.containsKey('manual_resume'), false);
  });

  test('unshared blocked work is traced without disclosing content or inventing usage', () async {
    final private = store.autonomousWork({'id': 'private-idea', 'brief': 'private-text'}, DateTime.now(),
        model: 'deepseek-v4-pro', effort: 'max');
    expect(await store.write({}, private), true);
    final fence = (await db.captureBrainWorkFence())!;
    final session = FirstChannelSession()
      ..routeDecision = 'deferred'
      ..routeReason = 'interrupted'
      ..routeProvider = 'minimax_plan'
      ..routeModel = 'https://private-host/v1?key=private-token'
      ..fallbackReason = 'private-error'
      ..planAttempts = 2;
    await CreativeRouteLog.record(db, lane: 'creative_build', session: session, fence: fence,
      work: {...private, 'title': 'private-title', 'code': 'private-html', 'trigger_source': 'private-source'});
    final report = await store.diagnostics();
    expect(report['works'], isEmpty);
    final row = (report['recent_routes'] as List).single as Map;
    expect(row['private'], true);
    expect(row['creation_kind'], 'autonomous');
    expect(row['decision'], 'deferred');
    expect(row['reason'], 'interrupted');
    expect(row['provider'], 'minimax_plan');
    expect(row['plan_attempts'], 2);
    expect(row['official_attempts'], 0);
    expect(row['usage_available'], false);
    expect(row.containsKey('input_tokens'), false);
    expect(row['model_hash'], isA<String>());
    expect(await db.getSetting(CreativeRouteLog.settingKey), isNot(contains('private-')));
  });

  test('route trace is bounded, projects imported data, and drops late or failed writes', () async {
    const key = CreativeRouteLog.settingKey;
    await db.setSetting(key, jsonEncode(List.generate(CreativeRouteLog.limit, (i) => {
      'lane': 'creative_build', 'at': i, 'model': 'private-model', 'provider': 'private-provider',
      'prompt': 'private-prompt', 'decision': 'private-decision', 'input_tokens': 'private-input',
    })));
    expect(jsonEncode(await CreativeRouteLog.recent(db)), isNot(contains('private-')));
    final fence = (await db.captureBrainWorkFence())!;
    Future<void> record() => CreativeRouteLog.record(db, lane: 'creative_inspiration',
      session: FirstChannelSession()..routeDecision = 'paused'..routeReason = 'config', fence: fence);
    await record();
    final recent = await CreativeRouteLog.recent(db);
    expect(recent.length, CreativeRouteLog.limit);
    expect(recent.first['lane'], 'creative_inspiration');
    expect(recent.first['decision'], 'paused');
    expect(recent.first['reason'], 'config');
    expect(recent.last['at'], CreativeRouteLog.limit - 2);
    final handle = await db.database;
    await handle.execute("CREATE TRIGGER reject_trace BEFORE INSERT ON settings WHEN NEW.key = '$key' "
        "BEGIN SELECT RAISE(ABORT, 'trace unavailable'); END");
    await record();
    expect(await CreativeRouteLog.recent(db), recent);
    await handle.execute('DROP TRIGGER reject_trace');
    await db.setSetting('runtime_state_epoch_v1', 'other-save');
    await record();
    expect(await CreativeRouteLog.recent(db), recent);
  });

  test('configuration pauses keep their own private slot and require a fresh settings confirmation', () async {
    await store.setAutonomyEnabled(true);
    for (var i = 0; i < CreativeAutonomyPolicy.maxPrivateWorks; i++) {
      final work = store.autonomousWork({'id': 'hidden-$i', 'brief': 'hidden-text'}, DateTime.now(),
        model: 'deepseek-v4-pro', effort: 'max');
      expect(await store.write({}, {...work, 'status': 'paused', 'plan_waits': 3,
        'preempt': i == 0 ? 'subscription_config' : 'user_stop'}), true);
    }
    final old = (await store.restoreChoices()).single;
    expect(old.label, isNot(contains('hidden-')));
    await store.setAutonomyEnabled(false);
    expect(await store.restoreChoices(), isEmpty);
    await store.setAutonomyEnabled(true);
    expect(await store.resumeImported(old), false);
    final choice = (await store.restoreChoices()).single;
    expect(await store.resumeImported(choice), true);
    expect(await store.resumeImported(choice), false);
    final queued = await store.get(choice.id);
    expect(queued['status'], 'queued');
    expect(queued['resumed_at'], isA<int>());
    expect(queued.containsKey('plan_waits'), false);
    expect(await store.restoreChoices(), isEmpty);
  });
}
