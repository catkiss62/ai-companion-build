import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  const topic = 'project.review';

  Future<void> prepare(String title, String detail) async {
    await db.upsertUnfinishedThread(id:'ticket', title:title,
      detail:detail, importance:.8, topicKey:topic);
    await db.scheduleUnfinishedThreadFollowup('ticket',
      dueAt:DateTime.now().add(const Duration(days:1)));
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
    for (final name in ['daily_continuity_enabled','memory_fading_enabled',
        'memory_consolidation_enabled','relationship_continuity_enabled',
        'personality_learning_enabled','post_turn_queue_enabled']) {
      await db.setSetting(name, '0');
    }
    await prepare('买车票', '等主人反馈车票情况');
  });
  tearDown(() => db.closeForTesting());

  Future<void> respond(String text, String reported, {bool withFeedback=true,
      String question='车票买好了吗？', bool interrupted=false, String? quote,
      DateTime? postponeTo, String subject = '车票'}) async {
    final then = DateTime.now().subtract(const Duration(minutes:1));
    final outgoing = ChatMessage(id:'ask',role:'assistant',content:question,
      isProactive:withFeedback,createdAt:then);
    final user = ChatMessage(id:'u',role:'user',content:text,
      createdAt:then.add(const Duration(seconds:1)));
    final reply = ChatMessage(id:'a',role:'assistant',content:'知道啦。',
      createdAt:then.add(const Duration(seconds:2)));
    for (final m in [outgoing,
        if (interrupted) ChatMessage(id:'other',role:'assistant',content:'作业做完了么？',
            createdAt:then.add(const Duration(milliseconds:500))),
        user,reply]) { await db.insertMessage(m); }
    if(withFeedback) {
      await db.createProactiveFeedback(proactiveMessageId:outgoing.id,
        topicKey:topic, threadId:'ticket', sentAt:then);
      final feedback = (await db.latestPendingProactiveFeedback())!;
      await db.resolveProactiveFeedback(id:feedback.id,userResponseMessageId:user.id,
          latencySeconds:1,responseBucket:'quick',userTextLength:text.length,responseQuality:.8);
    }
    // A conflicting model proposal must not become a second write path.
    final proposed = reported=='resolved' ? 'completed' : 'cancelled';
    final result = {
      'threads':[{'action':reported=='resolved'?'resolve':'dismiss','thread_id':'ticket'}],
      'thoughts':[], 'relationship_events':[], 'desire_pulses':{},
      'memories':[{'kind':'user_profile','semantic':'current_fact','temporal_scope':'scheduled',
        'content':reported=='resolved'?'${subject}已经搞定了':'${subject}已经取消了','fact_state':proposed,
        'user_evidence_quote':text, 'subject_key':'project.review.ticket','topic_key':topic,'importance':.8}],
      'proactive_followup':{'outcome':reported,'resolution':1.0, if (quote != null) 'user_evidence_quote': quote},
    };
    final client = DeepSeekClient(client:MockClient((_) async {
      if (postponeTo != null) {
        await db.scheduleUnfinishedThreadFollowup('ticket', dueAt:postponeTo);
      }
      return http.Response(
        jsonEncode({'choices':[{'message':{'content':jsonEncode(result)},'finish_reason':'stop'}]}),
        200,headers:{'content-type':'application/json; charset=utf-8'});
    }));
    try {
      await MemoryExtractor(db:db,client:client,desireEngine:DesireEngine(db))
          .extractFromTurn(user:user,assistant:reply);
    } finally { client.close(); }
  }

  Future<void> unchanged() async {
    final ticket = (await db.unfinishedThreadById('ticket'))!;
    expect(ticket.isActive, isTrue);
    expect(ticket.followupDueAt, isNotNull);
    expect(await sql.query('memory_items',where:"fact_state IN ('completed','cancelled')"), isEmpty);
  }

  for (final proactive in [false, true]) {
    test('R29.7.15 a condition resists a proposed fact and thread closure, proactive=$proactive', () async {
      await prepare('写报告', '等报告的结果');
      const text = '等报告做完了，咱们再去吃火锅。';
      await respond(text, 'resolved', withFeedback: proactive, question:'报告做完了吗？',
        quote:'报告做完了', subject:'报告');
      await unchanged();
    });
  }

  const cake = '草莓蛋糕';
  const ask = '你欠我的草莓蛋糕还清了吗？';
  for (final answer in ['草莓蛋糕还清了。', '草莓蛋糕还清了哈哈。', '还清了哈哈', '还清了嘻嘻！',
      '草莓蛋糕还清了哈哈，作业还没写']) {
    test('R29.7.15 a playful but verified settlement keeps the actual words: $answer', () async {
      await prepare('欠一份草莓蛋糕', '那份草莓蛋糕的玩笑约定');
      await respond(answer, 'resolved', question:ask, subject:cake, quote:answer.split('，').first);
      final settled = (await db.unfinishedThreadById('ticket'))!;
      expect(settled.status, 'resolved');
      expect(settled.followupDueAt, isNull);
      expect((await db.messageById('u'))?.content, answer);
      expect((await db.messageById('ask'))?.content, ask);
    });
  }

  for (final row in [
    ('草莓蛋糕还清了哈哈。', 'acknowledged', '草莓蛋糕还清了哈哈。'),
    ('草莓蛋糕还清了哈哈。', 'resolved', '草莓蛋糕'),
    ('草莓蛋糕还清了哈哈。', 'resolved', ''),
    ('草莓蛋糕还清了不不。', 'resolved', '草莓蛋糕还清了不不。'),
    ('草莓蛋糕没还清。', 'resolved', '草莓蛋糕没还清。'),
    ('草莓蛋糕还清了？', 'resolved', '草莓蛋糕还清了'),
    ('朋友的草莓蛋糕还清了哈哈。', 'resolved', '草莓蛋糕还清了'),
    ('等草莓蛋糕还清了，再出去。', 'resolved', '草莓蛋糕还清了'),
    ('草莓蛋糕还清了哈哈，骗你的，其实还没还呢。', 'resolved', '草莓蛋糕还清了哈哈'),
    ('草莓蛋糕还清了哈哈，不过草莓蛋糕其实还没还。', 'resolved', '草莓蛋糕还清了哈哈'),
  ]) {
    test('R29.7.15 no confirmed ending: ${row.$1}, ${row.$2}, ${row.$3}', () async {
      await prepare('欠一份草莓蛋糕', '那份草莓蛋糕的玩笑约定');
      await respond(row.$1, row.$2, question:ask, subject:cake, quote:row.$3);
      await unchanged();
    });
  }

  test('R29.7.15 a joke cannot settle two debts with one bare answer', () async {
    await prepare('欠一份草莓蛋糕', '那份草莓蛋糕的玩笑约定');
    await db.upsertUnfinishedThread(id:'milk', title:'欠一份牛奶布丁',
        detail:'牛奶布丁', importance:.7, topicKey:topic);
    await respond('还清了哈哈', 'resolved', question:'你欠的草莓蛋糕和牛奶布丁还清了吗？',
        subject:cake, quote:'还清了哈哈');
    await unchanged();
    expect((await db.unfinishedThreadById('milk'))!.isActive, isTrue);
  });

  for (final row in [
    ('车票还没买，作业已经做完了', 'acknowledged'),
    ('车票还没买，作业已经做完了', 'resolved'),
    ('车票还在挑，会议已经取消了', 'acknowledged'),
    ('车票还在挑，会议已经取消了', 'dismissed'),
    ('作业已经做完了，车票下周再买', 'resolved'),
    ('车票还没买，作业已经做完了，车票下周再买', 'resolved'),
    ('车票还在挑但是会议已经取消了', 'dismissed'),
    ('车票已经搞定了，车票还没买', 'resolved'),
    ('车票还没买', 'resolved'),
    ('车票买好了？', 'resolved'),
    ('朋友说车票买好了', 'resolved'),
    ('等我买好了', 'resolved'),
    ('车票买好了以后再说', 'resolved'),
    ('车票买好之后再联系', 'deferred'),
    ('我还没买好呢', 'resolved'),
    ('我明天买好了', 'resolved'),
    ('作业写好了', 'resolved'),
    ('买好了', 'acknowledged'),
  ]) {
    test('R14 keep the ticket open for ${row.$1} (${row.$2})', () async {
      await respond(row.$1, row.$2);
      await unchanged();
    });
  }

  for (final answer in ['车票已经买好了','买好了','我已经买好了！','车票搞定了，作业还没写']) {
    test('R14 accept an unambiguous result for the actual question: $answer', () async {
      await respond(answer, 'resolved', quote: answer.split('，').first);
      final ticket = (await db.unfinishedThreadById('ticket'))!;
      expect(ticket.status, 'resolved');
      expect(ticket.followupDueAt, isNull);
    });
  }

  test('R14 a short answer also works without the new optional quote', () async {
    await respond('买好了', 'resolved');
    expect((await db.unfinishedThreadById('ticket'))!.status,'resolved');
  });

  test('R14 different words in the model receipt do not count', () async {
    await respond('买好了', 'resolved', quote:'拿到票啦');
    await unchanged();
  });

  test('R14 a bare result cannot jump over a different question', () async {
    await respond('买好了', 'resolved', interrupted:true);
    await unchanged();
  });

  test('R14 a delayed reply cannot close a rescheduled ticket', () async {
    final later = DateTime.now().add(const Duration(days:3));
    await respond('买好了', 'resolved', postponeTo:later);
    await unchanged();
    final ticket = (await db.unfinishedThreadById('ticket'))!;
    expect(ticket.followupDueAt!.millisecondsSinceEpoch, later.millisecondsSinceEpoch);
  });

  test('R14 ambiguous question about two tasks cannot donate a subject', () async {
    await db.upsertUnfinishedThread(id:'book',title:'买课本',
      detail:'等主人反馈课本情况',importance:.65,topicKey:topic);
    await respond('买好了','resolved',question:'课本和车票买好了吗？');
    await unchanged();
    expect((await db.unfinishedThreadById('book'))!.isActive,isTrue);
  });

  test('R14 do not let an ordinary closure proposal mix tasks either', () async {
    await respond('车票还没买，作业已经做完了','resolved',withFeedback:false);
    await unchanged();
  });

  test('R14 stop following up is not an assertion of cancellation', () async {
    await respond('我没取消，别催了','resolved');
    final ticket = (await db.unfinishedThreadById('ticket'))!;
    expect(ticket.status,'dismissed');
    expect(ticket.resolutionReason,'explicit_stop_followup_v610');
    expect(await sql.query('memory_items'),isEmpty);
  });
}
