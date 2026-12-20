import 'dart:convert';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';

import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/conversation_initiative_policy.dart';
import 'package:ai_companion_localfirst/core/memory/memory_grounding_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/self_experience.dart';
import 'package:ai_companion_localfirst/core/phone/diary_sources.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_diary_generator.dart';
import 'package:ai_companion_localfirst/core/relationship/relationship_presentation.dart';
import 'package:ai_companion_localfirst/core/self/dream_contract.dart';
import 'package:ai_companion_localfirst/core/self/dream_material.dart';
import 'package:ai_companion_localfirst/core/self/dream_review_budget.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _DiaryIsland extends Fake implements IslandService {
  bool active = true;
  @override
  Future<Map<String,dynamic>?> current() async =>
      {'enabled':true, 'id':'fish', 'binding':'local'};
  @override
  Future<bool> activeBinding(String nonce) async => active && nonce == 'local';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
  });
  tearDown(() async => db.closeForTesting());

  const base = SimulatedDiaryMaterial(localDay:'2026-12-15',
    sharedMoments:[], cares:[], carriedThreads:[], awareness:[],
    messageCount:2, relationshipEventCount:0, quietDay:true);
  Future<void> pair(String id, int hour, String text) async {
    final at = DateTime(2026,12,15,hour);
    await db.insertMessage(ChatMessage(id:id,role:'user',content:text,createdAt:at));
    await db.insertMessage(ChatMessage(id:'a$id',role:'assistant',
      content:'知道了',createdAt:at.add(const Duration(seconds:1))));
  }

  test('morning context survives a busy evening and follows the later correction', () async {
    await pair('morning', 8, '我想周六去赏花');
    await pair('change', 14, '更正，周六不去了');
    final batch = sql.batch();
    for (var i=0;i<100;i++) {
      batch.insert('messages', {
        'id':'short$i','role':'user','content':'嗯',
        'created_at':DateTime(2026,12,15,21,0,i).millisecondsSinceEpoch,
      });
    }
    await batch.commit(noResult:true);
    final result = await DiarySources.collect(sql,base);
    expect(result.counts['interaction'],1);
    expect(result.material.sharedMoments.single, contains('周六去赏花'));
    expect(result.material.sharedMoments.single, contains('周六不去了'));
    expect(await result.matches(sql),isTrue);
    await sql.update('messages',{'content':'更正，改成另外一件事'},where:"id='change'");
    expect(await result.matches(sql),isFalse);
  });

  test('same date alone does not join two named activities', () async {
    await pair('morning', 8, '我想周六去赏花');
    await pair('change', 14, '更正，周六不去看电影了');
    final result = await DiarySources.collect(sql,base);
    expect(result.counts['interaction'],2);
    expect(result.material.sharedMoments.first, isNot(contains('赏花')));
  });

  for (final ending in ['不去了', '取消了', '周六不去看电影了']) {
    test('diary ties only a proven cancellation to the plan: $ending', () async {
      await pair('movie', 8, '我想周六去看电影');
      await pair('cancel', 9, ending);
      final selected = await DiarySources.collect(sql, base);
      expect(selected.material.sharedMoments.single, contains('周六去看电影'));
      expect(selected.material.sharedMoments.single, contains('以更正为准'));
      expect(selected.material.sharedMoments.single, contains(ending));
      expect(await selected.matches(sql), isTrue);
      await sql.delete('messages',where:"id='cancel'");
      expect(await selected.matches(sql), isFalse);
    });
  }

  test('an ambiguous bare cancellation cannot rewrite another plan', () async {
    await pair('walk', 8, '我想周六去散步');
    await pair('movie', 9, '我想周日去看电影');
    await pair('cancel', 10, '不去了');
    final text=(await DiarySources.collect(sql,base)).material.sharedMoments.join();
    expect(text, isNot(contains('以更正为准')));
    expect(text, contains('散步'));
    expect(text, contains('看电影'));
  });

  test('island mentions carry no topic instruction and leave other categories intact', () {
    expect(SimulatedDiaryQuality.repeatedTopics(['岛上听歌', '鱼缸岛听歌']), ['音乐']);
    expect(SimulatedDiaryQuality.repeatedTopics(['岛上玩', '鲸鱼岛散步']), isEmpty);
  });


  for(final swap in [false,true]){
    test('AUD4 diary three-day island conditions $swap',()async{
      final service = _DiaryIsland();
      final town=await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options:OpenDatabaseOptions(singleInstance:false));
      try{
        await town.execute('CREATE TABLE island_stories(fish TEXT NOT NULL,rid TEXT NOT NULL,at INTEGER NOT NULL,kind TEXT NOT NULL,detail TEXT NOT NULL,memory INTEGER NOT NULL DEFAULT 0,shared INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(fish,rid))');
        for(final day in [15,16,17,18,19]){
          final start=DateTime(2026,12,day);
          final delivered=day==16?1:day>=18?3:0;
          final total=day==17?90:delivered;
          final u=ChatMessage(id:'user-$day',role:'user',content:day==19?'我想和你去白桥散步':'我下午经过白桥去散步',
            createdAt:start.add(Duration(hours:swap?16:8)));
          await db.insertMessage(u);
          await db.insertMessage(ChatMessage(id:'reply-$day',role:'assistant',content:'嗯，知道了。',createdAt:u.createdAt.add(const Duration(seconds:1))));
          for(int i=0;i<total;i++){
            final t=start.add(Duration(hours:10,minutes:i));
            final line='鱼缸岛的渡口有第${i+1}艘船';
            await town.insert('island_stories',{'fish':'fish','rid':'r$day-$i','at':t.millisecondsSinceEpoch,'kind':'visit','detail':line,'shared':i<delivered?1:0});
            if(i<delivered)await db.insertMessage(ChatMessage(id:'fishbowl:fish:r$day-$i',role:'assistant',
              content:line,isProactive:true,proactiveIntent:'social_share',createdAt:t));
          }
          final material=SimulatedDiaryMaterial(localDay:start.toIso8601String().substring(0,10),
            sharedMoments:const [],cares:const [],carriedThreads:const [],awareness:const [],messageCount:2+delivered,relationshipEventCount:0,quietDay:true);
          final chosen=await DiarySources.collect(sql,material,service:service);
          final finalText=chosen.material.sharedMoments.join('/');
          print('AUD4 diaryTimeline swap=$swap day=$day total=$total delivered=$delivered own=${finalText.contains("白桥")} island=${chosen.counts["island_share"]??0} guard=${await chosen.matches(sql)} topics=${SimulatedDiaryQuality.repeatedTopics([finalText,finalText])} material=$finalText');
        }
      }finally{await town.close();}
    });
  }
  for(final kind in ['social_share','wrongFish','disabled','unsent']){
    test('AUD4 diary validity $kind',()async{
      final service = _DiaryIsland();
      final id=kind=='wrongFish'?'fishbowl:another:hello':'fishbowl:fish:hello';
      await db.insertMessage(ChatMessage(id:id,role:'assistant',isProactive:true,
          proactiveIntent:kind=='unsent'?'private':'social_share',content:'今天去了青枫车站，在那边等车。',
          createdAt:DateTime(2026,12,15,12,1)));
      if(kind=='disabled')service.active=false;
      final ready=await DiarySources.collect(sql,base,service:service);
      final before=await ready.matches(sql);
      await sql.delete('messages',where:'id=?',whereArgs:[id]);
      print('AUD4 diaryBinding mode=$kind selected=${ready.counts["island_share"]??0} before=$before afterDelete=${await ready.matches(sql)}');
    });
  }

  for(final size in [1,3,4]){
    test('AUD4 diaryCapacity $size', () async {
      await pair('movie', 10, '我们说好周六一起去看电影');
      await pair('cancel', 11, '不去了');
      final material=SimulatedDiaryMaterial(localDay:'2026-12-15',
        sharedMoments:const ['我们说好周六一起去看电影'],cares:[if(size>1)'我在想该换什么颜色的灯'],
        carriedThreads:const [],awareness:[if(size>1)'上午晴天',if(size>3)'今天是休息日'],
        messageCount:4,relationshipEventCount:1,quietDay:false);
      final selected=await DiarySources.collect(sql,material);
      final inputs=selected.material.sharedMoments.join(' / ');
      final before=await selected.matches(sql);
      await sql.delete('messages',where:"id='cancel'");
      print('AUD4 diaryCapacity size=$size cancel=${inputs.contains("不去了")} before=$before after=${await selected.matches(sql)} material=$inputs');
    });
  }
  test('AUD4 diaryLateCorrection', ()async{
    await pair('movie', 10, '我们说好周六一起去看电影');
    final first=await DiarySources.collect(sql,base);
    await pair('cancel',11,'不去了');
    final second=await DiarySources.collect(sql,base);
    print('AUD4 diaryLateCorrection firstCancel=${first.material.sharedMoments.join().contains("不去了")} oldValid=${await first.matches(sql)} newCancel=${second.material.sharedMoments.join().contains("不去了")}');
  });
  test('delivered island shares have no dedicated quota or reserved slot', () async {
    final service = _DiaryIsland();
    for (var n=0; n<2; n++) {
      await db.insertMessage(ChatMessage(id:'fishbowl:fish:share$n',role:'assistant',
        isProactive:true, proactiveIntent:'social_share',content:'我给你分享第$n次散步',
        createdAt:DateTime(2026,12,15,12,n)));
    }
    final ready = await DiarySources.collect(sql,base,service:service);
    expect(ready.counts['island_share'], 2);
    expect(await ready.matches(sql),isTrue);
    service.active=false;
    expect(await ready.matches(sql),isFalse);
  });

  test('an explicit question about her own old reply can verify the transcript', () {
    Set<String> tools(String text) => {
      for (final d in AgentToolPlanner.nativeToolDefinitionsFor(text, semanticReadAuthoritative:true))
        (d['function'] as Map)['name'] as String
    };
    for (final q in ['你当时怎么说的？','昨天你跟我说了什么？','你上次的原话是什么？']) {
      expect(tools(q), containsAll(['chat_history_search','chat_history_read']));
    }
    for (final q in ['你当时笑死我了','群友问“你当时怎么说的”','你昨天在群里说了什么？','不用查你当时怎么说的']) {
      expect(tools(q), isNot(contains('chat_history_search')));
    }
  });

  Future<void> memory(String id, DateTime now, int priority) async {
    await sql.insert('memory_items',{
      'id':id, 'kind':'preference', 'content':'记忆内容$id',
      'importance':1-priority/1000, 'updated_at':now.millisecondsSinceEpoch,
      'created_at':now.millisecondsSinceEpoch, 'spontaneous_salience':0.9,
      'attention_state':'closed','recall_policy':'identity',
    });
  }

  test('only the proven current version of an active eligible care can surface', () async {
    final now=DateTime.now();
    const id='m:42';
    await memory(id,now,0);
    final item=(await db.memoryById(id))!;
    final hash=MemoryThoughtSource.fingerprint(id,item.factVersion,item.content);
    await db.upsertThought(id:'care',drive:DriveKey.reflection,kind:'flit',
      source:'self_drive/memory:$id',strength:0.8,lastFedAt:now,
      text:MemoryGroundingPolicy.recalledThoughtText(item,now:now));
    Future<List<CompanionCareView>> cares() async =>
        RelationshipPresentation.currentCares(await db.currentThoughtsForPresentation(
          start:now.subtract(const Duration(hours:1)),end:now.add(const Duration(hours:1))));
    expect(await cares(),isEmpty);
    await db.upsertSelfReviewCandidate(sourceKind:'memory',sourceRef:id,
      sourceHash:hash,topicKey:'',driveKey:'reflection',importance:0.9,now:now);
    final candidate=(await db.pendingSelfReviewCandidates(now:now)).single;
    expect(await db.claimSelfReviewCandidate(candidate.id,now:now),isTrue);
    await db.finishSelfReviewCandidate(candidate:candidate,status:'completed',
      appraisal:'memory_recalled',thoughtId:'care',now:now);
    expect((await cares()).single.label,'她最近又想起');
    final thought=(await db.activeThoughts()).single;
    expect(thought.id,'care');
    final proof=(await db.selectedThoughtMemory(thought))!;
    expect(await proof.matches(sql),isTrue);
    Future<PromptBuildResult> build() async => PromptBuilder(db).buildChatPrompt(
      latestUserText:'今天的安排', recent:const [], desire:await db.loadDesire(),
      thoughts:[thought],historicalWebIds:const [],
      conversationInitiativeOverride:const ConversationInitiativePlan(
        primary:ConversationInitiativeMode.shareOwnView,topicMove:ConversationTopicMove.stay,
        speechAct:ConversationSpeechAct.selfShare,drive:DriveKey.reflection,action:'share_thought',
        scoreBand:'high',hasThought:true,sourceProvenance:'memory',
        askAuthorized:false,curiosityGateReason:'no_specific_gap',questionPressureBand:'none',
        alternatives:[],sourceThoughtId:'care'));
    final built=await build();
    expect(built.selectedThoughtEvidence?['thought'],contains(item.content));
    expect(built.memoryThoughtGuard,isNotNull);
    await sql.update('thoughts',{'lifecycle_state':'acted'},where:"id='care'");
    expect((await db.activeThoughts()).single.id,'care');
    expect(await cares(),isEmpty);
    expect(await proof.matches(sql),isFalse);
    await sql.update('thoughts',{'lifecycle_state':'active'},where:"id='care'");
    expect(await proof.matches(sql),isTrue);
    await sql.update('memory_items',{'source_valid':0});
    expect(await cares(),isEmpty);
    expect(await db.activeThoughts(),isEmpty);
    expect(await db.postTurnThoughtCandidates(),isEmpty);
    expect(await db.selectedThoughtMemory(thought),isNull);
    final missing=await build();
    expect(missing.selectedThoughtEvidence,isNull);
    expect(missing.messages.map((m)=>m['content']).join('\n'),isNot(contains(item.content)));
    final blocked=await db.commitProactiveMessageIfCurrent(
      message:ChatMessage(id:'withdrawn-proactive',role:'assistant',
        content:'来自旧念头',isProactive:true,createdAt:now),
      evaluationStartedAt:now,actedThoughtId:thought.id,memoryThoughtGuard:proof.matches);
    expect(blocked,'memory_thought_changed');
    expect(await db.messageById('withdrawn-proactive'),isNull);
    final job=await db.createGenerationTurn(
      user:ChatMessage(id:'ask',role:'user',content:'你好',createdAt:now,deviceId:'test'),
      assistantMessageId:'withdrawn-answer',model:'test',reasoningEffort:'low');
    final running=(await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId:job.id,runToken:running.runToken,
      assistant:ChatMessage(id:'withdrawn-answer',role:'assistant',content:'旧答案',
        createdAt:DateTime.now(),deviceId:'test'),memoryThoughtGuard:built.memoryThoughtGuard),isFalse);
    expect(await db.messageById('withdrawn-answer'),isNull);
    await sql.update('memory_items',{'source_valid':1,'attention_state':'snoozed'});
    expect(await cares(),isEmpty);
    await sql.update('memory_items',{'attention_state':'closed','fact_version':2});
    expect(await cares(),isEmpty);
    expect(await db.currentReviewMemory(id,hash),isNull);
    expect(await db.activeThoughts(),isEmpty);
    for (final state in ['active','acted','residual']) {
      await db.upsertThought(id:state,drive:DriveKey.reflection,kind:'flit',
        source:'internal',strength:0.8,text:'普通念头',lifecycleState:state);
    }
    expect((await db.activeThoughts()).map((t)=>t.id),
      unorderedEquals(['active','acted','residual']));
  });

  test('completed leaders do not starve lower ranked versions or suppress wishes', () async {
    final now=DateTime.now();
    for(var i=0;i<40;i++){
      final id='m$i';
      await memory(id,now,i);
      if(i>=32) continue;
      await sql.insert('self_review_candidates',{
        'id':id,'dedupe_key':id,'source_kind':'memory','source_ref':id,
        'source_hash':MemoryThoughtSource.fingerprint(id,1,'记忆内容$id'),
        'status':'completed','created_at':now.millisecondsSinceEpoch,
        'updated_at':now.millisecondsSinceEpoch,
        'expires_at':now.add(const Duration(days:1)).millisecondsSinceEpoch,
      });
    }
    final selected=await db.memoryCandidatesForSelfDrive(limit:32);
    expect(selected.map((e)=>e.id),[for(var i=32;i<40;i++) 'm$i']);
    expect((await db.memoryCandidatesForSelfDriveInTransaction(sql,limit:6)).first.id,'m0');
    await sql.update('memory_items',{'fact_version':2},where:"id='m0'");
    expect((await db.memoryCandidatesForSelfDrive(limit:32)).first.id,'m0');
  });

  test('a deferred web source resumes at the same timestamp without advancing past it', () async {
    final now=DateTime(2026,12,15,22);
    final at=now.subtract(const Duration(hours:1)).millisecondsSinceEpoch;
    await sql.insert('autonomous_action_runs',{
      'id':'r','dedupe_key':'r','tool_kind':'web','intent_action':'read',
      'drive_key':'reflection','intent_score':0.8,'reason_source':'test',
      'status':'completed','gate_reason':'','requested_at':at,
      'state_generation':1,'device_id':'device',
    });
    for(final id in ['one','two']){
      await sql.insert('public_web_candidates',{
        'id':id,'fingerprint':id,'title':id,'summary':'鲸'*1200,
        'url':'https://example.invalid/$id','source_domain':'example.invalid',
        'provider':'test','drive_key':'reflection','intent_action':'read',
        'action_run_id':'r','discovered_at':at,'expires_at':at+86400000,
        'read_state':'verified','semantic_state':'valid','read_at':at,
      });
    }
    final first=await DreamMaterial.collect(db,{'cursor':{'chat_seq':0}},
      now,weekly:false,characterLimit:1500);
    expect(first.sources.map((s)=>s.id),['web:one']);
    expect(first.hasBacklog,isTrue);
    expect(first.cursor['web_id'],'one');
    final next=await DreamMaterial.collect(db,{'cursor':first.cursor},
      now,weekly:false,characterLimit:1500);
    expect(next.sources.map((s)=>s.id),['web:two']);
    expect(next.cursor['web_id'],'two');
  });

  test('oversized weekly input retains fresh text and separated verbatim citations', () {
    final body='第一段原文${'鲸'*1700}末尾一段原文';
    final sources=[
      DreamSource(id:'fresh',kind:'user_text',text:'新'*1700,at:1,fresh:true),
      for(var i=0;i<120;i++) DreamSource(id:'old$i',kind:'user_text',text:body,at:0),
    ];
    final input=<String,Object?>{'sources':sources.map((s)=>s.toJson()).toList()};
    expect(jsonEncode(input).length,greaterThan(180000));
    final sent=DreamReviewBudget.compact(input:input,sources:sources,
      insights:[for(final quote in ['第一段原文','末尾一段原文'])
        {'evidence':[{'id':'old0','quote':quote}]}],budget:150000);
    expect(jsonEncode(input).length,lessThanOrEqualTo(150000));
    expect(sent['fresh']!.single,sources.first.text);
    expect(sent,hasLength(sources.length));
    bool accepts(String quote)=>DreamReviewBudget.permits(sent,{'changes':[
      {'evidence':[{'id':'old0','quote':quote}]},
    ]});
    expect(accepts('第一段原文'),isTrue);
    expect(accepts('末尾一段原文'),isTrue);
    expect(accepts('鲸鲸\n…\n鲸鲸'),isFalse);
  });
}
