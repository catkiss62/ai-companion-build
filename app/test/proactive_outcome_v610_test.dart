import 'package:ai_companion_localfirst/core/desire/deferred_followup_engine.dart';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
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

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
    for (final name in ['daily_continuity_enabled','memory_fading_enabled',
        'memory_consolidation_enabled','relationship_continuity_enabled',
        'personality_learning_enabled','post_turn_queue_enabled']) {
      await db.setSetting(name, '0');
    }
    await db.upsertUnfinishedThread(id:'ticket', title:'买车票',
      detail:'等主人反馈车票情况', importance:.8, topicKey:topic);
    await db.scheduleUnfinishedThreadFollowup('ticket',
      dueAt:DateTime.now().add(const Duration(days:1)));
  });
  tearDown(() => db.closeForTesting());

  Future<void> respond(String text, String reported, {bool withFeedback=true,
      String question='车票买好了吗？', String? thread='ticket'}) async {
    final then = DateTime.now().subtract(const Duration(minutes:1));
    final outgoing = ChatMessage(id:'ask',role:'assistant',content:question,
      isProactive:withFeedback,createdAt:then);
    final user = ChatMessage(id:'u',role:'user',content:text,
      createdAt:then.add(const Duration(seconds:1)));
    final reply = ChatMessage(id:'a',role:'assistant',content:'知道啦。',
      createdAt:then.add(const Duration(seconds:2)));
    for (final m in [if (question.isNotEmpty) outgoing,user,reply]) { await db.insertMessage(m); }
    if(withFeedback) {
      await db.createProactiveFeedback(proactiveMessageId:outgoing.id,
        topicKey:topic, threadId:thread, sentAt:then);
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
        'content':reported=='resolved'?'车票已经搞定了':'车票已经取消了','fact_state':proposed,
        'subject_key':'project.review.ticket','topic_key':topic,'importance':.8}],
      'proactive_followup':{'outcome':reported,'resolution':1.0},
    };
    final client = DeepSeekClient(client:MockClient((_) async => http.Response(
      jsonEncode({'choices':[{'message':{'content':jsonEncode(result)},'finish_reason':'stop'}]}),
      200,headers:{'content-type':'application/json; charset=utf-8'})));
    try {
      await MemoryExtractor(db:db,client:client,desireEngine:DesireEngine(db))
          .extractFromTurn(user:user,assistant:reply);
    } finally { client.close(); }
  }

  Future<void> auditRespond(String text, String reported, {bool withFeedback=true,
      String question='车票买好了吗？', String? thread='ticket'}) async {
    final then = DateTime.now().subtract(const Duration(minutes:1));
    final outgoing = ChatMessage(id:'ask',role:'assistant',content:question,
      isProactive:withFeedback,createdAt:then);
    final user = ChatMessage(id:'u',role:'user',content:text,
      createdAt:then.add(const Duration(seconds:1)));
    final reply = ChatMessage(id:'a',role:'assistant',content:'知道啦。',
      createdAt:then.add(const Duration(seconds:2)));
    for (final m in [if (question.isNotEmpty) outgoing,user,reply]) { await db.insertMessage(m); }
    if(withFeedback) {
      await db.createProactiveFeedback(proactiveMessageId:outgoing.id,
        topicKey:topic, threadId:thread, sentAt:then);
      final feedback = (await db.latestPendingProactiveFeedback())!;
      await db.resolveProactiveFeedback(id:feedback.id,userResponseMessageId:user.id,
          latencySeconds:1,responseBucket:'quick',userTextLength:text.length,responseQuality:.8);
    }
    final result = {
      'threads':[], 'thoughts':[], 'relationship_events':[], 'desire_pulses':{},
      'memories':[], 'proactive_followup':{'outcome':reported, 'resolution':.35},
    };
    final client = DeepSeekClient(client:MockClient((_) async => http.Response(
      jsonEncode({'choices':[{'message':{'content':jsonEncode(result)},'finish_reason':'stop'}]}),
      200,headers:{'content-type':'application/json; charset=utf-8'})));
    try {
      await MemoryExtractor(db:db,client:client,desireEngine:DesireEngine(db))
          .extractFromTurn(user:user,assistant:reply);
    } finally { client.close(); }
  }


  for(final text in ['车票还没买，作业已经做完了','车票还在挑，会议已经取消了',
      '车票已经买好了','车票搞定了','作业已经做完了']) {
    test('AUD4 delivery neutral $text',()async {
      await auditRespond(text, 'acknowledged');
      final thread=(await db.unfinishedThreadById('ticket'))!;
      final f=await sql.query('proactive_feedback',columns:['outcome']);
      print('AUD4 delivery neutral=$text state=${thread.status} scheduled=${thread.followupDueAt!=null} feedback=$f');
    });
  }
  for (final testCase in [
    ('我打算明天做完','resolved'),('我没取消，照旧','dismissed'),
    ('什么时候能做完？','resolved'),('我还在办公室','resolved'),
    ('我没有取消','dismissed'),('我没时间做完','resolved'),
    ('车票做完了吗？','resolved'),('朋友说车票已经搞定了','resolved'),
  ]) {
    test('unproven state does not close the active thread: ${testCase.$1}', () async {
      await respond(testCase.$1,testCase.$2);
      final thread=(await db.unfinishedThreadById('ticket'))!;
      expect(thread.isActive,isTrue);
      expect(thread.followupDueAt,isNotNull);
      expect(await sql.query('memory_items',where:"fact_state IN ('completed','cancelled')"),isEmpty);
    });
  }


  for (final text in ['车票已经搞定了','车票已经买好了','买好了','车票还没买','作业已经做完了',
      '车票还没买，作业已经做完了','车票还在挑，会议已经取消了','车票还在挑，作业别再问我了',
      '车票别再问了','暂时别再问我了','车票还没买，作业已经做完了，车票下周再买']) {
    test('AUD4 delivery object $text', () async {
      await respond(text,'resolved');
      final thread=(await db.unfinishedThreadById('ticket'))!;
      final m=await sql.query('memory_items',columns:['fact_state','content']);
      final f=await sql.query('proactive_feedback',columns:['outcome']);
      print('AUD4 delivery object=$text state=${thread.status} scheduled=${thread.followupDueAt!=null} result=$f facts=$m');
    });
  }
  for (final mode in ['onlyTicket','bookOnly','both','distinct']) {
    test('AUD4 delivery seed $mode', () async {
      final bookTopic=mode=='distinct'?'book.review':topic;
      if(mode!='onlyTicket') {
        await db.upsertUnfinishedThread(id:'book',title:'买课本',
          detail:'等主人反馈课本情况',importance:.65,topicKey:bookTopic);
        await db.scheduleUnfinishedThreadFollowup('book',
          dueAt:DateTime.now().subtract(const Duration(hours:2)));
      }
      if(mode!='bookOnly') await db.scheduleUnfinishedThreadFollowup('ticket',
        dueAt:DateTime.now().subtract(const Duration(hours:1)));
      final e=DeferredFollowupEngine(db:db);
      final first=await e.seedDue();
      final second=await e.seedDue();
      final thoughts=await sql.query('thoughts',columns:['text','topic_key','fed_count'],
        where:"source='deferred_followup'");
      final found=<String>[];
      for(final row in thoughts) {
        final linked=await db.activeUnfinishedThreadByTopic(row['topic_key'] as String);
        found.add('${row["text"]}/${row["fed_count"]}=>${linked?.id}');
      }
      final rows=await sql.query('unfinished_threads',where:'followup_seeded_at IS NOT NULL',columns:['id'],orderBy:'id');
      print('AUD4 delivery seed=$mode seeds=$first/$second rows=$rows targets=$found');
    });
  }

  test('a negative response cannot close a different thread through ordinary extraction', () async {
    await respond('我没取消，照旧','dismissed',withFeedback:false);
    expect((await db.unfinishedThreadById('ticket'))!.isActive,isTrue);
    expect(await sql.query('memory_items',where:"fact_state='cancelled'"),isEmpty);
  });

  test('a named completion cannot close a different ordinary task', () async {
    await respond('我的作业已经做好了','resolved',withFeedback:false);
    expect((await db.unfinishedThreadById('ticket'))!.isActive,isTrue);
    expect(await sql.query('memory_items',where:"fact_state='completed'"),isEmpty);
  });

  test('a single open item does not establish the subject of a bare reply', () async {
    await respond('已经做好了','resolved',withFeedback:false,question:'');
    expect((await db.unfinishedThreadById('ticket'))!.isActive,isTrue);
  });

  test('a short ordinary answer can use a specific previous question', () async {
    await respond('已经做好了','resolved',withFeedback:false);
    expect((await db.unfinishedThreadById('ticket'))!.status,'resolved');
  });

  test('a refusal suppresses that follow-up without cancelling plans', () async {
    await respond('别再问我了','dismissed');
    final thread=(await db.unfinishedThreadById('ticket'))!;
    expect(thread.status,'dismissed');
    expect(thread.followupDueAt,isNull);
    expect(await sql.query('memory_items',where:"fact_state='cancelled'"),isEmpty);
  });

  test('stop asking even if the model mistakes it for completion', () async {
    await respond('我没取消，别催了','resolved');
    expect((await db.unfinishedThreadById('ticket'))!.status,'dismissed');
    expect(await sql.query('memory_items'),isEmpty);
  });

  test('reported work on a different object does not settle a pending question', () async {
    await respond('我的作业已经做完了','resolved');
    expect((await db.unfinishedThreadById('ticket'))!.isActive,isTrue);
    expect((await db.unfinishedThreadById('ticket'))!.followupDueAt,isNotNull);
    expect(await sql.query('memory_items',where:"fact_state='completed'"),isEmpty);
  });

  test('a topic alone cannot bind a receipt to a task', () async {
    await respond('我已经搞定了','resolved',thread:null,question:'最近开心吗？');
    expect((await db.unfinishedThreadById('ticket'))!.isActive,isTrue);
  });

  test('explicit answer affects only its bound thread, not topic peers', () async {
    await db.upsertUnfinishedThread(id:'book',title:'买课本',
      detail:'等主人反馈课本情况',importance:.65,topicKey:topic);
    await db.upsertThought(id:'peer', text:'还想听课本的进展',
        drive:DriveKey.curiosity, kind:'curiosity', strength:.75, topicKey:topic);
    final thoughtBefore = await sql.query('thoughts', where:"id='peer'");
    for (final id in ['book', 'ticket']) {
      await db.upsertSelfReviewCandidate(sourceKind:'unfinished_thread', sourceRef:id,
          sourceHash:id, topicKey:topic, driveKey:'curiosity', importance:.7);
    }
    const contents = {'locked':'周五要挑选课本','other':'下周预约体检','cancelled':'搬家计划已经取消了'};
    for(final k in contents.keys) {
      await db.insertMemory(kind:'preference',content:contents[k]!,importance:.8,
        pinned:k=='locked',topicKey:topic,subjectKey:'project.review.$k',
        semanticType:'current_fact',temporalScope:'scheduled',
        factState:k=='cancelled'?'cancelled':'ongoing');
    }
    final before=await sql.query('memory_items',orderBy:'id');
    expect(before,hasLength(3));
    await respond('车票已经搞定了','resolved');
    expect((await db.unfinishedThreadById('ticket'))!.status,'resolved');
    expect((await db.unfinishedThreadById('book'))!.isActive,isTrue);
    expect(await sql.query('thoughts', where:"id='peer'"), thoughtBefore);
    final reviews = await sql.query('self_review_candidates');
    expect({for (final row in reviews) row['source_ref']:row['status']},
        {'ticket':'discarded', 'book':'pending'});
    for(final row in before) {
      expect((await sql.query('memory_items',where:'id=?',whereArgs:[row['id']])).single,row);
    }
  });

  test('a bare answer cannot inherit a stale topic-based task link', () async {
    await respond('已经做好了','resolved',question:'作业写完了吗？');
    expect((await db.unfinishedThreadById('ticket'))!.isActive,isTrue);
  });

  test('ambiguous question about two tasks cannot apply a bare answer to one', () async {
    await db.upsertUnfinishedThread(id:'book',title:'买课本',
      detail:'等主人反馈课本情况',importance:.65,topicKey:topic);
    await respond('已经做好了','resolved',question:'课本和车票都买好了吗？');
    expect((await db.unfinishedThreadById('ticket'))!.isActive,isTrue);
    expect((await db.unfinishedThreadById('book'))!.isActive,isTrue);
  });

  test('clear cancellation is distinct from stop asking', () async {
    await respond('我已经取消了车票','resolved');
    final thread=(await db.unfinishedThreadById('ticket'))!;
    expect(thread.status,'dismissed');
    expect(thread.followupDueAt,isNull);
    expect(await sql.query('memory_items',where:"fact_state='completed'"),isEmpty);
  });

  test('a bare answer stays bound to the actual proactive question', () async {
    await respond('已经搞定了','resolved');
    expect((await db.unfinishedThreadById('ticket'))!.status,'resolved');
  });
}
