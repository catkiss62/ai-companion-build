import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_scene_continuity_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_companion_localfirst/core/database/automatic_memory_permit.dart';
import 'package:ai_companion_localfirst/core/database/post_turn_reextract.dart';
import 'package:ai_companion_localfirst/core/memory/memory_maintenance_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const proposal = {
    'memories': [
      {'kind':'user_profile','content':'用户的书桌是橡木做的','importance':.8,'confidence':.95,
        'actor':'user','owner':'user','user_evidence_quote':'我的书桌是橡木做的',
        'subject_key':'user.desk.material','semantic':'current_fact','action':'append'}
    ]
  };
  late AppDatabase db;
  late DeepSeekClient client;
  late int calls;
  String? closureJudgment;
  String requestBody = '';

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-only'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('post_turn_max_attempts', '1');
    await db.setSettingsAtomically({'auto_memory':'1','memory_consolidation_enabled':'0',
        'daily_continuity_enabled':'0','personality_learning_enabled':'0'});
    calls = 0;
    closureJudgment = null;
    requestBody = '';
    client = DeepSeekClient(client: MockClient((request) async {
      calls++;
      requestBody = utf8.decode(request.bodyBytes);
      return http.Response(jsonEncode({'choices': [
        {'message': {'content': jsonEncode(closureJudgment == null ? proposal : {'scene_closure': closureJudgment})}, 'finish_reason': 'stop'}
      ]}), 200, headers: {'content-type': 'application/json; charset=utf-8'});
    }));
  });

  tearDown(() async {
    client.close();
    await db.closeForTesting();
  });

  Future<void> turn(int n, {String text = '我的书桌是橡木做的', String reply = '橡木书桌。'}) async {
    final at = DateTime.now().subtract(Duration(minutes: 10 - n));
    final created = await db.createGenerationTurn(
      user: ChatMessage(id: 'u$n', role: 'user', content: text, createdAt: at),
      assistantMessageId: 'a$n', model: 'deepseek-v4-flash', reasoningEffort: 'high');
    final running = (await db.claimGenerationJob(created.id))!;
    expect(await db.completeGenerationJobIfCurrent(
      jobId: running.id, runToken: running.runToken,
      assistant: ChatMessage(id: 'a$n', role: 'assistant', content: reply,
          createdAt: at.add(const Duration(seconds: 1))),
    ), isTrue);
    await (await db.database).update('post_turn_jobs',
        {'created_at': at.millisecondsSinceEpoch},
        where: 'assistant_message_id = ?', whereArgs: ['a$n']);
  }

  Future<Map<String, Object?>> row(int n) async =>
      (await (await db.database).query('post_turn_jobs',
          where: 'assistant_message_id = ?', whereArgs: ['a$n'])).single;

  Future<void> drain({bool suspended = false, int? maxJobs}) async {
    final worker = suspended
        ? (DeepSeekClient(client: MockClient((_) async => throw StateError('closed')))..close())
        : client;
    final pending = <Future<void>>[];
    await MemoryExtractor(db: db, client: worker, desireEngine: DesireEngine(db))
        .drainPending(retryIfBusy: false, maxJobs: maxJobs, trackMaintenance: pending.add);
    await Future.wait(pending);
    if (suspended) expect(pending, isEmpty);
  }

  for (final judgment in ['rest', 'open', 'unclear']) {
    test('R29.7.16 use only the finished scene judgment for this exact pair: $judgment', () async {
      closureJudgment = judgment;
      final open = judgment == 'open';
      await turn(1, text: open ? '再练一次台词，晚安。' : '我要睡了，今天先到这里。',
          reply: open ? '「嗯，晚安。」' : '「嗯，做个好梦。」');
      final sql = await db.database;
      final pair = await db.recentMessagesForPrompt(limit: 8);
      final at = pair.last.createdAt;
      Future<ProactiveSceneContinuityDecision> check(int minutes) =>
          ProactiveSceneContinuityPolicy.evaluateRecent(sql: sql, recent: pair,
              now: at.add(Duration(minutes: minutes)));
      expect((await check(20)).hold, open);
      await drain();
      expect(calls, 1);
      expect(requestBody, contains('scene_closure'));
      expect((await row(1))['status'], 'done');
      expect((await check(9)).hold, isTrue);
      expect((await check(20)).hold, judgment == 'rest');
      expect((await check(91)).hold, isFalse);
      await sql.rawUpdate("UPDATE messages SET source_revision = source_revision + 1 WHERE id = 'a1'");
      expect((await check(20)).hold, open, reason: 'a stale result must not decide this pair');
    });
  }

  Future<void> restore() async {
    final backup = jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>;
    await db.importAll(backup);
  }

  Future<void> checkpoint({bool applied = false, bool running = false}) async {
    await turn(1);
    final sql = await db.database;
    final permit = await AutomaticMemoryPermit.capture(sql, 'auto_memory');
    await sql.update('post_turn_jobs', {
      'status': running ? 'running' : 'retry_wait',
      if (running) 'run_token': 'old',
      if (applied) 'desire_applied_at': 123,
      'result_json': jsonEncode({
        ...proposal,
        'session_update': {'action':'open', 'title':'旧提案不可沿用'},
        '_local_automatic_memory_permit_v1': permit.toJson(),
        '_local_memory_time_sources_v1': {
          'user': (await ConversationSourceStore.qualifyMessage(sql, 'u1'))!.toJson(),
          'assistant': (await ConversationSourceStore.qualifyMessage(sql, 'a1'))!.toJson(),
        }
      }),
    });
  }

  for (final running in [true,false]) {
    test('restored proposal running=$running needs explicit fresh extraction', () async {
      await checkpoint(running:running);
      await restore();
      await drain(maxJobs:1);
      expect((await row(1))['status'], 'failed');
      expect((await db.postTurnJobStats())[PostTurnReextract.expired], 1);
      expect((await row(1))['desire_applied_at'], isNull);
      expect(await db.listMemories(), isEmpty);
      expect(calls, 0);
      expect(await db.retryFailedPostTurnJobsManually(), 0);
      await db.setSetting('auto_memory','0');
      expect(await db.retryFailedPostTurnJobsManually(reextractExpired:true),0);
      await db.setSetting('auto_memory','1');
      expect(await db.retryFailedPostTurnJobsManually(reextractExpired:true),1);
      expect((await row(1))['result_json'], isNot(contains('旧提案不可沿用')));
      await drain(maxJobs:1);
      expect(calls,greaterThanOrEqualTo(1));
      expect((await row(1))['status'],'done');
      expect((await db.listMemories()).single.content, '用户的书桌是橡木做的');
      expect(await db.activeInteractionSession(),isNull);
    });
  }

  for (final change in ['edited','standby','switched','revoked']) {
    test('manual retry is bound to pair and live permission $change', () async {
      await checkpoint();
      await restore();
      await drain(maxJobs:1);
      expect((await row(1))['status'],'failed');
      if (change == 'standby') {
        await db.setSetting('active_brain','0');
        expect(await db.retryFailedPostTurnJobsManually(reextractExpired:true),0);
      } else {
        expect(await db.retryFailedPostTurnJobsManually(reextractExpired:true),1);
        if (change == 'edited') {
          await (await db.database).update('messages',{'source_revision':9},where:"id='u1'");
        } else if (change == 'switched') {
          await restore();
        } else {
          await db.setSetting('auto_memory','0');
          await db.setSetting('auto_memory','1');
        }
        await drain(maxJobs:1);
      }
      expect(calls,0);
      expect((await row(1))['status'],'failed');
      expect(await db.listMemories(),isEmpty);
    });
  }

  test('a partly committed source is not counted again on manual extraction', () async {
    await checkpoint();
    final old = jsonDecode((await row(1))['result_json'] as String) as Map;
    await MemoryExtractor(db:db, client:client, desireEngine:DesireEngine(db))
        .applyMemoryProposals(proposal['memories'], 'a1',
            userText:'我的书桌是橡木做的', userMessageId:'u1', localSnapshots:{},
            localTimeSources:old[PostTurnReextract.sourcesKey],
            requireTimeSources:true, knowledgeReferenceActive:false);
    final before = (await db.listMemories()).single;
    await restore();
    await drain(maxJobs:1);
    expect((await row(1))['status'],'failed');
    expect(await db.retryFailedPostTurnJobsManually(reextractExpired:true),1);
    await drain(maxJobs:1);
    final after = (await db.listMemories()).single;
    expect((await row(1))['status'],'done');
    expect(after.id, before.id);
    expect(after.evidenceCount, before.evidenceCount);
  });

  test('already applied phase is not extracted twice after restore', () async {
    await checkpoint(applied:true);
    await restore();
    await drain(maxJobs:1);
    expect((await row(1))['status'],'done');
    expect((await row(1))['desire_applied_at'],123);
    expect(await db.activeInteractionSession(),isNull);
    expect(await db.listMemories(),isEmpty);
  });

  test('same-authority proposal still takes the normal write path', () async {
    await checkpoint();
    await drain(maxJobs:1);
    expect((await row(1))['status'],'done');
    expect((await db.listMemories()).single.content,'用户的书桌是橡木做的');
    expect((await db.activeInteractionSession())!.title,'旧提案不可沿用');
  });

  Future<void> scene(int n, String action) =>
      db.applyInteractionSessionUpdate(action:action,sourceMessageId:'u$n',title:'场景$n');

  test('late open, edit and end cannot replace the later decision', () async {
    await turn(1); await turn(2);
    await scene(2,'open');
    final id = (await db.activeInteractionSession())!.id;
    for (final action in ['open','update','end']) {
      await scene(1,action);
      expect((await db.activeInteractionSession())!.title,'场景2');
    }
    await restore();
    await scene(2,'open');
    expect((await db.activeInteractionSession())!.id,id);
    await turn(3);
    await scene(3,'update');
    expect((await db.activeInteractionSession())!.title,'场景3');
    await db.applyInteractionSessionUpdate(action:'end');
    await scene(3,'open');
    expect(await db.activeInteractionSession(),isNull);
    await turn(4);
    await scene(4,'open');
    expect((await db.activeInteractionSession())!.title,'场景4');
  });

  for (final tied in [false, true]) {
    test('requalifying an earlier source cannot advance a scene (tie=$tied)', () async {
      await turn(1); await turn(2);
      final sql = await db.database;
      if (tied) {
        await sql.rawUpdate("UPDATE messages SET created_at=(SELECT created_at FROM messages WHERE id='u2') WHERE id='u1'");
      }
      await scene(2,'open');
      await sql.rawUpdate("UPDATE messages SET source_ingest_seq=999 WHERE id='u1'");
      await scene(1,'end');
      expect((await db.activeInteractionSession())!.title,'场景2');
      await db.applyInteractionSessionUpdate(action:'end');
      await sql.rawUpdate("UPDATE messages SET source_ingest_seq=1000 WHERE id='u2'");
      await scene(2,'open');
      expect(await db.activeInteractionSession(),isNull);
    });
  }

  test('end without an active row survives restore and late opening', () async {
    await turn(1); await turn(2);
    await scene(2,'end');
    await restore();
    await scene(1,'open');
    expect(await db.activeInteractionSession(),isNull);
  });

  test('one recall cannot earn a bonus on each maintenance pass', () async {
    await db.setSetting('memory_fading_enabled','1');
    expect(await db.insertMemory(kind:'user_profile',content:'用户的书桌是橡木做的',
        importance:.8,source:'manual'),isTrue);
    final sql = await db.database;
    final now = DateTime.now();
    await sql.update('memory_items', {
      'retention_score':.5,'recall_count':1,'last_recalled_at':now.millisecondsSinceEpoch,
      'retention_checked_at':now.millisecondsSinceEpoch,
    });
    final engine = MemoryMaintenanceEngine(db);
    final once = await engine.maybeRun(force:true,at:now.add(const Duration(days:2)));
    expect(once.checked,1);
    expect(once.averageRetention,lessThan(.5));
    final twice = await engine.maybeRun(force:true,at:now.add(const Duration(days:2)));
    expect(twice.averageRetention,closeTo(once.averageRetention,1e-9));
    expect((await engine.maybeRun(force:true,at:now)).checked,0);
  });
}
