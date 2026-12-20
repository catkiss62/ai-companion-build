import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/memory/local_semantic_index.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/memory/memory_galaxy_projection.dart';
import 'package:ai_companion_localfirst/core/phone/diary_sources.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_diary_generator.dart';
import 'package:ai_companion_localfirst/core/self/dream_store.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_topic_evidence.dart';
import 'package:ai_companion_localfirst/core/history/conversation_history_reader.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/creative/creative_play.dart';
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


  for (final tag in ['self','ocr','photoOwn','ownPlusOcr','videoVoice','videoCorrection','qq','islandQuote','work','roleplay','falseGuess','correction']) {
    test('AUD4 cross $tag', () async {
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'fixture-key'});
      final d=await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:false));
      final stamp=DateTime(2026,12,17,12);
      final tomorrow=stamp.add(const Duration(days:1));
      d.setSimulationTime(stamp);
      const claim='我的书桌是橡木做的';
      const fact='用户的书桌是橡木做的';
      const query='我的书桌是橡木做的吗';
      const old='用户的书桌是松木做的';
      final video=tag.startsWith('video');
      final fix=tag=='correction';
      final image=const ['ocr','photoOwn','ownPlusOcr'].contains(tag);
      final text=switch(tag){
        'self'||'photoOwn'||'roleplay'=>claim,
        'qq'=>'群友说：“$claim”',
        'islandQuote'=>'岛上的店主说：“$claim”',
        'correction'=>'我之前说错了，$claim',
        'videoCorrection'=>'刚才那句是视频人物说的，原话是“$claim”',
        'work'=>'你看看这个作品',
        'videoVoice'=>'你听听这段视频里的台词',
        _=>'帮我看一下',
      };
      String? target;
      bool inRequest=false;
      var calls=0;
      Future<http.Response> handler(http.Request r) async {
        calls++;
        inRequest=inRequest||utf8.decode(r.bodyBytes).contains(claim);
        final proposal={'memories':[{'kind':'user_profile','semantic':'current_fact','content':fact,
          'importance':.94,'confidence':.96,'actor':'user','owner':'user','subject_key':'user.desk.material',
          'action':fix?'correct':'append',if(fix)'target_id':target,if(fix)'revision_kind':'correction',
          if(!const ['falseGuess','work','videoVoice'].contains(tag))'user_evidence_quote':claim}],
          if(tag=='videoCorrection')'video_note':{'video_id':'desk','kind':'correction',
            'text':'用户补充角色说“$claim”。','user_quote':claim}
        };
        return http.Response.bytes(utf8.encode(jsonEncode({'choices':[{'message':{'content':jsonEncode(proposal)},'finish_reason':'stop'}]})),200,headers:{'content-type':'application/json; charset=utf-8'});
      }
      final client=DeepSeekClient(client:MockClient(handler),jsonClientFactory:()=>MockClient(handler),
        streamClientFactory:()=>MockClient(handler),runCostRecorder:(e)async{});
      final sql=await d.database;
      final v=VideoRecords(d);
      try {
        await d.setSettingsAtomically({'auto_memory':'1','personality_learning_enabled':'0',
          'memory_fading_enabled':'0','memory_consolidation_enabled':'0','daily_continuity_enabled':'0'});
        if(fix||tag=='ownPlusOcr'){
          final earlier=stamp.subtract(const Duration(hours:1));
          await d.insertMessage(ChatMessage(id:'prev',role:'user',content:fix?'我的书桌是松木做的':claim,createdAt:earlier));
          await d.insertMessage(ChatMessage(id:'prevR',role:'assistant',content:'知道了',createdAt:earlier.add(const Duration(seconds:1))));
          await d.insertMemory(kind:'user_profile',content:fix?old:fact,importance:.94,
            source:'conversation_turn:prevR@r0',subjectKey:'user.desk.material',semanticType:'current_fact',confidence:.95,
            sourceContextJson:jsonEncode({'dependency':'user_basis'}),sourceUserMessageId:'prev',
            sourceAssistantMessageId:'prevR',sourceObservedAt:earlier);
          target=(await d.listMemories()).single.id;
        }
        CreativeChatSnapshot? snap;
        if(tag=='work'){
          final store=CreativeStore(d);
          final w=await store.commission(deepThinking:true,requestId:'req',messageId:'commission',brief:'独白',requestQuote:'独白',latestText:'独白');
          final version=CreativeContract.hash('<p>$claim</p>');
          await store.write(w,{...w,'current':version,'versions':[version],'status':'ready','title':'独白','intro':'角色说：$claim'},
            extra:{'${CreativeContract.sourcePrefix}$version':'<p>$claim</p>'});
          final play=CreativePlay(d,w['id'] as String);await play.open();
          snap=await play.captureSnapshot();
        }
        if(video){
          final h=<String,dynamic>{'id':'desk','at':stamp.subtract(const Duration(minutes:1)).millisecondsSinceEpoch,
            'title':'独白','source':'local','filename':'desk.mp4','seconds':60,'note':'','reply':'音轨台词：$claim','followup':true};
          await v.pending('',{...h,'phase':'running'});
          await v.complete('',h,['角色说：$claim'],['音轨台词：$claim']);
        }
        final user=ChatMessage(id:'u',role:'user',content:text,createdAt:stamp,attachments:[
          if(image)MessageAttachment(id:'pic',messageId:'u',kind:'image',originalPath:'o',thumbnailPath:'t',
            mimeType:'image/png',byteSize:4,width:2,height:2,createdAt:stamp,source:'gallery',visionStatus:'completed',
            visionSummary:tag=='photoOwn'?'一张书桌':'画面文字：$claim')]);
        final bot=ChatMessage(id:'a',role:'assistant',content:tag=='videoVoice'?'视频中角色的台词是“$claim”':'我看到了。',
          worldBookContextJson:tag=='roleplay'?'{"roleplay_session_id":"fiction"}':'',createdAt:stamp.add(const Duration(seconds:1)));
        final job=await d.createGenerationTurn(user:user,assistantMessageId:'a',model:'deepseek-v4-flash',reasoningEffort:'high',
          creativeContext:snap?.data,creativeFence:snap?.fence);
        final run=(await d.claimGenerationJob(job.id))!;
        final done=await d.completeGenerationJobIfCurrent(jobId:run.id,runToken:run.runToken,assistant:bot,
          commitVideoTurn:video?(txn)=>VideoRecords.linkTurn(txn,'desk',bot.id,bot.createdAt.millisecondsSinceEpoch):null);
        if(!done){print('AUD4 cross $tag setupFailed');return;}
        final u=(await d.messageById('u'))!, a=(await d.messageById('a'))!;
        await MemoryExtractor(db:d,client:client,desireEngine:DesireEngine(d)).extractSimulationTurn(u,a);
        Future<String> check() async {
          final stars=MemoryGalaxyProjection.fromItems(await MemoryBrowseRepository(d).allActive());
          final daily=await DiarySources.collect(sql,const SimulatedDiaryMaterial(localDay:'2026-12-17',sharedMoments:[],
            cares:[],carriedThreads:[],awareness:[],messageCount:2,relationshipEventCount:0,quietDay:true));
          final dreams=await DreamStore.originals(sql,['chat:u','chat:a','chat:prev']);
          final history=await ConversationHistoryReader(d).recallDay(stamp,query:'昨天说过书桌吗',anchor:tomorrow);
          final recent=await ProactiveTopicEvidence(d).recentUserQuotes(fence:(await d.captureBrainWorkFence(settingKeys:['conversation_context_reset_at']))!,now:stamp.add(const Duration(minutes:5)));
          Future<bool> has(String mode)async=>(await d.relevantMemories(query,retrievalMode:mode,
            recordRecall:false,promptAdmission:true,now:tomorrow)).any((m)=>m.content.contains('橡木'));
          final votes=(await d.listMemories()).where((m)=>m.content==fact).firstOrNull?.evidenceCount;
          final videoNotes=video?(await v.dialogueNotes('desk')).length:0;
          return [votes,jsonEncode(stars).contains('橡木'),await has('explicitRecall'),await has('proactive'),
            recent.any((m)=>m.content.contains('橡木')),daily.material.sharedMoments.join().contains('橡木'),
            dreams.values.any((s)=>s.text.contains('橡木')),history.contains('橡木'),videoNotes].join('/');
        }
        final before=await check();
        var removed=false;
        if(image){removed=(await d.deleteAttachmentMessage('u')).isNotEmpty;}
        else{
          final re=await d.restartLatestCompletedReply('a');
          if(re!=null)removed=await d.cancelGenerationJobByUser(re.id);
        }
        print('AUD4 cross $tag imageVisible=${u.promptContent.contains(claim)} model=$inRequest calls=$calls before=$before removed=$removed after=${await check()}');
      } finally {client.close();await d.close();}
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
