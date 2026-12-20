import 'package:ai_companion_localfirst/core/mcp/cedar_conversation_target.dart';
import 'dart:async';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_conversation_context.dart';
import 'package:ai_companion_localfirst/core/reflection/deep_reflection_contract.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/memory/spoken_scope.dart';
import 'package:ai_companion_localfirst/core/self/dream_material.dart';
import 'package:ai_companion_localfirst/core/phone/diary_sources.dart';
import 'package:ai_companion_localfirst/core/phone/simulated_diary_generator.dart';
import 'package:ai_companion_localfirst/core/database/qq_context_evidence.dart';
import 'dart:io';
import 'package:ai_companion_localfirst/core/fishbowl/island_keepsakes.dart';
import 'package:ai_companion_localfirst/core/memory/experience_source_policy.dart';
import 'package:ai_companion_localfirst/core/self/dream_store.dart';
import 'dart:typed_data';
import 'package:ai_companion_localfirst/core/reflection/deep_reflection_store.dart';
import 'package:ai_companion_localfirst/core/memory/original_policy.dart';
import 'package:ai_companion_localfirst/core/history/conversation_history_reader.dart';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/memory/memory_brain.dart';
import 'package:ai_companion_localfirst/core/memory/original_recall.dart';
import 'package:ai_companion_localfirst/core/memory/recall_provider.dart';
import 'package:ai_companion_localfirst/core/memory/turn_recall_trace.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Cloud extends QwenRecallClient {
  bool failRank=false, promoteLast=false;
  _Cloud({String account='offline-only'}) : super('invalid.example',account);
  Future<void> Function()? onQuery;
  final queries = <String>[], docs = <String>[], reranked = <String>[];
  Float32List vectorFor(String s) =>
      Float32List(1024)..[s.contains('书架') ? 1 : 0]=1;

  @override
  Future<Float32List> embedQuery(String text,Duration budget) async {
    queries.add(text);
    await onQuery?.call();
    return vectorFor(text);
  }
  @override
  Future<List<Float32List>> embed(List<String> texts,Duration budget) async {
    docs.addAll(texts);
    return texts.map(vectorFor).toList();
  }
  @override
  Future<List<double>> rank(String query,List<String> texts,Duration budget) async {
    reranked.addAll(texts);
    if(failRank) throw const RecallFailure('mock timeout');
    if(promoteLast) return [for(int i=0;i<texts.length;i++) i==texts.length-1 ? .999 : .10];
    return [for (final text in texts) text.contains('书架') ? .92 : .21];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory=databaseFactoryFfi;
  late AppDatabase db;
  late Directory dir;
  late TurnRecallTrace trace;
  final now=DateTime(2026,12,15,15);
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db=await AppDatabase.createForTesting(databaseFactoryFfi);
    dir=await Directory.systemTemp.createTemp('recall-606');
    await const RecallSettings(enabled:true,cloud:false,dense:false).save();
  });
  tearDown(() async {
    await db.closeForTesting();
    await dir.delete(recursive:true);
  });

  Future<void> pair(int i,String user,String bot,{bool qq=false,bool fiction=false,DateTime? sent}) async {
    final at=sent ?? now.subtract(Duration(minutes:1000-i));
    await db.insertMessage(ChatMessage(id:'u$i',role:'user',content:user,createdAt:at));
    await db.insertMessage(ChatMessage(id:'a$i',role:'assistant',content:bot,
        createdAt:at.add(const Duration(seconds:1)),
        worldBookContextJson:fiction ? const WorldBookTurnContext(roleplaySessionId:'rp').encode() : ''));
    if(qq) {
      await (await db.database).insert('qq_receipts',{
        'id':'a$i@0','message_id':'a$i','message_revision':0,
        'source_stamp':'[]','created_at':at.millisecondsSinceEpoch,
      });
    }
  }

  Future<String> search(String query,{_Cloud? cloud, Set<String> quoted=const {}}) async {
    trace=TurnRecallTrace();
    return OriginalRecall(db,const OriginalRequest.live(),trace,
        cacheDirectory:()async=>dir,connect:()async=>cloud!).search(
        query:query,now:now,recent:[],excluded:{},factSources:{},alreadyQuoted:quoted);
  }

  test('unrelated corrections cannot survive an ineligible primary turn', () async {
    await pair(1,'粉色窗帘已经挂好','收到');
    await pair(2,'更正，窗帘是米白','明白');
    expect(await search('蓝色书架放在哪里？'),isEmpty);
    expect(trace.originalStatus?['selected'],0);
    await pair(3,'蓝色书架编号甲，色彩待定','记下了');
    await pair(4,'更正，色彩改成银灰','行');
    final hit=await search('蓝色书架编号是什么？');
    expect(hit,contains('编号甲'));
    expect(hit,contains('银灰'));
  });

  for(final count in [2,40]) {
    test('one changed posting among $count keeps unchanged query frequencies', () async {
      await pair(1,'蓝色书架编号是鲸鱼珊瑚','过时助手片段');
      for (int i=2;i<=count;i++) {
        await pair(i,'书架选项$i','收到');
      }
      final cloud=_Cloud();
      await const RecallSettings(enabled:true,cloud:true).save();
      const q='蓝色书架编号有哪些？';
      await search(q,cloud:cloud);
      if (count>20) await search(q,cloud:cloud);
      cloud.docs.clear();
      cloud.reranked.clear();
      await (await db.database).insert('qq_receipts',{'id':'a1@0','message_id':'a1',
        'message_revision':0,'source_stamp':'[]','created_at':now.millisecondsSinceEpoch});
      expect(await search(q,cloud:cloud),contains('鲸鱼珊瑚'),reason:trace.originalStatus.toString());
      expect(trace.originalStatus?['refreshed'],1);
      expect(cloud.docs,hasLength(1));
      expect(cloud.docs.single,contains('鲸鱼珊瑚'));
      expect(cloud.reranked.join(),isNot(contains('过时助手片段')));
      expect(trace.originalStatus?['fallback'],isNull);
    });
  }

  test('dropping one posting keeps lexical scores for other matches',() async {
    await pair(1,'蓝色书架编号是鲸鱼珊瑚','留存');
    await pair(2,'他说蓝色书架编号是孔雀','旧助手');
    const q='蓝色书架编号鲸鱼珊瑚';
    await search(q);
    await (await db.database).insert('qq_receipts',{'id':'a2@0','message_id':'a2',
      'message_revision':0,'source_stamp':'[]','created_at':now.millisecondsSinceEpoch});
    final answer=await search(q);
    expect(trace.originalStatus?['refreshed'],1);
    expect(answer,contains('鲸鱼珊瑚'));
    expect(answer,isNot(contains('孔雀')));
  });

  test('explicit archive and unresolvable time requests never use ordinary search',() async {
    await pair(1,'我的紫色珊瑚编号是私人记录','收到');
    final cloud=_Cloud();
    await const RecallSettings(enabled:true,cloud:true).save();
    for (final q in ['昨天在群聊里说过紫色珊瑚的编号吗？','群里有人提到过紫色珊瑚吗？',
        '12月1日到12月21日聊过紫色珊瑚吗？','2026年2月30日说了什么紫色珊瑚？',
        '昨天和前天说过紫色珊瑚吗？','沉浸房间里说过紫色珊瑚吗？']) {
      expect(await search(q,cloud:cloud),isEmpty,reason:q);
      expect(await ConversationHistoryReader(db).recallDay(now,query:q,anchor:now),isEmpty,reason:q);
    }
    expect(cloud.queries,isEmpty);
    expect(SpokenScope.resolve('昨天说的QQ音乐歌单叫什么？',now).kind,SpokenScopeKind.dated);
    expect(SpokenScope.resolve('比较一下昨天App和QQ群里分别说过什么？',now).kind,SpokenScopeKind.dated);
    expect(SpokenScope.resolve('今天买的东西好吃吗？',now).kind,SpokenScopeKind.ordinary);
  });

  for (final change in ['stop','connection','consent']) {
    test('in-flight query stops before document dispatch on $change', () async {
      await pair(1,'蓝色书架编号甲','收到');
      await const RecallSettings(enabled:true,cloud:true).save();
      final entered=Completer<void>(), release=Completer<void>();
      final first=_Cloud()..onQuery=()async {entered.complete();await release.future;};
      final second=_Cloud(account:'new-fixture');
      var current=first;
      final token=GenerationCancellationToken();
      final proof=TurnRecallTrace();
      final result=OriginalRecall(db,OriginalRequest.live(check:token.throwIfCancelled),proof,
          connect:() async=>current,cacheDirectory:() async=>dir).search(
          query:'蓝色书架编号',now:now,recent:[],excluded:{},factSources:{},alreadyQuoted:{});
      await entered.future.timeout(const Duration(seconds:5));
      if(change=='stop') token.cancel();
      if(change=='connection') current=second;
      if(change=='consent') await const RecallSettings().save();
      release.complete();
      if(change=='stop') {
        await expectLater(result,throwsA(isA<GenerationCancelledByUserException>()));
      } else {
        expect(await result,isEmpty);
      }
      expect(first.docs,isEmpty);
      expect(first.reranked,isEmpty);
      expect(second.docs,isEmpty);
      expect(proof.originalStatus?['fallback'],isNull);
    });
  }

  test('shared originals filter each link, QQ receipts, exclusion and reset', () async {
    await pair(1,'我的蓝色书架在南窗','群聊转述',qq:true);
    await pair(2,'我的蓝色书架搬到北窗','我记下了');
    final sql=await db.database;
    for(final i in [1,2]){
      await sql.insert('memory_items',{
        'id':'shared$i','kind':'shared_experience','semantic_type':'shared_experience',
        'content':'我的蓝色书架','source':'conversation_turn:a$i',
        'source_user_message_id':'u$i','source_assistant_message_id':'a$i',
        'status':i==2?'active':'superseded','revision_of':i==2?'shared1':'',
        'importance':.8,'confidence':.9,'created_at':now.millisecondsSinceEpoch,
        'updated_at':now.millisecondsSinceEpoch,
      });
    }
    final seed=(await db.memoryById('shared2'))!;
    Future<List<String>> ids({Set<String> excluded=const {}}) async =>
        (await db.recallExperienceSources([seed],excluded:excluded)).map((m)=>m.id).toList();
    expect(await ids(),['u1','u2','a2']);
    expect(await ids(excluded:{'a2'}),['u1']);
    await sql.update('memory_items',{'source_valid':0},where:"id='shared1'");
    expect(await ids(),['u2','a2']);
    await db.setSetting('conversation_context_reset_at',now.millisecondsSinceEpoch.toString());
    expect(await ids(),isEmpty);
  });

  test('busy QQ does not own unrelated App turns; actual archive followups retain evidence',() async {
    final store=QqStore(db);
    final ms=DateTime.now().millisecondsSinceEpoch;
    await store.append(fence:await store.capture(),scope:'fixture',kind:'group',target:'a',
        platformId:'one',sender:'peer',owner:false,text:'书架是群友的',observedAt:ms,receivedAt:ms,images:0);
    final brain=MemoryBrain(db);
    await store.append(fence:await store.capture(),scope:'fixture',kind:'private',target:'b',
        platformId:'two',sender:'peer',owner:false,text:'私聊独有内容',observedAt:ms,receivedAt:ms,images:0);
    for(final q in ['我的书架是新的','想听QQ音乐','到家啦','你还记得我的书架吗？',
        '如果我让你查群消息会怎么样？','我刚在群里看到一只猫','群里有只猫','群里有人发了照片']) {
      final private=await brain.buildContext(q);
      expect(private.qqContext,isEmpty);
      expect(private.qqEvidence,isNull);
    }
    const ask='群里刚才说了什么？';
    expect((await brain.buildContext(ask)).qqEvidence,isNotNull);
    for (final cue in ['帮我看看群消息','群里呢','群里书架']) {
      final groupOnly=await brain.buildContext(cue);
      expect(groupOnly.qqEvidence,isNotNull,reason:cue);
      expect(groupOnly.qqContext,contains('书架是群友的'));
      expect(groupOnly.qqContext,isNot(contains('私聊独有内容')));
    }
    expect((await brain.buildContext('群里紫色珊瑚')).qqEvidence,isNull);
    await store.append(fence:await store.capture(),scope:'fixture',kind:'group',target:'a',
        platformId:'three',sender:'peer',owner:false,text:'讨论紫色珊瑚',observedAt:ms,receivedAt:ms,images:0);
    final matched=await brain.buildContext('群里紫色珊瑚');
    expect(matched.qqEvidence,isNotNull);
    expect(matched.qqContext,contains('讨论紫色珊瑚'));
    expect(matched.qqContext,isNot(contains('书架是群友的')));
    for(final q in ['然后呢','谁说的？']){
      final follow=await brain.buildContext(q,previousQuestion:'群里紫色珊瑚');
      expect(follow.qqContext,contains('讨论紫色珊瑚'));
      expect(follow.qqContext,isNot(contains('书架是群友的')));
    }
    for (final cue in ['然后呢','那他后来回了什么？','谁说的？','还有什么？','再往前翻']) {
      expect((await brain.buildContext(cue,previousQuestion:ask)).qqEvidence,isNotNull,reason:cue);
    }
    for (final cue in ['换个话题，书架呢','那我的书架放在哪里呢？','那今晚吃什么？']) {
      expect((await brain.buildContext(cue,previousQuestion:ask)).qqEvidence,isNull,reason:cue);
    }
  });

  test('only independently qualified personal text reaches cloud, trace and cached followup',() async {
    await pair(1,'我的书架放在南窗边','群友机密',qq:true);
    await pair(2,'群友说书架在仓库','转述',qq:true);
    await pair(3,'秘密书架','角色内容',fiction:true);
    final cloud=_Cloud();
    await const RecallSettings(enabled:true,cloud:true).save();
    final text=await search('书架放在哪里？',cloud:cloud);
    expect(text,contains('南窗边'),reason:trace.originalStatus.toString());
    expect(text,isNot(contains('群友机密')));
    expect(cloud.queries,hasLength(1));
    expect(cloud.docs.single,contains('南窗边'));
    expect(cloud.reranked.single,isNot(contains('机密')));
    expect(trace.originalStatus?['new_user_only'],1);
    expect((trace.originalCandidates.single['source_turn'] as List).single['message_id'],'u1');
    final again=await search('书架放在哪里？',cloud:cloud);
    expect(again,contains('南窗边'));
    expect(cloud.docs,hasLength(1));
    expect(cloud.queries,hasLength(2));
    expect((trace.originalCandidates.single['source_turn'] as List),hasLength(1));
    expect(await search('想看个视频',cloud:cloud),isEmpty);
  });

  test('rejected prefix cannot starve older eligible items across live calls',() async {
    await pair(1,'蓝色书架在北窗','收到了');
    for(int i=2;i<=152;i++) {
      await pair(i,'虚构书架$i','秘密',fiction:true);
    }
    var result=await search('蓝色书架');
    expect(trace.originalStatus?['pending_scan'],greaterThan(0),reason:trace.originalStatus.toString());
    for(var i=0;i<4 && result.isEmpty;i++) {
      result=await search('蓝色书架');
    }
    expect(result,contains('北窗'));
    expect(result,isNot(contains('虚构')));
    expect(trace.originalStatus?['deferred'],greaterThan(0));
  });

  test('date fallback keeps the personal side, excludes quotes, roleplay, unrelated and future chat', () async {
    await pair(1,'我的书架在南窗','外部秘密',qq:true);
    await pair(2,'群友说书架在北窗','转述',qq:true);
    await pair(3,'明早要买牛奶','知道了');
    await pair(4,'书架在虚构场景','虚构回复',fiction:true);
    await pair(1030,'书架在未来','未来回复');
    final text=await ConversationHistoryReader(db).recallDay(now.subtract(const Duration(days:1)),
        query:'昨天我们说过的书架在哪里？',anchor:now);
    expect(text,contains('南窗'));
    for(final word in ['外部秘密','北窗','牛奶','虚构','未来']) {
      expect(text,isNot(contains(word)));
    }
    final today=await ConversationHistoryReader(db).recallDay(now,query:'今天我们聊了什么？',anchor:now);
    expect(today,isNot(contains('未来')));
  });

  test('a midnight split cannot turn a QQ quote into a personal statement', () async {
    await pair(1,'我的书架在南窗','外部内容',qq:true);
    await pair(2,'群友说他的书架在北窗','群聊回复',qq:true,
        sent:DateTime(now.year,now.month,now.day).subtract(const Duration(seconds:1)));
    const query='昨天我们说过的书架在哪里？';
    final day=await ConversationHistoryReader(db).recallDay(now.subtract(const Duration(days:1)),
        query:query,anchor:now);
    final indexed=await search(query);
    for (final result in [day,indexed]) {
      expect(result,contains('南窗'));
      expect(result,isNot(contains('北窗')));
      expect(result,isNot(contains('外部内容')));
      expect(result,isNot(contains('群聊回复')));
    }
  });

  test('the shared noun alone cannot cancel either delivery', () {
    final yesterday=now.subtract(const Duration(days:1));
    List<int> open(String update)=>MentionDate.openToday([
      (text:'红色水杯快递明天到驿站',at:yesterday),
      (text:'蓝色水杯快递明天到驿站',at:yesterday),
      (text:update,at:now),
    ],now);
    expect(open('水杯快递取消了'),[0,1]);
    expect(open('红色水杯快递取消了'),[1]);
    expect(open('蓝色水杯快递取消了'),[0]);
  });

  test('same frozen history exposes fusion and rerank consumption without another judgement', () async {
    for(int i=1;i<=45;i++) {
      await pair(i,'书架编号$i','收到');
    }
    final fixture=_Cloud();
    await const RecallSettings(enabled:true,cloud:true).save();
    final ordinary=await search('书架编号是什么？',cloud:fixture);
    expect(ordinary,isNotEmpty);
    expect(trace.originalStatus?['fusion_count'],40);
    expect(trace.originalStatus?['rerank_count'],20);
    expect(trace.originalStatus?['selected'],lessThanOrEqualTo(3));
    expect(trace.originalCandidates.first['fusion_rank'],isNotNull);
    final multi=await search('之前有哪些书架编号？',cloud:fixture);
    expect(multi,isNotEmpty);
    expect(trace.originalStatus?['rerank_count'],40);
    expect(trace.originalStatus?['selected'],lessThanOrEqualTo(5));
    expect(fixture.reranked,hasLength(60));
    expect(fixture.queries,hasLength(2));
  });

  test('rerank sees a long tail and a timeout preserves authorized fusion',() async {
    final cloud=_Cloud()..failRank=true;
    await const RecallSettings(enabled:true,cloud:true).save();
    await pair(1,'${'闲话'*400}书架不是黑色，已经改成蓝色','知道了');
    expect(await search('书架改成什么颜色？',cloud:cloud),contains('改成蓝色'));
    expect(cloud.reranked.single,contains('不是黑色'));
    expect(trace.originalStatus?['route'],'qwen_fusion');
    expect(trace.originalStatus?['semantic_docs'],1);
    expect(cloud.docs.single,isNot(contains('改成蓝色')));
  });

  test('temporary exclusion keeps cache, same-key QQ changes drop old reply immediately',() async {
    final cloud=_Cloud();
    await const RecallSettings(enabled:true,cloud:true).save();
    await pair(1,'我的书架放在南窗边','助手旧原文');
    expect(await search('书架在哪里？',cloud:cloud),contains('助手旧原文'));
    expect(await search('书架在哪里？',cloud:cloud,quoted:{'u1'}),isEmpty);
    expect(await search('书架在哪里？',cloud:cloud),contains('南窗边'));
    expect(cloud.docs.length,1);
    await (await db.database).insert('qq_receipts',{'id':'a1@0','message_id':'a1',
      'message_revision':0,'source_stamp':'[]','created_at':now.millisecondsSinceEpoch});
    final text=await search('书架在哪里？',cloud:cloud);
    expect(text,contains('南窗边'));
    expect(text,isNot(contains('助手旧原文')));
    expect(cloud.docs.last,isNot(contains('助手旧原文')));
    expect(cloud.reranked.last,isNot(contains('助手旧原文')));
    expect(trace.originalStatus?['refreshed'],1);
  });

  test('a last-place rerank winner keeps its own verification slot',() async {
    final cloud=_Cloud()..promoteLast=true;
    await const RecallSettings(enabled:true,cloud:true).save();
    // The 40 corrections share a subject with their preceding turn, but no
    // query token or semantic axis. At least one is outside the 40-hit pool.
    for(int i=1;i<=40;i++) {
      await pair(i*2,'书架编号是第$i款，色彩待定','确定了');
      await pair(i*2+1,'更正，色彩改成蓝色$i','收到');
    }
    final result=await search('之前有哪些书架编号？',cloud:cloud);
    expect(cloud.reranked,hasLength(40));
    final winner=trace.originalCandidates.singleWhere((r)=>r['final_rank']==1);
    expect(winner['fusion_rank'],40);
    expect(trace.originalStatus?['neighbor_extras'],greaterThan(0));
    expect(result,contains(cloud.reranked.last.split('\n').first.substring(3)));
  });

  test('the adjacency exception never bridges an excluded intervening turn',() async {
    final cloud=_Cloud();
    await const RecallSettings(enabled:true,cloud:true).save();
    await pair(1,'书架编号甲，色彩待定','可以');
    await pair(2,'中间有其他话题','好的');
    await pair(3,'更正，色彩改成蓝色','收到');
    final result=await search('书架编号有哪些？',cloud:cloud,quoted:{'u2'});
    expect(result,contains('编号甲'));
    expect(result,isNot(contains('蓝色')));
    expect(trace.originalStatus?['neighbor_extras'],0);
  });

  test('retention does not present unchanged completed chat as a new event',() async {
    final sql=await db.database;
    final created=await db.createGenerationTurn(
        user:ChatMessage(id:'u',role:'user',content:'一条完整的普通问题',createdAt:now),
        assistantMessageId:'a',model:'deepseek-flash',reasoningEffort:'high');
    final job=(await db.claimGenerationJob(created.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId:job.id,runToken:job.runToken,
        assistant:ChatMessage(id:'a',role:'assistant',content:'普通答复',
            createdAt:now.add(const Duration(seconds:1)))),isTrue);
    final fence=(await db.captureBrainWorkFence(settingKeys:const [
      'conversation_context_reset_at','conversation_context_reset_count']))!;
    final work=(await db.prepareConversationSummary(workFence:fence,minimumMessages:1))!;
    expect(await db.commitConversationSummaryIfCurrent(work:work,summary:'明确记录这次普通的聊天'),isTrue);
    Future<List<Map<String,Object?>>> snapshot()=>sql.query('messages',
        columns:['id','source_ingest_seq','source_revision'],orderBy:'id');
    final before=await snapshot();
    await sql.update('generation_jobs',{'updated_at':DateTime.now()
        .subtract(const Duration(days:31)).millisecondsSinceEpoch},where:'id=?',whereArgs:[job.id]);
    expect(await db.pruneTerminalGenerationJobs(),1);
    expect(await snapshot(),before);
    expect(await db.prepareConversationSummary(workFence:fence,minimumMessages:1),isNull);
    expect(await sql.query('conversation_summaries',where:'source_valid=1'),hasLength(1));
    // Use the production replacement path so both the revision and ingest
    // cursor advance and derived summary dependencies are invalidated.
    await db.insertMessage(ChatMessage(id:'u',role:'user',content:'更正后的问题',createdAt:now));
    expect(await sql.query('conversation_summaries',where:'source_valid=1'),isEmpty);
    final edited=await db.prepareConversationSummary(workFence:fence,minimumMessages:1);
    expect(edited?.materials.any((r)=>r.message.content=='更正后的问题'),isTrue);
  });

  test('a sparse old user line cannot contaminate a new complete group',() async {
    await db.insertMessage(ChatMessage(id:'old',role:'user',content:'很早以前',
        createdAt:now.subtract(const Duration(days:9))));
    for(int i=1;i<=7;i++){await pair(i,'今天的问题$i','今天的回答$i');}
    final fence=(await db.captureBrainWorkFence(settingKeys:const [
      'conversation_context_reset_at','conversation_context_reset_count']))!;
    final work=(await db.prepareConversationSummary(workFence:fence))!;
    expect(work.materials,hasLength(14));
    expect(work.materials.any((m)=>m.message.id=='old'),isFalse);
  });

  test('island growth requires an active same-fish bookmark, even for retained chats',() async {
    final sql=await db.database;
    const id='fishbowl:test:one';
    await db.insertMessage(ChatMessage(id:id,role:'assistant',isProactive:true,
        proactiveIntent:'social_share',content:'今天看见月亮了',createdAt:now));
    Future<bool> allowed(String? fish)=>ExperienceSourcePolicy.allows(sql,id,activeFish:() async=>fish);
    expect(await allowed('test'),isFalse);
    await IslandKeepsakes.add(sql,'test',id,now.millisecondsSinceEpoch);
    expect(await allowed('test'),isTrue);
    expect(await allowed('another'),isFalse);
    expect(await allowed(null),isFalse);
    await IslandKeepsakes.forget(sql,'test');
    expect(await allowed('test'),isFalse);
    expect(await db.messageById(id),isNotNull);
    expect(await DreamStore.originals(sql,['chat:$id']),isEmpty);
    expect(await DeepReflectionStore.topicAvailable(sql,{'source_id':'chat:$id'}),isFalse);
    expect(await DeepReflectionStore.topicAvailable(sql,{'source_id':'chat:u1'}),isTrue);
  });


  for (final mode in ['live','task','terminal','report','ordinary','inactive','unrelated','party']){
    test('AUD6 memory $mode',()async{
      final sql=await db.database;
      final id=switch(mode){
        'terminal'=>'cedar-share:cedar-terminal:finish',
        'report'=>'cedar-share:cedar-report:cedar-task:123',
        'task'=>'cedar-share:cedar-task:123',
        'party'=>'cedar-share:cedar-invite-123',
        'unrelated'=>'fishbowl:test:withdrawn',
        _=>'cedar-share:cedar-play-test',
      };
      await db.insertMessage(ChatMessage(id:id,role:'assistant',isProactive:mode!='ordinary',
        proactiveIntent:mode=='inactive'?'curiosity':'social_share',content:'我来和你一起拆今天的盲盒啦',createdAt:now));
      const data=SimulatedDiaryMaterial(localDay:'2026-12-15',sharedMoments:[],cares:[],carriedThreads:[],awareness:[],messageCount:2,relationshipEventCount:0,quietDay:true);
      final selected=await DiarySources.collect(sql,data);
      final sources=await DreamStore.originals(sql,['chat:$id']);
      final topic=await DeepReflectionStore.topicAvailable(sql,{'source_id':'chat:$id'});
      final fence=(await db.captureBrainWorkFence(settingKeys:const ['conversation_context_reset_at','conversation_context_reset_count']))!;
      await pair(1,'今天过得如何','很好');
      final work=await db.prepareConversationSummary(workFence:fence,minimumMessages:1);
      print('AUD6 cmemory=$mode diary=${selected.counts} dreams=${sources.isNotEmpty} reflect=$topic summary=${work?.materials.any((m)=>m.message.id==id)}');
    });
  }
  test('AUD6 game reference',(){
    const catalog='小游戏: fishing·钓鱼模拟，抛竿卖鱼·作者 | white_room·白房间自由输入互动叙事·作者';
    for(final text in ['钓鱼模拟','白房间','继续','不是钓鱼，换个游戏','钓鱼还是白房间','别玩钓鱼了','刚才玩的那个','继续玩白房间']){
      for(final hours in [0,48]){
        final target=CedarConversationTarget.recentGameId(latestUserText:text,now:now,catalog:catalog,previous:[
          ChatMessage(id:'old',role:'user',content:'去玩钓鱼模拟吧',createdAt:now.subtract(Duration(hours:hours,minutes:3)))]);
        final conflict=CedarConversationTarget.conflictsWithPlan(targetGameId:target,calls:[(toolId:'cedar_toy.play',gameId:'white_room')]);
        print('AUD6 ctarget=$text gap=$hours target=$target conflict=$conflict');
      }
    }
  });

  test('delivered game share and human conversation survive, automatic report does not',() async {
    final sql=await db.database;
    const live='cedar-share:cedar-play-one';
    const reports=['cedar-share:cedar-report:two','cedar-share:cedar-terminal:event',
        'cedar-share:cedar-task:job','cedar-share:legacy:terminal:end'];
    for (final id in [live,...reports]) {
      await db.insertMessage(ChatMessage(id:id,role:'assistant',isProactive:true,
          proactiveIntent:'social_share',content:'我想和你一起开这个奖',createdAt:now));
    }
    await pair(1,'我们一起拆吧','好');
    final sources=await DreamStore.originals(sql,['chat:$live','chat:u1',
        for (final id in reports) 'chat:$id']);
    expect(sources.keys,unorderedEquals(['chat:$live','chat:u1']));
    for (final id in reports) {
      expect(await DeepReflectionStore.topicAvailable(sql,{'source_id':'chat:$id'}),isFalse);
    }
    final fence=(await db.captureBrainWorkFence(settingKeys:const [
      'conversation_context_reset_at','conversation_context_reset_count']))!;
    final work=(await db.prepareConversationSummary(workFence:fence,minimumMessages:1))!;
    expect(work.materials.map((m)=>m.message.id),unorderedEquals([live,'u1','a1']));
  });

  test('quoted speakers are isolated across dream, summary and original search',() async {
    const raw='群友说“我喜欢橙子”，我自己喜欢梨';
    expect(QqContextEvidence.personalText(raw),'我自己喜欢梨');
    expect(QqContextEvidence.personalText('群友说“今天我喜欢橙子，我自己喜欢梨”'),isEmpty);
    await pair(1,raw,'转述',qq:true);
    final originals=await DreamStore.originals(await db.database,['chat:u1']);
    expect(originals['chat:u1']?.text,'我自己喜欢梨');
    final fence=(await db.captureBrainWorkFence(settingKeys:const [
      'conversation_context_reset_at','conversation_context_reset_count']))!;
    final work=(await db.prepareConversationSummary(workFence:fence,minimumMessages:1))!;
    expect(work.materials.single.message.content,'我自己喜欢梨');
    expect(await search('喜欢橙子吗？'),isNot(contains('橙子')));
  });

  test('diary reads only live delivered shares and guards withdrawal',() async {
    final sql=await db.database;
    const id='cedar-share:cedar-play-one';
    for(final key in [id,'cedar-share:cedar-task:job']) {
      await db.insertMessage(ChatMessage(id:key,role:'assistant',isProactive:true,
        proactiveIntent:'social_share',content:'想和你一起拆盲盒',createdAt:now));
    }
    const base=SimulatedDiaryMaterial(localDay:'2026-12-15',sharedMoments:[],
      cares:[],carriedThreads:[],awareness:[],messageCount:2,relationshipEventCount:0,quietDay:true);
    final selected=await DiarySources.collect(sql,base);
    expect(selected.counts['game_share'],1);
    expect(selected.material.concreteItemCount,1);
    expect(await selected.matches(sql),isTrue);
    await sql.update('messages',{'content':'旧来源已经更正'},where:'id=?',whereArgs:[id]);
    expect(await selected.matches(sql),isFalse);
    expect(SimulatedDiaryQuality.repeatedTopics(['去鱼缸岛','又去岛上了']),isEmpty);
    expect(SimulatedDiaryQuality.repeatedTopics(['去鱼缸岛','一起画画']),isEmpty);
  });

  test('transport cannot crowd out screen and message signals, pruning keeps the same cap',() async {
    final sql=await db.database;
    final start=DateTime.now().subtract(const Duration(minutes:5));
    final batch=sql.batch();
    for(int i=0;i<825;i++){
      batch.insert('device_events',{'id':'device$i','source':i==0?'screen':'notification',
        'event_type':'posted','occurred_at':start.millisecondsSinceEpoch+i,
        'metadata_json':i<2?'{}':i==2?'broken':'{"category":"transport"}'});
    }
    await batch.commit(noResult:true);
    expect(await db.recentDeviceEvents(limit:240),hasLength(240));
    expect(await db.recentDeviceEvents(limit:240,activityOnly:true),hasLength(3));
    expect(await db.deviceEventsAfter(start,limit:240,activityOnly:true),hasLength(2));
    expect(await db.pruneTableByAgeAndCap(table:'device_events',timeColumn:'occurred_at',
        maxAge:const Duration(days:21),maxRows:20),805);
    final kept=await sql.query('device_events',orderBy:'occurred_at');
    expect(kept,hasLength(20));
    expect(kept.first['id'],'device805');
  });

  test('game planning uses in-range qualified chat pairs only',() async {
    await pair(1,'游戏厅旧指令','旧回答',sent:now.subtract(const Duration(minutes:20)));
    await db.setSetting('conversation_context_reset_at',
        now.subtract(const Duration(minutes:10)).millisecondsSinceEpoch.toString());
    await pair(2,'游戏厅演戏指令','演戏回答',fiction:true,sent:now.subtract(const Duration(minutes:6)));
    await pair(3,'游戏厅打开第一关','试试这招',sent:now.subtract(const Duration(minutes:4)));
    await db.insertMessage(ChatMessage(id:'fishbowl:test:elsewhere',role:'assistant',
        isProactive:true,proactiveIntent:'social_share',content:'在岛上玩游戏厅',
        createdAt:now.subtract(const Duration(minutes:2))));
    final value=await CedarConversationContext.load(db,now);
    expect(value,contains('打开第一关'));
    expect(value,contains('试试这招'));
    for(final text in ['旧指令','演戏指令','演戏回答','在岛上玩游戏厅']) {
      expect(value,isNot(contains(text)));
    }
  });

  test('private reflection manifest stays local and invalid dependencies block reuse',() async {
    await pair(1,'我昨晚决定早睡','那就早点休息');
    await pair(2,'我试着去散步了','走得慢一点');
    final sql=await db.database;
    final sources=await ConversationSourceStore.materialsById(sql,['u1','u2']);
    final topic=<String,dynamic>{'id':'r','question':'是否要早点休息？',
      'source_id':'chat:u1','source_quote':'我昨晚决定早睡',
      'source_manifest':[for(final row in sources)row.source.toJson(),
        {'dream_state_hash':'legacy','prompt':'旧梦境资料不得外发'}]};
    final view=DeepReflectionContext(raw:'',reset:'',topic:topic);
    for(final part in [view.prompt,view.invitation,jsonEncode(DeepReflectionContext.forPrompt(topic))]){
      expect(part,contains('是否要早点休息'));
      expect(part,isNot(contains('旧梦境资料不得外发')));
      expect(part,isNot(contains('source_manifest')));
    }
    expect(await DeepReflectionStore.topicAvailable(sql,topic),isTrue);
    expect(await DeepReflectionStore.topicAvailable(sql,{...topic,'source_quote':'原话并不存在'}),isFalse);
    await sql.update('messages',{'content':'已被修改'},where:'id=?',whereArgs:['u2']);
    expect(await DeepReflectionStore.topicAvailable(sql,topic),isFalse);
  });

  test('settled discussion stays background, rechecked before use and commit',() async {
    final sql=await db.database;
    const id='cedar-share:cedar-play-revisit';
    await db.insertMessage(ChatMessage(id:id,role:'assistant',isProactive:true,
        proactiveIntent:'social_share',content:'我更喜欢走得慢一点',createdAt:now.subtract(const Duration(minutes:5))));
    await db.setSetting(DeepReflectionStore.stateKey,jsonEncode({'topic':{
      'phase':'settled','view':'这条路看起来很有趣','source_id':'chat:$id',
      'reset':await db.getSetting(DeepReflectionStore.resetKey)??''}}));
    final first=await DreamMaterial.collect(db,{},now,weekly:false);
    final view=first.background.singleWhere((row)=>row['kind']=='previous_discussed_view');
    expect(view['evidence_allowed'],false);
    expect(await first.backgroundGuard!(sql),isTrue);
    await sql.delete('messages',where:'id=?',whereArgs:[id]);
    expect(await first.backgroundGuard!(sql),isFalse);
    final fresh=await DreamMaterial.collect(db,{},now,weekly:false);
    expect(fresh.background.any((row)=>row['kind']=='previous_discussed_view'),isFalse);
    await db.setSetting(DeepReflectionStore.stateKey,jsonEncode({'topic':{
      'phase':'settled','view':'岛上过往的观点','source_id':'chat:fishbowl:absent:old',
      'reset':await db.getSetting(DeepReflectionStore.resetKey)??''}}));
    final old=await DreamMaterial.collect(db,{},now,weekly:false);
    expect(old.background.any((row)=>row['kind']=='previous_discussed_view'),isFalse);
  });

  test('native encoding roles, rank pool, ordered decoding and invalid indices',() {
    final q=QwenRecallClient.embeddingRequest(['我的书架'],query:true);
    final d=QwenRecallClient.embeddingRequest(['a','b'],query:false);
    expect((q['parameters'] as Map)['text_type'],'query');
    expect((q['parameters'] as Map)['instruct'],isNotEmpty);
    expect((d['parameters'] as Map)['text_type'],'document');
    expect((d['parameters'] as Map).containsKey('instruct'),isFalse);
    expect(() => QwenRecallClient.embeddingRequest(['q','doc'],query:true),throwsArgumentError);
    final rank=QwenRecallClient.rankingRequest('书架',List.filled(40,'资料'));
    expect((rank['parameters'] as Map)['top_n'],40);
    Map payload(int id)=>{'output':{'embeddings':[
      {'text_index':id,'embedding':List.filled(1024,2)},
      {'text_index':0,'embedding':List.filled(1024,1)}]}};
    expect(QwenRecallClient.embeddingResponse(payload(1),2).first.first,1);
    expect(()=>QwenRecallClient.embeddingResponse(payload(0),2),throwsA(isA<RecallFailure>()));
  });
}
