import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/memory/local_semantic_index.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/memory/memory_admission_policy.dart';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/derived_source_store.dart';
import 'package:ai_companion_localfirst/core/memory/memory_browse_repository.dart';
import 'package:ai_companion_localfirst/core/memory/memory_revision.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  final start = DateTime(2026, 9, 10, 12);
  const text = '用户打算周日去看电影';

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() => db.closeForTesting());

  Future<void> message(String id, int day, {String role = 'user'}) =>
      db.insertMessage(ChatMessage(id: id, role: role, content: text,
          createdAt: start.add(Duration(days: day))));

  Future<MemoryItem> vote(String user, int day, String reply, {
      String content = text,
      String dependency = 'user_basis',
      MemoryItem? target,
      String? state,
      double importance = .8,
      double confidence = .9,
    }) async {
    final ok = await db.insertMemory(
      kind: 'user_profile', content: content,
      subjectKey: 'user.movie', importance: importance, confidence: confidence,
      source: 'conversation_turn:$reply',
      sourceUserMessageId: user, sourceAssistantMessageId: reply.split('@').first,
      sourceContextJson: jsonEncode({'dependency': dependency}),
      sourceObservedAt: start.add(Duration(days: day)),
      factState: state,
      evidenceMode: target == null ? 'auto' : 'reinforce',
      targetMemoryId: target?.id,
      expectedTarget: target == null ? null : MemoryRevisionSnapshot.capture(target),
    );
    expect(ok, isTrue);
    return (await db.listMemories()).single;
  }

  Future<void> withdraw(String user) async {
    final sql = await db.database;
    await sql.transaction((txn) =>
        DerivedSourceStore.revoke(txn, user, 0, keepUserBasis: false));
  }


  for (final src in ['user','ocr','sticker','caption','qq','quote','assistant','island','none','roleplay','ocrFix','userFix']) {
    test('AUD3 original evidence $src',() async {
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only'});
      final d=await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:false));
      final stamp=DateTime.now().subtract(const Duration(minutes:2));
      const claim='我的书桌是橡木做的';
      const content='用户的书桌是橡木做的';
      final fix=src.endsWith('Fix');
      final image=const ['ocr','ocrFix','sticker','caption'].contains(src);
      final mine=const ['user','userFix','caption','roleplay'].contains(src);
      final caption=mine?claim:src=='qq'?'群友说：“$claim”':src=='quote'?'朋友发来一句：“$claim”':
          src=='island'?'岛上的店主说：“$claim”':image?'看看这张图':'今天好累';
      final attachments=<MessageAttachment>[if(image)
        MessageAttachment(id:'pix',messageId:'source',kind:'image',originalPath:'o',thumbnailPath:'t',
          mimeType:'image/png',byteSize:4,width:2,height:2,createdAt:stamp,
          source:src=='sticker'?'user_sticker:test':'gallery',visionStatus:'completed',
          visionSummary:src=='caption'?'一张桌子的照片':'画面文字：$claim')];
      final u=ChatMessage(id:'source',role:'user',content:caption,
        createdAt:stamp,attachments:attachments);
      final a=ChatMessage(id:'answer',role:'assistant',content:src=='assistant'?'我猜你家的书桌是橡木做的。':'听到了。',
        worldBookContextJson:src=='roleplay'?'{"roleplay_session_id":"fiction"}':'',
        createdAt:stamp.add(const Duration(seconds:1)));
      var calls=0, claimInPayload=false, targetVisible=false;
      String? target;
      Future<http.Response> handler(http.Request request)async{
        calls++;
        final data=utf8.decode(request.bodyBytes);
        claimInPayload=claimInPayload||data.contains(claim);
        targetVisible=targetVisible||(target!=null && data.contains(target!));
        return http.Response.bytes(utf8.encode(jsonEncode({'choices':[{'message':{'content':jsonEncode({'memories':[
          {'kind':'user_profile','content':content,'importance':.9,'confidence':.95,
           'subject_key':'user.desk.material','semantic':'current_fact','actor':'user','owner':'user',
           'action':fix?'correct':'append',if(fix)'target_id':target,if(fix)'revision_kind':'correction',
           if(!const ['assistant','none'].contains(src))'user_evidence_quote':claim}
        ]})},'finish_reason':'stop'}]})),200,headers:{'content-type':'application/json; charset=utf-8'});
      }
      final client=DeepSeekClient(client:MockClient(handler),jsonClientFactory:()=>MockClient(handler),
        streamClientFactory:()=>MockClient(handler),runCostRecorder:(e)async{});
      try {
        await d.setSettingsAtomically({'auto_memory':'1','personality_learning_enabled':'0',
          'memory_fading_enabled':'0','memory_consolidation_enabled':'0','daily_continuity_enabled':'0'});
        if(fix){
          await d.insertMemory(kind:'user_profile',content:'用户的书桌是松木做的',
            subjectKey:'user.desk.material',semanticType:'current_fact',importance:.9,confidence:.95,
            source:'fixture',sourceObservedAt:stamp.subtract(const Duration(days:1)));
          target=(await d.listMemories()).single.id;
        }
        if(image){await d.insertMessageWithAttachments(u,attachments);}else{await d.insertMessage(u);}
        await d.insertMessage(a);
        final owner=(await d.messageById(u.id))!;
        final reply=(await d.messageById(a.id))!;
        await MemoryExtractor(db:d,client:client,desireEngine:DesireEngine(d)).extractSimulationTurn(owner,reply);
        final rows=(await d.listMemories()).where((m)=>m.content==content).toList();
        final chosen=await d.relevantMemories('我的书桌是橡木做的吗',retrievalMode:'explicitRecall',
          recordRecall:false,promptAdmission:true);
        final m=rows.firstOrNull;
        final dep=m==null?null:MemorySourceContext.decode(m.sourceContextJson)['dependency'];
        final recalled=chosen.any((v)=>v.content==content);
        print('AUD3 origin=$src calls=$calls quoteInCaption=${owner.content.contains(claim)} quoteInInput=$claimInPayload oldShown=$targetVisible fact=${m?.semanticType} dep=$dep admitted=${m!=null&&MemoryAdmissionPolicy.forPrompt(m)} recalled=$recalled');
      }finally{client.close();await d.close();}
    });
  }


  for(final mode in ['append-low','append-inference','fact','explicit-inference','different']) {
    test('AUD3 repeated inference votes $mode',()async{
      const fact='用户的书桌是橡木做的';
      const subject='user.desk.material';
      await db.insertMessage(ChatMessage(id:'old',role:'user',content:'我的书桌是橡木做的',createdAt:start));
      await db.insertMessage(ChatMessage(id:'new',role:'user',content:'也许是橡木吧，不太确定',createdAt:start.add(const Duration(hours:1))));
      await db.insertMemory(kind:'user_profile',content:fact,importance:.8,confidence:.8,subjectKey:subject,
        semanticType:'current_fact',source:'conversation_turn:a0',sourceUserMessageId:'old',
        sourceContextJson:jsonEncode({'dependency':'user_basis'}),sourceObservedAt:start);
      final initial=(await db.listMemories()).single;
      final explicit=mode=='explicit-inference';
      final ok=await db.insertMemory(kind:'user_profile',content:mode=='different'?'用户的书桌可能是橡木做的':fact,
        importance:.8,confidence:mode=='fact' ? .88 : .35,subjectKey:subject,
        semanticType:mode=='fact'||mode=='append-low'?'current_fact':'inference',
        evidenceMode:explicit?'reinforce':'append',source:'conversation_turn:a1',
        targetMemoryId:explicit?initial.id:null,expectedTarget:explicit?MemoryRevisionSnapshot.capture(initial):null,
        sourceUserMessageId:'new',sourceContextJson:jsonEncode({'dependency':'user_basis'}),
        sourceObservedAt:start.add(const Duration(hours:1)));
      final after=(await db.memoryById(initial.id))!;
      print('AUD3 originVote=$mode ok=$ok total=${(await db.listMemories()).length} semantic=${after.semanticType} votes=${initial.evidenceCount}->${after.evidenceCount} confidence=${initial.confidence}->${after.confidence} fresher=${after.lastEvidenceAt.isAfter(initial.lastEvidenceAt)}');
    });
  }

  test('same user revision is idempotent across retry, paraphrase and reroll', () async {
    await message('u@r1', 0);
    await message('second', 1);
    final first = await vote('u@r1', 0, 'a@r0', state: 'ongoing');
    await vote('u@r1', 0, 'a@r1');
    final replay = await vote('u@r1', 0, 'a@r2', target: first,
        content: '周日用户准备去电影院', state: 'completed',
        confidence: 1, importance: 1);
    expect(replay.evidenceCount, 1);
    expect(replay.importance, first.importance);
    expect(replay.confidence, first.confidence);
    expect(replay.factState, first.factState);
    expect(replay.updatedAt, first.updatedAt);
    expect(await db.memoryEvidenceFor(first.id), hasLength(1));
    final later = await vote('second', 1, 'b@r0');
    expect(later.evidenceCount, 2);
    expect(later.confidence, greaterThan(first.confidence));
    expect(later.lastEvidenceAt, start.add(const Duration(days: 1)));
  });

  test('read-time legacy support keeps archived text and excludes rerolls', () async {
    await message('u', 0);
    final first = await vote('u', 0, 'a@r0');
    final sql = await db.database;
    final row = (await db.memoryEvidenceFor(first.id)).single;
    for (final n in [1, 2]) {
      await sql.insert('memory_evidence', {...row, 'id': 'duplicate$n',
        'source': 'conversation_turn:a@r$n', 'evidence_text': '旧版改写$n',
        'relation': 'reinforced'});
      await DerivedSourceStore.link(sql, kind: 'memory_evidence',
          ownerId: 'duplicate$n', sourceId: 'u', revision: 0, role: 'user_basis');
    }
    await sql.update('memory_items', {'evidence_count': 3});
    expect((await db.memoryById(first.id))!.evidenceCount, 1);
    expect((await db.memoryMaintenanceCandidates()).single.evidenceCount, 1);
    expect((await MemoryBrowseRepository(db).page()).items.single.evidenceCount, 1);
    expect((await sql.query('memory_items')).single['evidence_count'], 3);
    expect(await db.memoryEvidenceFor(first.id), hasLength(3));

    await message('v', 1);
    final later = await vote('v', 1, 'b@r0');
    expect(later.evidenceCount, 2);
    expect((await sql.query('memory_items')).single['evidence_count'], 2);
    expect(await db.memoryEvidenceFor(first.id), hasLength(4));
    await withdraw('v');
    expect((await sql.query('memory_items')).single['evidence_count'], 1);
  });

  test('older withdrawals remain visible as withdrawn, without changing pins or surviving votes', () async {
    final sql = await db.database;
    final job = await db.createGenerationTurn(
      user: ChatMessage(id: 'stopped', role: 'user', content: text, createdAt: start),
      assistantMessageId: 'reply', model: 'deepseek-v4-flash', reasoningEffort: 'high');
    await db.insertMemory(kind: 'preference', content: '另有依据', importance: .8,
        subjectKey:'shared.test.survivor', source: 'independent', topicKey: 'shared.test');
    // Explicit topics are accepted only under an actual subject root.
    for (final (key, body) in const [
      ('only','仅有旧依据'), ('pin','锁定的原记录'), ('survivor','另有依据')
    ]) {
      expect(await db.insertMemory(kind: 'preference', content: body, importance: .8,
          pinned: key == 'pin', subjectKey: 'shared.test.$key', topicKey: 'shared.test',
          source: 'conversation_turn:reply@r0', sourceUserMessageId: 'stopped',
          sourceObservedAt: start, sourceContextJson: jsonEncode({'dependency': 'user_basis'})),
          isTrue);
    }
    await sql.update('generation_jobs', {'status': 'cancelled_by_user'},
        where: 'id=?', whereArgs: [job.id]);
    await sql.delete('messages', where: 'id=?', whereArgs: ['stopped']);
    final before = await sql.query('memory_items', orderBy: 'id');
    final browser = MemoryBrowseRepository(db);
    final items = {for (final item in (await browser.page()).items) item.content: item};
    expect(items, hasLength(3));
    expect(items.values.map((m) => m.topicKey),everyElement('shared.test'));
    expect(items['仅有旧依据']!.sourceValid, isFalse);
    expect(items['仅有旧依据']!.evidenceCount, 0);
    expect(items['锁定的原记录']!.sourceValid, isTrue);
    expect(items['锁定的原记录']!.pinned, isTrue);
    expect(items['锁定的原记录']!.evidenceCount, 0);
    expect(items['另有依据']!.sourceValid, isTrue);
    expect(items['另有依据']!.evidenceCount, 1);
    expect((await browser.allActive()).singleWhere((m) => !m.sourceValid).content, '仅有旧依据');
    expect((await browser.sameTopic(items['另有依据']!))
        .singleWhere((m) => !m.sourceValid).content, '仅有旧依据');
    expect((await db.memoryMaintenanceCandidates()).single.content, '另有依据');
    expect(await sql.query('memory_items', orderBy: 'id'), before);
  });

  for (final state in ['completed', 'cancelled']) {
    test('withdrawing the only $state vote restores independent support', () async {
      await message('older', 0);
      await message('later', 1);
      final older = await vote('older', 0, 'a@r0', state: 'ongoing');
      final later = await vote('later', 1, 'b@r0', state: state, importance: 1);
      expect(later.factState, state);
      await withdraw('later');
      final item = (await db.memoryById(older.id))!;
      expect(item.factState, 'ongoing');
      expect(item.recallPolicy, isNot('followup'));
      expect(item.importance, closeTo(older.importance, .000001));
      expect(item.confidence, closeTo(older.confidence, .000001));
      expect(item.evidenceCount, 1);
      expect(item.lastEvidenceAt, start);
    });
  }

  test('joint and external outcomes do not consume the user-only vote', () async {
    await message('u', 0);
    await message('a', 0, role: 'assistant');
    final first = await vote('u', 0, 'a@r0', dependency: 'joint_basis');
    await vote('u', 0, 'b@r0', dependency: 'external_outcome');
    final mine = await vote('u', 0, 'c@r0');
    expect(mine.evidenceCount, 3);
    await withdraw('u');
    expect((await db.memoryById(first.id))!.evidenceCount, 1);
  });
}
