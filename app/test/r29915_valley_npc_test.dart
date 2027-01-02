import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_spend.dart';
import 'package:ai_companion_localfirst/core/diagnostics/model_usage_telemetry.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/valley/valley_decision.dart';
import 'package:ai_companion_localfirst/core/valley/valley_decision_grant.dart';
import 'package:ai_companion_localfirst/core/valley/valley_notebook.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import 'r2981_valley_consent_test.dart' show Console;
import 'r2995_valley_notebook_test.dart' show plantNote, suggestion;
import 'valley_fishing_test.dart' show original, failure;

typedef _Json = Map<String, Object?>;

http.Response _reply({
  String text = '镇民回答',
  String finish = 'stop',
  bool tool = false,
}) {
  final frame = jsonEncode({
    'choices': [
      {
        'delta': {
          'content': text,
          'reasoning_content': '不公开的推理',
          if (tool)
            'tool_calls': [
              {
                'index': 0,
                'id': 'unexpected',
                'type': 'function',
                'function': {'name': 'go', 'arguments': '{}'},
              },
            ],
        },
        'finish_reason': finish,
      },
    ],
    'usage': {
      'prompt_tokens': 11,
      'completion_tokens': 3,
      'prompt_cache_hit_tokens': 4,
      'prompt_cache_miss_tokens': 7,
    },
  });
  return http.Response(
    'data: $frame\n\ndata: [DONE]\n\n',
    200,
    headers: {'content-type': 'text/event-stream; charset=utf-8'},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  String uuid() => const Uuid().v4();
  late AppDatabase db;
  late Database gate;
  late SecureConfig secure;
  late ValleyDecisionGrant grant;
  late Console console;
  late String task, epoch, wake, grantId, origin;
  late Future<http.Response> Function() answer;
  late ValleyDecision service;
  Future<void> Function()? beforeDispatch;
  var reserved = false;
  final posts = <http.Request>[];
  final events = <DeepSeekUsageEvent>[];
  final traces = <_Json>[];
  http.Client wire() => MockClient((r) async {
    posts.add(r);
    return answer();
  });
  ValleyDecision start() => ValleyDecision(
    db,
    grant,
    console.play,
    (_) async {
      if (reserved && beforeDispatch != null) {
        final action = beforeDispatch!;
        beforeDispatch = null;
        await action();
      }
      return true;
    },
    secure: secure,
    clientFactory: () {
      reserved = true;
      return DeepSeekClient(
        secureConfig: secure,
        client: wire(),
        streamClientFactory: wire,
        thirdClientFactory: () => throw StateError('third channel'),
        onUsage: (event) async {
          events.add(event);
        },
      );
    },
  );
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    secure = SecureConfig.forTesting(const FlutterSecureStorage());
    await secure.writeApiKey('official-fixture');
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    gate = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    console = Console();
    await console.d.bind();
    grant = ValleyDecisionGrant(console.d.link, storage: gate);
    task = uuid();
    epoch = uuid();
    wake = uuid();
    grantId = uuid();
    origin = 'manual';
    posts.clear();
    events.clear();
    traces.clear();
    beforeDispatch = null;
    reserved = false;
    answer = () async => _reply();
    service = start();
    final previousPlan = DeepSeekClient.planCostRecorder;
    final previousOfficial = DeepSeekClient.costRecorder;
    final previousTrace = FirstChannelTrace.writer;
    addTearDown(() {
      DeepSeekClient.planCostRecorder = previousPlan;
      DeepSeekClient.costRecorder = previousOfficial;
      FirstChannelTrace.writer = previousTrace;
    });
    DeepSeekClient.planCostRecorder = (row) =>
        ModelUsageTelemetry.recordPlanAttempt(db, row);
    DeepSeekClient.costRecorder = (row) => DailySpend.record(db, row);
    FirstChannelTrace.writer = (row) async {
      traces.add(row);
    };
  });
  tearDown(() async {
    await gate.close();
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });
  _Json envelope(String type, int seq) => {
    'v': 1,
    'id': uuid(),
    'type': type,
    'expiresAt': DateTime.now().millisecondsSinceEpoch + 90000,
    'key': {
      'task': task,
      'origin': origin,
      'epoch': epoch,
      'wake': wake,
      'seq': seq,
      for (final k in ['saveId', 'branch', 'residentId', 'revision'])
        k: original[k],
    },
    'messages': [
      if (type == 'decide') {'role': 'user', 'content': '居民专用内容'},
    ],
    'tools': [],
  };
  _Json town({int seq = 2, bool summary = false, _Json patch = const {}}) => {
    ...envelope(summary ? 'npc_summary' : 'npc_reply', seq),
    'npcGrant': grantId,
    'npc': {
      'npcId': 'npc_01',
      'npcName': '晴',
      'residentName': '小蓝',
      'summary': '旧简记',
      'history': '早上好\n你好',
      if (!summary) ...{
        'role': '店员',
        'voice': '爽快',
        'scene': '早上',
        'turn': 1,
        'text': '吃了没',
      },
      ...patch,
    },
  };
  Future<_Json> run(_Json data) =>
      service.decide(jsonEncode(data)).then((s) => jsonDecode(s) as _Json);
  Future<bool> yes() async => true;
  Future<void> begin({bool consent = true}) async {
    await grant.enable(yes);
    if (consent) await grant.enableNpc(current: yes);
    final check = await run(envelope('check', 1));
    expect(check['status'], 'ok');
    if (consent) {
      grantId = check['npcGrant'] as String;
      expect(grantId, isNot(await grant.token()));
    } else {
      expect(check.containsKey('npcGrant'), false);
    }
    final first = await run(envelope('decide', 1));
    expect(first['status'], 'ok');
    expect(first['npcGrant'], consent ? grantId : null);
    reserved = false;
  }

  test(
    'legacy decision grant alone cannot spend on town speech, including after reopening',
    () async {
      await gate.execute(
        'CREATE TABLE consent (slot INTEGER PRIMARY KEY, token TEXT, session TEXT)',
      );
      final token = '${console.d.token!.split(".").last}.${uuid()}';
      await gate.insert('consent', {'slot': 1, 'token': token});
      expect(await grant.token(), token);
      expect(await grant.npcEnabled(), false);
      await begin(consent: false);
      final raw = town();
      final denied = await run(raw);
      expect(denied, {
        'v': 1,
        'id': raw['id'],
        'status': 'denied',
        'outcome': 'not_sent',
        'npcLocal': true,
      });
      expect(posts, hasLength(1));
      service = start();
      final replay = await run(raw);
      expect(replay['outcome'], 'unknown');
      expect(replay.containsKey('npcLocal'), false);
      expect((await run(envelope('decide', 3)))['status'], 'ok');
      expect(posts, hasLength(2));
    },
  );

  test(
    'grant is separate, survives restart and invalidates on disable, regrant, binding or decision change',
    () async {
      await expectLater(grant.enableNpc(current: yes), failure('unbound'));
      await begin();
      grant = ValleyDecisionGrant(console.d.link, storage: gate);
      expect(await grant.npcEnabled(), true);
      await grant.disableNpc();
      expect(await grant.npcEnabled(), false);
      expect(await grant.token(), isNotNull);
      await grant.enableNpc(current: () async => await grant.token() != null);
      final second = await run(envelope('check', 1));
      expect(second['npcGrant'], isNot(grantId));
      expect((await run(town()))['npcLocal'], true);
      await grant.enable(yes);
      expect(await grant.npcEnabled(), false);
      await grant.enableNpc(current: yes);
      final old = console.d.token;
      console.d.token = null;
      expect(await grant.npcEnabled(), false);
      console.d.token = old;
      await grant.disable();
      expect(await grant.npcEnabled(), false);
      expect(await gate.query('npc_consent'), isEmpty);
      expect(posts, hasLength(1));
    },
  );

  test(
    'interrupted confirmation cannot cancel a newer permission or change resident controls',
    () async {
      await grant.enable(yes);
      final owner = await grant.token();
      await expectLater(
        grant.enableNpc(
          current: () async {
            if (!await grant.npcEnabled()) return true;
            await grant.enableNpc(current: yes);
            return false;
          },
        ),
        failure('interrupted'),
      );
      expect(await grant.npcEnabled(), true);
      expect(await grant.token(), owner);
      expect(posts, isEmpty);
    },
  );

  test(
    'an invalid local NPC grant cannot leak raw data or block ordinary decisions',
    () async {
      await begin();
      await gate.update('npc_consent', {'nonce': 'damaged local content'});
      expect(await grant.npcEnabled(), false);
      final result = await run(envelope('decide', 2));
      expect(result['status'], 'ok');
      expect(result.containsKey('npcGrant'), false);
      expect((await run(town(seq: 3)))['npcLocal'], true);
      expect(posts, hasLength(2));
    },
  );

  test(
    'concurrent replay joins one reply while a different request cannot spend the same step',
    () async {
      await begin();
      final entered = Completer<void>();
      final finish = Completer<http.Response>();
      answer = () async {
        entered.complete();
        return finish.future;
      };
      final data = town();
      final first = run(data);
      await entered.future;
      final replay = run(data);
      final second = await run(town());
      expect(second['status'], 'denied');
      expect(second['outcome'], 'unknown');
      finish.complete(_reply());
      expect(await replay, await first);
      expect(posts, hasLength(2));
      expect(events.where((e) => e.lane == 'valley_npc_reply'), hasLength(1));
    },
  );

  for (final plan in [false, true]) {
    test(
      'reply and summary are isolated and metered separately with Flash (plan=$plan)',
      () async {
        await db.setSetting('deepseek_model', 'deepseek-v4-pro');
        await db.setSetting('personality_base_key', 'playful');
        await db.setSetting('personality_posture_key', 'equal');
        if (plan) {
          await const FirstChannelPlan(
            enabled: true,
            apiKey: 'plan-fixture',
            model: 'DeepSeek-Pro',
          ).save(secure);
        }
        final note = await plantNote(
          db,
          ValleyNotebook(db, link: console.d.link),
        );
        await begin();
        final reply = await run(town());
        expect(reply['content'], '镇民回答');
        expect(reply['toolCalls'], isEmpty);
        expect(
          reply.keys,
          unorderedEquals(['v', 'id', 'status', 'content', 'toolCalls']),
        );
        final summary = await run(town(seq: 3, summary: true));
        expect(summary['status'], 'ok');
        expect((await run(envelope('decide', 4)))['status'], 'ok');
        expect(posts, hasLength(4));
        expect(events.map((e) => e.lane), [
          'valley_decision',
          'valley_npc_reply',
          'valley_npc_summary',
          'valley_decision',
        ]);
        expect(traces.map((e) => e['lane']), events.map((e) => e.lane));
        for (final i in [0, 1, 2, 3]) {
          final raw = utf8.decode(posts[i].bodyBytes);
          final body = jsonDecode(raw) as Map;
          expect(
            posts[i].url.toString(),
            plan ? FirstChannelPlan.endpoint : DeepSeekClient.defaultEndpoint,
          );
          if (i == 0 || i == 3) {
            expect(raw, contains('松弛、会逗弄'));
            expect(raw, contains(suggestion));
            expect(body['model'], plan ? 'DeepSeek-Pro' : 'deepseek-v4-pro');
            continue;
          }
          expect(body['model'], plan ? 'DeepSeek-Flash' : 'deepseek-v4-flash');
          expect(body['thinking'], {'type': 'disabled'});
          expect(
            body[plan ? 'max_completion_tokens' : 'max_tokens'],
            i == 1 ? 448 : 640,
          );
          expect(body.containsKey('tools'), false);
          expect(body['messages'], hasLength(2));
          for (final field in ['镇民', '晴', '小蓝', '旧简记']) {
            expect(raw, contains(field));
          }
          for (final secret in [
            '居民专用内容',
            '松弛、会逗弄',
            '小鲸鱼',
            suggestion,
            note.user.content,
            note.assistant.content,
            note.ticket.identity,
            grantId,
            task,
            'npc_01',
          ]) {
            expect(raw, isNot(contains(secret)));
          }
          expect(raw.contains('吃了没'), i == 1);
        }
        final report = plan
            ? await ModelUsageTelemetry.planDaily(db)
            : await DailySpend.diagnostics(db);
        final detail = report['byValleyUse'] as Map;
        expect((report['total'] as Map)['attempts'], 4);
        expect((report['byCategory'] as Map)['valley']['attempts'], 4);
        expect(detail['valley_npc_reply']['attempts'], 1);
        expect(detail['valley_npc_summary']['attempts'], 1);
        expect(detail['valley_decision']['attempts'], 2);
        for (final secret in ['旧简记', '吃了没', '镇民回答', grantId]) {
          expect(
            jsonEncode([report, traces, await gate.query('steps')]),
            isNot(contains(secret)),
          );
        }
      },
    );
  }

  test(
    'malformed, stale, mixed or oversize inputs never reach the model',
    () async {
      await begin();
      for (final data in [
        town(seq: 1),
        town(seq: 3),
        town(patch: {'npcId': 'bot_1'}),
        town(patch: {'role': '店\n员'}),
        town(patch: {'turn': 4}),
        town(patch: {'turn': 1.0}),
        town(patch: {'turn': 0}),
        town(patch: {'text': '白' * 401}),
        town(patch: {'history': '合法换行\n不合法控制\x85'}),
        town(patch: {'notebook': 'secret'}),
        town(patch: {'history': '白' * 4501}),
        town(summary: true, patch: {'history': ''}),
        town(summary: true, patch: {'history': '白' * 16001}),
        town(summary: true, patch: {'turn': 2}),
        town(summary: true, patch: {'summary': '白' * 601}),
        town()..remove('npcGrant'),
        town()..['npcGrant'] = 'invalid',
        town()..['looks'] = [],
        town()..['savedViews'] = false,
        town()..['savedReplays'] = true,
        town()
          ..['messages'] = [
            {'role': 'user', 'content': 'leak'},
          ],
        town()
          ..['tools'] = [
            {
              'type': 'function',
              'function': {'name': 'go', 'parameters': {}},
            },
          ],
        town()..['type'] = 'decide',
        envelope('decide', 2)..['npcGrant'] = grantId,
        town()..['key'] = {...(town()['key'] as _Json), 'residentId': 'other'},
        town()..['key'] = {...(town()['key'] as _Json), 'revision': uuid()},
        town()..['key'] = {...(town()['key'] as _Json), 'epoch': uuid()},
        town()..['key'] = {...(town()['key'] as _Json), 'extra': 'private'},
      ]) {
        final result = await run(data);
        expect(result['status'], 'denied');
        expect(result.containsKey('npcLocal'), false);
      }
      expect(posts, hasLength(1));
      expect((await run(town()))['status'], 'ok');
      expect(posts, hasLength(2));
    },
  );

  for (final plan in [false, true]) {
    test(
      'revoked after reservation skips only this unsent step, not an ambiguous replay (plan=$plan)',
      () async {
        if (plan) {
          await const FirstChannelPlan(
            enabled: true,
            apiKey: 'plan-fixture',
            model: 'DeepSeek-Pro',
          ).save(secure);
        }
        await begin();
        beforeDispatch = grant.disableNpc;
        final raw = town();
        final result = await run(raw);
        expect(result['npcLocal'], true);
        expect(result['outcome'], 'not_sent');
        expect((await gate.query('steps')).last['phase'], 'skipped');
        expect((await run(raw))['outcome'], 'unknown');
        expect((await run(envelope('decide', 3)))['status'], 'ok');
        expect(posts, hasLength(2));
        final report = plan
            ? await ModelUsageTelemetry.planDaily(db)
            : await DailySpend.diagnostics(db);
        expect((report['total'] as Map)['attempts'], 2);
        expect(
          (report['byValleyUse'] as Map).containsKey('valley_npc_reply'),
          isFalse,
        );
      },
    );
  }

  test(
    'stale response after revocation and immediate re-enable cannot be adopted or retried',
    () async {
      await begin();
      answer = () async {
        await grant.disableNpc();
        await grant.enableNpc(current: yes);
        return _reply();
      };
      final raw = town();
      final late = await run(raw);
      expect(late['status'], 'denied');
      expect(late['outcome'], 'unknown');
      expect(late.containsKey('npcLocal'), false);
      expect(late.containsKey('content'), false);
      expect((await run(raw))['status'], 'denied');
      expect((await run(envelope('decide', 3)))['status'], 'denied');
      expect(posts, hasLength(2));
    },
  );

  test(
    'autonomous NPC request requires the original active task and play grant',
    () async {
      await console.enable();
      await console.play.start();
      task = console.task;
      origin = 'auto';
      await begin();
      console.permit = null;
      expect((await run(town()))['status'], 'denied');
      expect(posts, hasLength(1));
    },
  );

  test(
    'quota denial may fall back to official Flash, subscriptions and official count independently',
    () async {
      await const FirstChannelPlan(
        enabled: true,
        apiKey: 'quota-fixture',
        model: 'DeepSeek-Pro',
      ).save(secure);
      await begin();
      answer = () async => posts.length == 2
          ? http.Response('{"error":{"code":2053}}', 429)
          : _reply();
      expect((await run(town()))['status'], 'ok');
      expect(posts, hasLength(3));
      expect(posts.last.url.toString(), DeepSeekClient.defaultEndpoint);
      expect(jsonDecode(posts.last.body)['model'], 'deepseek-v4-flash');
      for (final r in [
        await ModelUsageTelemetry.planDaily(db),
        await DailySpend.diagnostics(db),
      ]) {
        expect((r['byValleyUse'] as Map)['valley_npc_reply']['attempts'], 1);
      }
    },
  );

  test(
    'subscription disconnect cannot create a second NPC call or charge',
    () async {
      await const FirstChannelPlan(
        enabled: true,
        apiKey: 'timeout-fixture',
      ).save(secure);
      await begin();
      answer = () async => throw TimeoutException('lost');
      final raw = town();
      expect((await run(raw))['outcome'], 'unknown');
      expect((await run(raw))['status'], 'denied');
      expect(posts, hasLength(2));
      final report = await ModelUsageTelemetry.planDaily(db);
      expect((report['total'] as Map)['attempts'], 2);
      expect((report['byValleyUse'] as Map)['valley_npc_reply']['attempts'], 1);
    },
  );

  for (final bad in ['tool', 'length', 'empty', 'long', 'long-summary']) {
    test('NPC cannot return $bad responses as speech', () async {
      await begin();
      answer = () async => _reply(
        tool: bad == 'tool',
        finish: bad == 'length' ? 'length' : 'stop',
        text: switch (bad) {
          'empty' => '  ',
          'long' => '字' * 401,
          'long-summary' => '字' * 601,
          _ => '你好',
        },
      );
      final r = await run(town(summary: bad == 'long-summary'));
      expect(r['status'], 'failed');
      expect(r.containsKey('content'), false);
      expect(posts, hasLength(2));
    });
  }
}
