import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/background_cost_policy.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_route_log.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/creative/creative_worker.dart';
import 'package:ai_companion_localfirst/core/creative/creative_workspace.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'creative_agent_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const storage = FlutterSecureStorage();
  final secure = SecureConfig.instance;
  const oldUrl = 'https://retired.invalid/v1/chat/completions';
  const liveUrl = 'https://live.invalid/v1/chat/completions';
  const prefix = 'creative_work_connection_snapshot_v1:';
  const plan = FirstChannelPlan(enabled: true, apiKey: 'subscription-secret',
      model: 'sub-chat', workModel: 'sub-art');
  final oldId = sha256.convert(utf8.encode(
      jsonEncode(['independent', oldUrl, 'retired-secret']))).toString();
  final old = jsonEncode({'mode':'independent', 'endpoint':oldUrl, 'key':'retired-secret'});
  final sent = <http.Request>[];
  late AppDatabase db;
  late CreativeStore store;
  final clock = DateTime.utc(2026, 10, 12, 12);

  setUp(() async {
    sent.clear();
    FlutterSecureStorage.setMockInitialValues({
      'creative_work_connection_v1': old, '$prefix$oldId': old,
      'deepseek_api_key': 'live-secret', 'deepseek_chat_endpoint': liveUrl,
    });
    await plan.save(secure);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CreativeStore(db);
    await db.setSettingsAtomically({
      'creative_work_model': 'art-model', 'creative_work_effort': 'max',
      BackgroundCostPolicy.enabledKey: '0',
    });
  });
  tearDown(() => db.closeForTesting());

  Future<Map<String, dynamic>> legacyJob({bool autonomous = false}) async {
    if (autonomous) await store.setAutonomyEnabled(true);
    final source = autonomous
        ? store.autonomousWork({
            'id': 'lamp', 'brief': '一盏灯', 'motive': '想留下暖色',
            'evidence': <Object?>[], 'status': 'building',
          }, clock, model: 'old-model', effort: 'high')
        : await store.commission(deepThinking: true, requestId: 'task',
            messageId: 'message', brief: '一盏灯',
            requestQuote: '制作小灯', latestText: '制作小灯');
    final work = {...source, 'api_profile_id': oldId, 'work_pair_v1': '',
      'model':'old-model', 'effort':'high'};
    expect(await store.write(autonomous ? <String,dynamic>{} : source, work), isTrue);
    return store.get(work['id'] as String);
  }

  Future<void> tick({bool changeDuringRequest = false, bool denied = false}) =>
      CreativeWorker(db, now: () => clock, clientFactory: (abort) =>
        DeepSeekClient(abortWhen: abort, streamClientFactory: () => MockClient((request) async {
          sent.add(request);
          if (denied) return http.Response('{"error":{"message":"unauthorized"}}', 401);
          if (changeDuringRequest) {
            await secure.saveFirstProfile('different-account', liveUrl);
            return http.Response('{"base_resp":{"status_code":2053}}', 429);
          }
          return fixture.response(fixture.sse([fixture.plan()]));
        }))).runOnce();

  for (final autonomous in [true, false]) {
    test('verified retired job rebinds on its next model step, autonomous=$autonomous', () async {
      final work = await legacyJob(autonomous: autonomous);
      if (autonomous) await secure.retireWorkCredentials();
      await tick();
      final request = sent.single;
      expect(request.url.toString(), FirstChannelPlan.endpoint);
      expect(request.headers['authorization'], 'Bearer subscription-secret');
      expect((jsonDecode(request.body) as Map)['model'], 'sub-art');
      final live = await store.get(work['id'] as String);
      expect(live['request_id'], work['request_id']);
      expect(live['api_profile_id'], (await secure.workConnection())!.id);
      expect(live['work_pair_v1'], isNotEmpty);
      expect(live['model'], 'art-model');
      expect(live['effort'], 'max');
      final log = (await CreativeRouteLog.recent(db)).single;
      expect(log['work_rebound'], isTrue);
      expect(log['official_attempts'], 0);
      expect(log['plan_attempts'], 1);
      expect(log['provider'], 'minimax_plan');
      expect(jsonEncode(log), isNot(contains('secret')));
    });
  }

  test('unverifiable snapshot pauses until an explicit resume', () async {
    final work = await legacyJob();
    await storage.write(key:'$prefix$oldId', value:old.replaceAll('retired-secret', 'changed'));
    await tick();
    expect(sent, isEmpty);
    final id = work['id'] as String;
    expect((await store.get(id))['status'], 'paused');
    await store.resume(id);
    await tick();
    expect(sent.single.url.toString(), FirstChannelPlan.endpoint);
  });

  test('legacy job without any binding cannot charge a newly configured account', () async {
    final work = await legacyJob();
    final legacy = Map<String, dynamic>.of(work)
      ..remove('api_profile_id')
      ..remove('work_pair_v1');
    expect(await store.write(work, legacy), isTrue);
    await const FirstChannelPlan().save(secure);
    await tick();
    expect(sent, isEmpty);
    final id = work['id'] as String;
    expect((await store.get(id))['status'], 'paused');
    await store.resume(id);
    await tick();
    expect(sent.single.url.toString(), liveUrl);
  });

  test('retired job with disabled subscription uses only the current first account', () async {
    await legacyJob();
    await const FirstChannelPlan().save(secure);
    await tick();
    expect(sent.single.url.toString(), liveUrl);
    expect(sent.single.headers['authorization'], 'Bearer live-secret');
    expect((jsonDecode(sent.single.body) as Map)['model'], 'art-model');
  });

  test('official configuration failure keeps a private draft resumable', () async {
    await const FirstChannelPlan().save(secure);
    final work = await legacyJob(autonomous: true);
    await tick(denied: true);
    final id = work['id'] as String;
    final saved = await store.get(id);
    expect(sent.single.url.toString(), liveUrl);
    expect(saved['status'], 'paused');
    expect(saved['preempt'], 'subscription_config');
    expect((await store.restoreChoices()).map((choice) => choice.id), contains(id));
  });

  test('account change during quota denial prevents a late paid request', () async {
    final work = await legacyJob();
    await tick(changeDuringRequest:true);
    expect(sent.single.url.toString(), FirstChannelPlan.endpoint);
    final saved = await store.get(work['id'] as String);
    expect(saved['status'], 'paused');
    expect(saved['attempts'], 0);
    expect(saved['tool_calls'], 0);
  });

  test('checkpointed append is drained once before rebinding, without a model replay', () async {
    final work = await legacyJob();
    final id = work['id'] as String;
    final agent = CreativeWorkspace.create(id, work['request_id'] as String);
    CreativeWorkspace.edit(agent, {'path':'index.html', 'mode':'replace', 'content':'A', 'expected_hash':''});
    final pending = [fixture.write('A'), fixture.write('B', before:CreativeContract.hash('A'), mode:'append')];
    pending[0]['id'] = 'first';
    pending[1]['id'] = 'second';
    agent['pending'] = pending;
    agent['next_tool'] = 1;
    agent['history'] = [
      {'role':'assistant', 'reasoning_content':'continue', 'content':'',
       'tool_calls':pending.map((c) => {'id': c['id'], 'type':'function',
         'function': {'name':c['name'], 'arguments':c['arguments']}}).toList()},
      {'role':'tool', 'tool_call_id':'first', 'content':'{"saved":true}'}
    ];
    expect(await store.write(work, {...work,'status':'building'},
        extra:{CreativeWorkspace.key(id):jsonEncode(agent)}), isTrue);
    Future<String?> index() async => CreativeWorkspace.files(
      CreativeContract.decode(await db.getSetting(CreativeWorkspace.key(id))))['index.html'];
    await tick();
    expect(sent, isEmpty);
    expect(await index(), 'AB');
    expect((await store.get(id))['api_profile_id'], oldId);
    await tick();
    expect(sent.single.url.toString(), FirstChannelPlan.endpoint);
    expect(await index(), 'AB');
    expect((await store.get(id))['api_profile_id'], (await secure.workConnection())!.id);
  });
}
