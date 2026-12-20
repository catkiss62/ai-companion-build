import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/ai/background_cost_policy.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/m_plan_quota.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_spend.dart';
import 'package:ai_companion_localfirst/core/diagnostics/daily_balance_spend.dart';
import 'package:ai_companion_localfirst/core/diagnostics/model_usage_telemetry.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/reflection/deep_reflection_engine.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_store.dart';
import 'package:ai_companion_localfirst/features/creative/balance_with_spend.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_work_queue.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, Object?> _quota({
  int status = 1,
  Object? used = '19%',
  DateTime? reset,
}) => {
  'base_resp': {'status_code': 0},
  'model_remains': [
    {'model_name': 'not-general', 'current_weekly_status': 2},
    {'model_name': 'general', 'current_interval_status': 2,
      'current_weekly_status': status, 'current_weekly_used_percent': used,
      'weekly_end_time': (reset ?? DateTime.now().add(const Duration(days: 2))).millisecondsSinceEpoch},
  ],
};

Future<void> pick(WidgetTester tester,String target,{bool settle=true}) async {
  await tester.tap(find.byKey(const ValueKey('balance-picker')));
  await tester.pumpAndSettle();
  expect(find.text('侧栏余额'),findsOneWidget);
  final where=find.byKey(ValueKey('account-$target'));
  await tester.ensureVisible(where);
  await tester.pump();
  await tester.tap(where);
  if(settle) await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final secure = SecureConfig.forTesting(const FlutterSecureStorage());

  test('use the shared weekly pool, independent of five-hour status and local time', () {
    final reset = DateTime.fromMillisecondsSinceEpoch(DateTime.now().millisecondsSinceEpoch, isUtc: true).add(const Duration(days: 1));
    final value = MPlanQuota.parse(_quota(reset: reset))!;
    expect(value.exhausted, isFalse);
    expect(value.remainingPercent, 81);
    expect(value.resetsAt, reset);
    expect(MPlanQuota.parse(_quota(status: 2, used: null))!.remainingPercent, 0);
    expect(MPlanQuota.parse(_quota(status: 3))!.unlimited, isTrue);
    expect(MPlanQuota.parse(_quota(status: 3))!.remainingPercent, isNull);
    expect(MPlanQuota.parse(_quota(used: '99.8%'))!.remainingPercent, closeTo(.2, .0001));
    expect(MPlanQuota.parse(_quota(reset: reset), now: reset), isNull);
    expect(MPlanQuota.parse(_quota(status: 9)), isNull);
    expect(MPlanQuota.parse(_quota(used: 'unavailable')), isNull);
    expect(MPlanQuota.parse({..._quota(), 'base_resp': {'status_code': 2062}}), isNull);
    expect(MPlanQuota.parse({'model_remains': []}), isNull);
  });

  test('same-key requests coalesce; late responses cannot replace a refreshed/key-isolated value', () async {
    const a = 'quota-test-key-A', b = 'quota-test-key-B';
    final ready = Completer<void>();
    var calls = 0;
    http.Client factory() => MockClient((request) async {
      calls++;
      expect(request.url.toString(), 'https://api.minimax.cn/backend/account/token_plan/remains_percent');
      expect(request.method, 'GET');
      expect(request.headers['authorization'], 'Bearer $a');
      await ready.future;
      return http.Response(jsonEncode(_quota(status: 2)), 200);
    });
    final old = MPlanQuota.read(a, clientFactory: factory);
    final same = MPlanQuota.read(a, refresh: true, clientFactory: factory);
    expect(identical(old, same), isTrue);
    MPlanQuota.invalidate(a);
    final next = await MPlanQuota.read(a, clientFactory: () => MockClient(
        (_) async => http.Response(jsonEncode(_quota()), 200)));
    ready.complete();
    expect((await old)!.exhausted, isTrue);
    expect(calls, 1);
    expect(MPlanQuota.cached(a), next);
    expect(MPlanQuota.cached(b), isNull);
    expect(await MPlanQuota.read(a, clientFactory: factory), next);
    expect(calls, 1);
    final failed = await MPlanQuota.read(a, refresh: true,
      clientFactory: () => MockClient((_) async => http.Response('', 429)));
    expect(failed, isNull);
    expect(MPlanQuota.cached(a), isNull);
    expect(await MPlanQuota.read(a, clientFactory: factory), isNull);
    expect(calls, 1);
  });

  group('device-local plans', () {
    late AppDatabase db;
    final instant = DateTime.parse('2026-11-02T16:00:00+08:00');
    const official = 'https://api.deepseek.com/chat/completions';
    const plan = FirstChannelPlan(enabled: true, apiKey: 'plan-quota-test', model:'MiniMax-M4', allowCredits: false);
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'official-test'});
      await plan.save(secure);
    });
    tearDown(() async => db.closeForTesting());

    for (final wish in [true, false]) {
      test('${wish ? "wish" : "reflection"} deferral only blocks the same account and material', () async {
        final end = BackgroundCostPolicy.peakEnd(instant)!;
        final attempt = wish ? WishEngine.attemptKey : DeepReflectionEngine.attemptKey;
        final receipt = wish ? WishEngine.diagnosticKey : DeepReflectionEngine.attemptStateKey;
        const noteKey = 'companion_wish_reviewed_note_attempt_v21';
        await db.insertMessage(ChatMessage(id: 'original', role: 'user',
            content: '我觉得可以保留不确定，不用马上下结论',
            createdAt: instant.subtract(const Duration(minutes: 5))));
        await db.setSetting(attempt, '1');
        if (wish) {
          await db.setSetting(WishEngine.generationKey, '2');
          await db.setSetting(noteKey, 'prior');
          await db.setSetting(WishStore.pendingReviewKey, 'note-a');
        }
        var calls = 0;
        Future<bool> run(DateTime now) {
          Future<Map<String, dynamic>?> review(Map<String, Object?> _) async {
            calls++;
            if (now.isBefore(end)) throw BackgroundCostDeferred(end);
            return null;
          }
          return wish
              ? WishEngine(db, reviewer: review).maybeRefresh(now: now)
              : DeepReflectionEngine(db, reviewer: review).maybePrepare(now: now);
        }

        await run(instant);
        expect(calls, 1);
        expect(await db.getSetting(attempt), '1');
        if (wish) {
          expect(await db.getSetting(WishEngine.generationKey), '2');
          expect(await db.getSetting(noteKey), 'prior');
          expect(await db.getSetting(WishStore.pendingReviewKey), 'note-a');
        }
        final saved = (await db.getSetting(receipt))!;
        expect(jsonDecode(saved)['next_eligible_at'], end.millisecondsSinceEpoch);
        expect(saved, isNot(contains(plan.apiKey)));
        expect(saved, isNot(contains('official-test')));
        await run(instant.add(const Duration(minutes: 1)));
        expect(calls, 1);

        await const FirstChannelPlan(enabled: true, apiKey: 'replacement',model:'MiniMax-M4').save(secure);
        await run(instant.add(const Duration(minutes: 2)));
        expect(calls, 2);
        if (wish) {
          await db.setSetting(WishStore.pendingReviewKey, 'note-b');
        } else {
          await db.insertMessage(ChatMessage(id: 'fresh', role: 'user',
              content: '我有了新的想法', createdAt: instant.add(const Duration(minutes: 2))));
        }
        await run(instant.add(const Duration(minutes: 3)));
        expect(calls, 3);
        await run(instant.add(const Duration(minutes: 4)));
        expect(calls, 3);
        await run(end);
        expect(calls, 4);
        expect(await db.getSetting(attempt), '${end.millisecondsSinceEpoch}');
      });
    }

    test('Flash subscription follows the selected role and only opt-in lanes',() async {
      const flash=FirstChannelPlan(enabled:true,apiKey:'fixture',workModel:'MiniMax-M4');
      await flash.save(secure);
      expect(await BackgroundCostPolicy.deferredUntil(db,instant,config:secure),
          BackgroundCostPolicy.peakEnd(instant));
      expect(await BackgroundCostPolicy.deferredUntil(db,instant,config:secure,
          role:FirstChannelRole.work),isNull);
      await const FirstChannelPlan(enabled:true,apiKey:'fixture',model:'MiniMax-M4',
          workModel:'deepseek-FLASH').save(secure);
      expect(await BackgroundCostPolicy.deferredUntil(db,instant,config:secure,
          role:FirstChannelRole.work),isNotNull);
      expect(await BackgroundCostPolicy.deferredUntil(db,instant,config:secure),isNull);
      Future<DateTime?> dispatch(String lane,DateTime time)=>BackgroundCostPolicy.officialDelay(
          lane,endpoint:FirstChannelPlan.endpoint,model:'DeepSeek-Flash',now:time);
      expect(await dispatch('nightly_dream',instant),isNull);
      await BackgroundCostPolicy.deferrable(db,() async {
        for(final lane in ['nightly_dream','creative_build','creative_inspiration','deep_reflection',
            'conversation_summary','companion_wish','qq_archive_memory','qq_group_expression_learning']){
          expect(await dispatch(lane,instant),isNotNull);
          expect(await dispatch(lane,DateTime.parse('2026-11-02T18:00:00+08:00')),isNull);
          expect(await dispatch(lane,DateTime.parse('2026-11-07T11:00:00+08:00')),isNull);
        }
        expect(await dispatch('qq_group_reply',instant),isNull);
        await db.setSetting(BackgroundCostPolicy.enabledKey,'0');
        expect(await dispatch('nightly_dream',instant),isNull);
      });
    });

    test('defer only a paid official background leg, not an available plan or manual run', () async {
      Future<DateTime?> check(String lane) => BackgroundCostPolicy.officialDelay(
          lane, endpoint: official, model: 'deepseek-flash', now: instant);
      expect(await BackgroundCostPolicy.deferredUntil(db, instant, config: secure), isNull);
      expect(await BackgroundCostPolicy.deferredUntil(db, instant, config: secure,
          role: FirstChannelRole.work), isNotNull); // no subscription work model
      expect(await BackgroundCostPolicy.deferredUntil(db, instant, config: secure,
          role: FirstChannelRole.direct), isNotNull);
      expect(await check('creative_build'), isNull);
      await BackgroundCostPolicy.deferrable(db, () async {
        expect(await check('creative_build'), BackgroundCostPolicy.peakEnd(instant));
        expect(await check('qq_group_reply'), isNull);
        expect(await BackgroundCostPolicy.deferrable(db, () => check('creative_build'), enabled: false), isNull);
        expect(await check('conversation_summary'), isNotNull);
      });
      await MPlanQuota.read(plan.apiKey,
        clientFactory: () => MockClient((_) async => http.Response(jsonEncode(_quota(status: 2)), 200)));
      expect(await BackgroundCostPolicy.deferredUntil(db, instant, config: secure), isNotNull);
      const credits = FirstChannelPlan(enabled: true, apiKey: 'plan-quota-test', model:'MiniMax-M4',workModel: 'custom');
      await credits.save(secure);
      await MPlanQuota.read(plan.apiKey,
        clientFactory: () => MockClient((_) async => http.Response(jsonEncode(_quota(status: 2)), 200)));
      expect(await BackgroundCostPolicy.deferredUntil(db, instant, config: secure,
        role: FirstChannelRole.work), isNull);
      await secure.writePlanBackoff('work', jsonEncode({'hash': credits.fingerprint, 'reason': 'quota',
        'until': DateTime.now().add(const Duration(minutes: 1)).millisecondsSinceEpoch}));
      expect(await BackgroundCostPolicy.deferredUntil(db, instant, config: secure,
        role: FirstChannelRole.work), isNotNull);
      expect(await BackgroundCostPolicy.deferredUntil(db, instant, config: secure), isNull);
      await db.setSetting(BackgroundCostPolicy.enabledKey, '0');
      expect(await BackgroundCostPolicy.deferrable(db, () => check('creative_build')), isNull);
    });

    test('audit612b-usage', () async {
      Future<void> post(String tag, String lane) => ModelUsageTelemetry.record(db, DeepSeekUsageEvent(
        lane: lane, executionId: tag, inputTokens: 15, outputTokens: 2,
        cacheHitTokens: 4, cacheMissTokens: 11, streaming: true, provider: 'deepseek',
        promptShape: const DeepSeekPromptShape(messages: [],toolCount:0,toolCharacters:0,toolHash:'')));
      Future<int> count() async => (jsonDecode((await db.getSetting(ModelUsageTelemetry.settingKey))!) as List).length;
      await post('s1','final_reply');
      await post('s2','qq_private_reply');
      final before=await count();
      expect(before,2);
      final delta=<int>[];
      for (int i=0;i<3;i++) {
        final n=await count();
        await Future.wait([post('x$i','final_reply'),post('y$i','qq_private_reply')]);
        delta.add((await count())-n);
      }
      final now=DateTime.now();
      await Future.wait([for (int k=0;k<2;k++) ModelUsageTelemetry.recordPlanAttempt(db,{
        'at':now.millisecondsSinceEpoch, 'id':'receipt$k', 'lane':'final_reply',
        'usage':{'prompt_tokens':15,'completion_tokens':2}})]);
      final held=(await ModelUsageTelemetry.planDaily(db,now:now))['total'];
      print('AUD612B charge serial=$before parallelPairIncrements=$delta separatePlan=$held');
    });

    test('audit612b-credits', () async {
      final paths=<String>[];
      for (final credits in [false,true]) {
        await FirstChannelPlan(enabled:true, apiKey:plan.apiKey, model:plan.model,
            allowCredits:credits).save(secure);
        for (final q in [1,2,0]) {
          MPlanQuota.invalidate(plan.apiKey);
          var gets=0;
          final picked=await http.runWithClient(() => FirstChannelSession().request<String>(
            secure:secure, apiKey:'official-test',endpoint:official, model:'deepseek-v4-flash',
            timeout:const Duration(seconds:10),usageLane:'final_reply',
            send:(target,budget) async => target.isPlan?'plan':'official'),
            ()=>MockClient((req) async {
              gets++;
              return q==0?http.Response('',429):http.Response(jsonEncode(_quota(status:q)),200);
            }));
          paths.add('$credits/$q:$picked(get$gets)');
        }
      }
      MPlanQuota.invalidate(plan.apiKey);
      print('AUD612B charge creditsWeekly=$paths');
    });

    test('record on request and usage report once, never bill the plan as unpriced official', () async {
      final event = <String,Object?>{
        'at': DateTime.now().millisecondsSinceEpoch, 'id':'sensitive-id',
        'endpoint': FirstChannelPlan.endpoint, 'provider':'minimax_plan',
        'lane':'qq_private_reply', 'prompt':'private text',
      };
      final metered = {...event, 'usage': {'prompt_tokens':18, 'completion_tokens':4,
        'completion_tokens_details': {'reasoning_tokens': 2}}};
      await DailySpend.record(db, event);
      await ModelUsageTelemetry.recordPlanAttempt(db, event);
      await ModelUsageTelemetry.recordPlanAttempt(db, metered);
      await ModelUsageTelemetry.recordPlanAttempt(db, event);
      await ModelUsageTelemetry.recordPlanAttempt(db, {...event, 'id':'missing-usage',
        'lane':'unknown private lane'});
      final result = await ModelUsageTelemetry.planDaily(db);
      expect(result['total'], {'attempts':2,'reported':1,'inputTokens':18,'outputTokens':4});
      expect((result['byCategory'] as Map).keys, unorderedEquals(['qq', 'other']));
      expect((await DailySpend.diagnostics(db))['byCategory'], isEmpty);
      final rows = await (await db.database).query('settings', where:'key GLOB ?',
        whereArgs:['${ModelUsageTelemetry.planPrefix}*']);
      for (final secret in ['sensitive-id','private text','unknown private lane','api.minimax.cn']) {
        expect(jsonEncode(rows), isNot(contains(secret)));
      }
    });

    test('QQ maintenance deferral preserves retry allowance and ownership', () async {
      final sql = await db.database;
      await sql.insert('qq_conversations', {'id':'sample','scope':'test','kind':'group','target':'demo'});
      final id = await QqWorkQueue.register(sql,kind:'summary',cid:'sample',sources:[2],
        identity:'test',permit:{},now:1);
      final token = (await QqWorkQueue.begin(sql,id,2))!;
      await QqWorkQueue.defer(db,id,'stale',3,instant);
      expect(await QqWorkQueue.current(sql,id,token),isTrue);
      await QqWorkQueue.defer(db,id,token,3,instant);
      await QqWorkQueue.fail(db,id,token,4);
      expect(await QqWorkQueue.due(sql,'sample','summary',5),isNull);
      final due = await QqWorkQueue.due(sql,'sample','summary',instant.millisecondsSinceEpoch);
      expect(due!['attempts'],0);
    });
  });

  testWidgets('sidebar keeps the last tap after reopening, restarting and disabling a plan', (tester) async {
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('balance-pref-');
      final file = '${root.path}/preferences.db';
      var db = await AppDatabase.createForTesting(databaseFactoryFfi, path:file);
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'official-test'});
      const plan = FirstChannelPlan(enabled:true, apiKey:'widget-test');
      await plan.save(secure);
      const official = 'DeepSeek 余额：¥7.00';
      final start = find.text(official);
      final quota = find.textContaining('周剩余 81%');
      final spend = find.textContaining('今日：');
      var reads = 0;
      Future<void> waitFor(Finder finder) async {
        for (var i = 0; i < 150 && finder.evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds:10));
          await tester.pump();
        }
        expect(finder,findsOneWidget);
      }
      Future<void> close() => tester.pumpWidget(const SizedBox());
      Future<void> open() async {
        await tester.pumpWidget(MaterialApp(home:Scaffold(body:BalanceWithSpend(
          database:db,secure:secure,balance:Future.value(official),
          readQuota:(_) async { reads++; return MPlanQuota.parse(_quota()); },
        ))));
      }
      try {
        await open();
        await waitFor(start);
        expect(reads,0);
        await pick(tester,'m_plan',settle:false);
        // Closing immediately must not discard a pending preference write.
        await close();
        await open();
        expect(spend,findsNothing);
        await waitFor(quota);
        expect(spend,findsNothing);
        await close();

        await db.closeForTesting();
        db = await AppDatabase.createForTesting(databaseFactoryFfi, path:file, reopenExisting:true);
        await open();
        await waitFor(quota);
        expect(start, findsNothing);
        await close();
        final before = reads;
        await const FirstChannelPlan().save(secure);
        await open();
        await waitFor(start);
        expect(spend,findsOneWidget);
        expect(reads,before);
        await pick(tester,'aliyun');
        await waitFor(find.textContaining('未配置 RAM'));
        expect(spend,findsNothing);
        await pick(tester,'openrouter');
        await waitFor(find.textContaining('未配置 JEV'));
        await pick(tester,'deepseek');
        await close();

        await plan.save(secure);
        await open();
        await waitFor(start);
        await pick(tester,'m_plan');
        await waitFor(quota);
        // Closing right after picking a different balance still saves the last choice.
        await pick(tester,'deepseek');
        await pick(tester,'m_plan');
        await pick(tester,'deepseek',settle:false);
        await close();
        await open();
        await waitFor(start);
        expect(quota,findsNothing);
        expect(spend,findsOneWidget);
        expect((await FirstChannelPlan.read(secure)).fingerprint,plan.fingerprint);
      } finally {
        await close();
        await db.closeForTesting();
        await root.delete(recursive:true);
      }
    });
  });

  testWidgets('only the official view shows daily spend, even during quota loading and failure', (tester) async {
    await tester.runAsync(() async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'official-test'});
      const plan = FirstChannelPlan(enabled:true, apiKey:'widget-test');
      await plan.save(secure);
      const official = 'DeepSeek 余额：¥1.23';
      final dailySpend = find.textContaining('今日：');
      final firstRead = Completer<MPlanQuota?>();
      var queries = 0;
      try {
        final now = DateTime.now();
        final start = DateTime(now.year, now.month, now.day, 8);
        for (final (i, amount) in ['1.73', '1.23'].indexed) {
          final at = start.add(Duration(minutes:i));
          expect(await DailyBalanceSpend.record(db,
            accountId: DailyBalanceSpend.account('official-test'),
            balances: {'CNY': DailyBalanceSpend.parseAmount(amount)!},
            requestedAt: at, observedAt: at, fence:(await db.captureBrainWorkFence())!,
          ), isTrue);
        }
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: BalanceWithSpend(
          database:db, secure:secure, balance:Future.value(official),
          readQuota:(key) => ++queries == 1 ? firstRead.future : Future<MPlanQuota?>.value(),
        ))));
        await tester.pumpAndSettle();
        for (var i = 0; i < 100 && find.text('今日：-¥0.50').evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(find.text(official),findsOneWidget);
        expect(find.text('今日：-¥0.50'), findsOneWidget);
        await pick(tester,'m_plan');
        await tester.pumpAndSettle();
        expect(find.text('M Plan 查询中…'), findsOneWidget);
        expect(dailySpend, findsNothing);
        firstRead.complete(MPlanQuota.parse(_quota()));
        await tester.pumpAndSettle();
        expect(find.textContaining('周剩余 81%'),findsOneWidget);
        expect(find.text(official),findsNothing);
        expect(dailySpend, findsNothing);
        await pick(tester,'deepseek');
        await tester.pumpAndSettle();
        expect(find.text(official),findsOneWidget);
        expect(dailySpend, findsOneWidget);
        await tester.tap(dailySpend);
        await tester.pumpAndSettle();
        expect(find.text('今日消耗'), findsOneWidget);
        await tester.tap(find.text('知道了'));
        await tester.pumpAndSettle();
        await pick(tester,'m_plan');
        await tester.pumpAndSettle();
        expect(find.text('M Plan 周额度暂时无法查询'), findsOneWidget);
        expect(dailySpend, findsNothing);
        await pick(tester,'deepseek');
        await tester.pumpAndSettle();
        expect(find.text('今日：-¥0.50'), findsOneWidget);
        expect((await FirstChannelPlan.read(secure)).fingerprint,plan.fingerprint);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await db.closeForTesting();
      }
    });
  });
}
