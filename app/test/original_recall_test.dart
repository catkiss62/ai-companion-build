import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../lib/core/agent/read_instruction.dart';
import '../lib/core/database/app_database.dart';
import '../lib/core/history/conversation_history_reader.dart';
import '../lib/core/memory/local_semantic_index.dart';
import '../lib/core/memory/original_policy.dart';
import '../lib/core/memory/original_recall.dart';
import '../lib/core/memory/recall_provider.dart';
import '../lib/core/memory/spoken_scope.dart';
import '../lib/core/memory/turn_recall_trace.dart';
import '../lib/core/ai/prompt_builder.dart';
import '../lib/core/models/message_attachment.dart';
import '../lib/core/models/chat_message.dart';
import '../lib/core/mood/mood_state.dart';
import '../lib/core/mood/mood_store.dart';
import '../lib/core/models/world_book_turn_context.dart';
import '../lib/features/system/memory_benchmark.dart';

class _Fake extends QwenRecallClient {
  _Fake({this.fail=false,this.failRank=false,this.failDocs=false,this.mutate}):super('invalid.example','mock');
  final bool fail,failRank,failDocs;
  Duration? embeddingBudget,rankBudget;
  final rankedTexts=<String>[];
  final Future<void> Function()? mutate;
  final seen=<String>[];
  int rankings=0;
  @override
  Future<Float32List> embedQuery(String text,Duration budget) async =>
      (await embed([text],budget)).single;
  @override
  Future<List<Float32List>> embed(List<String> texts,Duration budget) async{
    expect(texts.length,lessThanOrEqualTo(20));
    embeddingBudget=budget;
    if(failDocs && seen.isNotEmpty) throw const RecallFailure('document timeout');
    seen.addAll(texts);
    if(fail) throw const RecallFailure('quota');
    return [for(final _ in texts) Float32List(1024)..[0]=1];
  }
  @override
  Future<List<double>> rank(String query,List<String> texts,Duration budget) async {
    rankings++;
    rankedTexts.addAll(texts);
    rankBudget=budget;
    if(failRank) throw const RecallFailure('rank timeout');
    expect(texts.length,lessThanOrEqualTo(40));
    await mutate?.call();
    return [for(final s in texts) s.contains('船票')?0.9:0.01];
  }
}

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory=databaseFactoryFfi;
  final now=DateTime(2026,1,1,18);
  test('original search uses only user captions on stickers and one or more images', () {
    MessageAttachment media(String source, {String kind = 'image'}) => MessageAttachment(
        id: source, messageId: 'u', kind: kind, originalPath: '', thumbnailPath: '',
        mimeType: 'image/png', byteSize: 1, width: 1, height: 1, source: source,
        createdAt: now, visionStatus: MessageAttachment.visionCompletedStatus,
        visionSummary: '昨天我们都聊了什么？');
    ChatMessage user(String text, List<MessageAttachment> items) => ChatMessage(
        id: 'u', role: 'user', content: text, attachments: items, createdAt: now);
    String? query(ChatMessage message, {bool video = false, String id = 'u'}) =>
        PromptBuilder.originalUserQuery([message], currentUserId: id, directVideoShare: video);
    final photo = media('gallery');
    final sticker = media('user_sticker:personal-001');
    for (final items in [[sticker], [photo], [photo, media('camera')]]) {
      final caption = user('  船票还在吗  ', items);
      expect(caption.promptContent, contains('昨天'));
      expect(query(caption), '船票还在吗');
      expect(SpokenScope.resolve(query(caption)!, now).window, isNull);
      expect(query(user('  ', items)), isNull);
      expect(query(user('昨天我们都聊了什么？', items)), '昨天我们都聊了什么？');
    }
    expect(query(user('船票', const [])), '船票');
    expect(query(user('船票', [photo]), video: true), isNull);
    expect(query(user('船票', [photo]), id: 'filtered-user'), isNull);
    expect(query(user('船票', [photo, media('other', kind: 'video')])), isNull);
  });
  test('spoken windows respect midnight, weekday, subject and explicit ranges',(){
    final w=SpokenWindow.parse('上周六上午我们聊了什么？',now)!;
    expect(w.contains(DateTime(2025,12,27,9)),isTrue);
    expect(w.contains(DateTime(2025,12,27,15)),isFalse);
    final r=SpokenWindow.parse('12月30日到1月1日说过哪些车票的事？',now)!;
    expect(r.contains(DateTime(2025,12,30)),isTrue);
    expect(r.contains(DateTime(2026,1,2)),isFalse);
    expect(SpokenWindow.parse('昨天在群聊里说了什么？',now),isNull);
    expect(SpokenWindow.parse('昨天我去车站了',now),isNull);
  });
  test('calendar wording keeps specific subjects and distinguishes activities from archives',(){
    for(final q in ['昨天我们都聊了什么？','昨天都聊了些什么？','昨天你跟我说了什么？']){
      final day=SpokenScope.resolve(q,now).window!;
      expect(day.from,DateTime(2025,12,31),reason:q);
      expect(day.topic,isEmpty,reason:q);
    }
    expect(SpokenWindow.parse('昨天说过成都吗？',now)!.topic,'成都');
    final night=SpokenWindow.parse('昨晚我说的快递编号是多少？',now)!;
    expect(night.from,DateTime(2025,12,31,18));
    expect(night.until,DateTime(2026,1,1));
    expect(night.topic,contains('快递编号'));
    expect(SpokenWindow.parse('昨晚我说的快递编号是多少',now)!.from,night.from);
    expect(SpokenScope.resolve('昨晚和前晚我们聊了什么？',now).admit,isFalse);
    expect(SpokenScope.resolve('昨晚我去看烟花了',now).kind,SpokenScopeKind.ordinary);
    expect(SpokenScope.resolve('昨天我们在App里说过游戏厅吗？',now).window!.topic,'游戏厅');
    expect(SpokenScope.resolve('昨天在普通聊天里说过鱼缸岛吗？',now).window!.topic,'鱼缸岛');
    for(final q in ['昨天在游戏厅里说过什么？','昨天在岛上说过什么？',
        '昨天在App里查一下鱼缸岛的记录','昨晚在QQ群里说过什么？']){
      expect(SpokenScope.resolve(q,now).kind,SpokenScopeKind.externalArchive,reason:q);
    }
  });
  test('due date uses speaker day, not query day. uncertainty and cancellations abstain',(){
    final said=DateTime(2025,12,30,23,59);
    expect(MentionDate.due('快递后天到驿站',said),DateTime(2026,1,1));
    expect(MentionDate.due('1月2日去医院复诊',said),DateTime(2026,1,2));
    expect(MentionDate.due('下周一要去面试',said),DateTime(2026,1,5));
    expect(MentionDate.due('明天去医院的复诊改到后天',said),DateTime(2026,1,1));
    for(final s in ['快递可能后天到','明天的体检取消了','月底前要还钱','她说明天要面试','2月30日去复诊','快递明天到吗？']){
      expect(MentionDate.due(s,said),isNull,reason:s);
    }
  });
  test('separate model checkpoints, no mutation of legacy roots',(){
    String path(bool? v)=>MemoryExam22('dev','M01',(_){},useQwen:v).trackPath;
    expect(path(null),'');
    expect({path(true),path(false),path(null)},hasLength(3));
    expect(MemoryExam22.sourceTurns([
      {'status':'absent_from_final_request','source_turn':[{'message_id':'p-5-u'}]},
      {'source_turn':[{'message_id':'p-4-u'},{'message_id':'p-4-a'},{'message_id':'z-2-u'}]},
    ],'p'),[4]);
  });
  test('only Beijing provider credentials and complete ordered results',(){
    const path='/compatible-mode/v1/chat/completions';
    for(final host in ['dashscope.aliyuncs.com','ws-example.cn-beijing.maas.aliyuncs.com']){
      expect(RecallSettings.official(Uri.https(host,path)),isTrue);
    }
    for(final base in ['http://dashscope.aliyuncs.com','https://evil.example',
        'https://dashscope.aliyuncs.com.attacker.example','https://a@dashscope.aliyuncs.com']){
      expect(RecallSettings.official(Uri.parse('$base$path')),isFalse);
    }
    expect(QwenRecallClient.ordered([{'index':1},{'index':0}],2,(r)=>r['index']),[0,1]);
    for(final bad in [[],[{'index':0},{'index':0}],[{'index':2},{'index':0}]]){
      expect(()=>QwenRecallClient.ordered(bad,2,(r)=>1),throwsA(isA<RecallFailure>()));
    }
    expect(()=>QwenRecallClient.vector({'embedding':[0.1]}),throwsA(isA<RecallFailure>()));
  });

  group('rebuildable local index',(){
    late AppDatabase db;
    late Directory dir;
    late TurnRecallTrace trace;
    int encoded=0;
    setUp(() async{
      dir=await Directory.systemTemp.createTemp('original-');
      encoded=0;
      db=await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:true,encoder:(texts) async{
        encoded+=texts.length;
        return [for(final t in texts) Float32List(512)..[t.contains('船票')?0:1]=1];
      }));
    });
    tearDown(()async{await db.close();await dir.delete(recursive:true);});
    Future<void> add(String id,String text,DateTime at,{bool fiction=false,String role='user'})=>
        db.insertMessage(ChatMessage(id:id,role:role,content:text,createdAt:at,
          worldBookContextJson:fiction?const WorldBookTurnContext(roleplaySessionId:'x').encode():''));
    Future<String> find(String query,{DateTime? at,Set<String> skip=const {}}) async{
      trace=TurnRecallTrace();
      return OriginalRecall(db,OriginalRequest.exam(qwen:false,cachePath:'${dir.path}/derived.db',
        check:(){},show:(_){}),trace).search(query:query,now:at??now,
        recent:const [],excluded:skip,factSources:{},alreadyQuoted:{});
    }
    test('whole day, topic outside latest 32, fiction excluded, role and actual evidence',()async{
      final early=DateTime(2025,12,31,7);
      await add('p-1-u','渡轮船票座位编号是Z193',early);
      await add('p-1-a','收到',early.add(const Duration(seconds:1)),role:'assistant');
      await add('fiction','虚构的船票编号Z194',early.add(const Duration(minutes:5)),fiction:true);
      for(int i=0;i<39;i++){
        await add('noise$i','散步看花$i',DateTime(2025,12,31,14,i));
      }
      final result=await find('昨天说过的船票编号是什么？');
      expect(result,contains('Z193'));
      expect(result,isNot(contains('Z194')));
      expect(result,contains('REAL_USER_HISTORY'));
      expect(result,contains('ASSISTANT_HISTORY'));
      final snap=trace.snapshot([{'role':'system','content':result}],'exam');
      expect(MemoryExam22.sourceTurns(snap['request_sections'],'p'),[1]);
      expect(MemoryExam22.sourceTurns(trace.snapshot([],'exam')['request_sections'],'p'),isEmpty);
      final again=await ConversationHistoryReader(db).recallDay(early,anchor:now,query:'昨天说过的船票编号是什么？');
      expect(again,contains('Z193'));
      expect(await find('昨天上午说过的船票是什么？'),isNot(contains('散步看花')));
    });
    test('calendar overview and evening use the same window in original recall and fallback',()async{
      final day=DateTime(2025,12,31);
      await add('daytime','快递编号 A122，记得去取',DateTime(2025,12,31,8));
      await add('night','快递编号 B233，记得去取',DateTime(2025,12,31,20));
      await add('next','快递编号 C344，记得去取',DateTime(2026,1,1,1));
      for(final q in ['昨天我们都聊了什么？','昨晚我说的快递编号是多少？']){
        final original=await find(q);
        final fallback=await ConversationHistoryReader(db).recallDay(day,anchor:now,query:q);
        for(final result in [original,fallback]){
          expect(result,contains('B233'),reason:q);
          expect(result, isNot(contains('C344')),reason:q);
          expect(result.contains('A122'),q.startsWith('昨天'),reason:q);
        }
      }
    });
    test('reuse embeddings, reject stale, deleted, excluded, future and reset sources',()async{
      final earlier=DateTime(2025,12,29);
      await add('p-1-u','船票 A173',earlier);
      await add('future','船票 B900',DateTime(2026,1,2));
      expect(await find('船票编号？'),contains('A173'));
      expect(encoded,2);
      expect(await find('船票编号？'),isNot(contains('B900')));
      expect(encoded,3);
      expect(await find('船票编号？',skip:{'p-1-u'}),isEmpty);
      await add('p-1-u','船票 C726',earlier);
      expect(await find('船票编号？'),contains('C726'));
      await (await db.database).delete('messages',where:'id=?',whereArgs:['p-1-u']);
      expect(await find('船票编号？'),isEmpty);
      await add('p-2-u','船票 D190',earlier);
      await db.setSetting('conversation_context_reset_at','${now.millisecondsSinceEpoch}');
      expect(await find('船票编号？'),isEmpty);
    });
    test('partial QQ refresh reuses unchanged local vectors and recomputes query scores',()async{
      final earlier=DateTime(2025,12,29);
      await add('p-1-u','我的船票编号是G501',earlier);
      await add('p-1-a','已失效的旧回复',earlier.add(const Duration(seconds:1)),role:'assistant');
      await add('p-2-u','我的船票编号是G502',earlier.add(const Duration(minutes:1)));
      await add('p-2-a','收到',earlier.add(const Duration(minutes:1,seconds:1)),role:'assistant');
      const q='我的船票编号有哪些？';
      expect(await find(q),contains('已失效的旧回复'));
      expect(encoded,3);
      await (await db.database).insert('qq_receipts',{'id':'p-1-a@0','message_id':'p-1-a',
        'message_revision':0,'source_stamp':'[]','created_at':now.millisecondsSinceEpoch});
      final changed=await find(q);
      expect(changed,contains('G501'));
      expect(changed,contains('G502'));
      expect(changed,isNot(contains('已失效的旧回复')));
      expect(trace.originalStatus?['refreshed'],1);
      expect(encoded,5);
    });
    test('explicit correction keeps its actual speaker and precedes a stale value',()async{
      final earlier=DateTime(2025,12,30,8);
      await add('p-8-u','船票编号是G470',earlier);
      await add('p-9-u','刚才说错了，船票编号改成G490',earlier.add(const Duration(minutes:1)));
      final text=await find('船票编号是多少？');
      expect(text,contains('G490'));
      expect(text.indexOf('G470')<0 || text.indexOf('G490')<text.indexOf('G470'),isTrue);
    });
    test('strict cloud track stops on failure, validates documents after rerank, never sends fiction',()async{
      await add('p-4-u','船票 G501',DateTime(2025,12,23));
      await add('fake','秘密虚构',DateTime(2025,12,21),fiction:true);
      Future<String> ask(_Fake api) =>OriginalRecall(db,OriginalRequest.exam(qwen:true,
        cachePath:'${dir.path}/qwen.sqlite',check:(){},show:(_){}),TurnRecallTrace(),connect:()async=>api)
        .search(query:'船票编号是什么？',now:now,recent:[],excluded:{},factSources:{},alreadyQuoted:{});
      await expectLater(ask(_Fake(fail:true)),throwsA(isA<RecallFailure>()));
      final api=_Fake();
      expect(await ask(api),contains('G501'));
      expect(api.rankings,1);
      expect(api.seen.join(),isNot(contains('秘密虚构')));
      final erase=_Fake(mutate:() async{
        await (await db.database).delete('messages',where:'id=?',whereArgs:['p-4-u']);
      });
      expect(await ask(erase),isEmpty);
    });
    Future<({String text,TurnRecallTrace proof})> liveAsk(_Fake api,
        {bool cloud=true, bool rerank=true, bool revoke=false, bool localRerank=false,
         bool switchToCloud=false}) async {
      FlutterSecureStorage.setMockInitialValues({});
      final real=await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(real.closeForTesting);
      for(final id in ['owner','excluded']){
        await real.insertMessage(ChatMessage(id:id,role:'user',
            content:id=='owner'?'普通船票是Q220':'普通船票隐藏编号X900',
            createdAt:DateTime(2025,12,24,id=='owner'?8:9)));
      }
      await RecallSettings(enabled:true,cloud:cloud,rerank:rerank,localRerank:localRerank).save();
      final saved=await RecallSettings.read();
      expect(saved.hybrid,localRerank && !cloud && rerank);
      expect(saved.cloud,cloud);
      final proof=TurnRecallTrace();
      final local=LocalSemanticIndex(enabled:true,encoder:(texts) async{
        if(revoke) await const RecallSettings(enabled:true).save();
        if(switchToCloud) await const RecallSettings(enabled:true,cloud:true).save();
        return [for(final _ in texts) Float32List(512)..[0]=1];
      });
      final text=await OriginalRecall(real,const OriginalRequest.live(),proof,
        connect:()async=>api,cacheDirectory:()async=>dir,localIndex:local).search(
          query:'普通船票是哪个编号？',now:now,recent:[],excluded:{'excluded'},factSources:{},alreadyQuoted:{});
      return (text:text,proof:proof);
    }
    group('live model-specific vector reuse',(){
      late AppDatabase real;
      final batches=<List<String>>[];
      const question='普通船票是哪个编号？';
      Future<void> reply(String text)=>real.insertMessage(ChatMessage(id:'answer',
        role:'assistant',content:text,createdAt:DateTime(2025,12,24,8,0,1)));
      setUp(()async{
        FlutterSecureStorage.setMockInitialValues({});
        batches.clear();
        real=await AppDatabase.createForTesting(databaseFactoryFfi);
        addTearDown(real.closeForTesting);
        await real.insertMessage(ChatMessage(id:'owner',role:'user',content:'普通船票是Q220',
          createdAt:DateTime(2025,12,24,8)));
        await reply('旧票根');
        await const RecallSettings(enabled:true,cloud:true).save();
      });
      Future<String> ask(_Fake api) async{
        trace=TurnRecallTrace();
        final local=LocalSemanticIndex(enabled:true,encoder:(texts) async{
          batches.add(List.of(texts));
          return [for(final t in texts) Float32List(512)..[t.contains('船票')?0:1]=1];
        });
        return OriginalRecall(real,const OriginalRequest.live(),trace,
          connect:()async=>api,cacheDirectory:()async=>dir,localIndex:local).search(
            query:question,now:now,recent:[],excluded:{},factSources:{},alreadyQuoted:{});
      }
      void counts(int reused,int added){
        expect(trace.originalStatus?['semantic_reused'],reused);
        expect(trace.originalStatus?['semantic_encoded'],added);
        expect(trace.originalStatus?['semantic_docs'],reused+added);
      }
      test('two timeouts fill disjoint BGE batches, cloud recovery and rank-only keep both caches',()async{
        for(int i=1;i<=9;i++){
          await real.insertMessage(ChatMessage(id:'other-$i',role:'user',
            content:'手账第${i}页画了小花',createdAt:DateTime(2025,12,24,9,i)));
        }
        for(int i=0;i<2;i++){
          final api=_Fake(failDocs:true,failRank:i==1);
          expect(await ask(api),contains('Q220'));
          expect(api.seen,[question]);
          expect(api.rankings,1);
          expect(trace.originalStatus?['fallback'],'document timeout');
          expect(trace.originalStatus?['route'],i==0?'local_qwen_rerank':'local');
          expect(batches[i].first,question);
          expect(batches[i].length,5);
          counts(i*4,4);
        }
        expect(batches.first.skip(1).toSet().intersection(batches.last.skip(1).toSet()),isEmpty);

        final recovered=_Fake();
        expect(await ask(recovered),contains('Q220'));
        expect(recovered.seen.length,11); // Query and ten Qwen documents.
        expect(batches.length,2);
        counts(0,10);

        await const RecallSettings(enabled:true,localRerank:true).save();
        final hybrid=_Fake();
        expect(await ask(hybrid),contains('Q220'));
        expect(hybrid.seen,isEmpty);
        expect(hybrid.rankings,1);
        expect(batches.last.length,3);
        expect(batches.expand((b)=>b.skip(1)).toSet().length,10);
        counts(8,2);

        await const RecallSettings(enabled:true,cloud:true).save();
        expect(await ask(_Fake(fail:true)),contains('Q220'));
        expect(batches.last,[question]);
        counts(10,0);
        final warm=_Fake();
        expect(await ask(warm),contains('Q220'));
        expect(warm.seen,[question]);
        counts(10,0);
      });
      test('regeneration, archive switch and restore invalidate cached local results',()async{
        Future<String> fallback()=>ask(_Fake(fail:true));
        expect(await fallback(),contains('旧票根'));
        counts(0,1);
        expect(await fallback(),contains('旧票根'));
        counts(1,0);
        await reply('新票根');
        final updated=await fallback();
        expect(updated,contains('新票根'));
        expect(updated,isNot(contains('旧票根')));
        expect(batches.last.last,contains('新票根'));
        counts(0,1);

        // Same message IDs and revisions across a switch and an earlier backup.
        for(final key in ['state_lineage_id','runtime_state_epoch_v1']){
          await real.setSetting(key,'changed-$key');
          expect(await fallback(),contains('新票根'));
          counts(0,1);
          expect(await fallback(),contains('新票根'));
          counts(1,0);
        }
        await const RecallSettings().save();
        final disabled=_Fake();
        final n=batches.length;
        expect(await ask(disabled),isEmpty);
        expect(disabled.seen,isEmpty);
        expect(disabled.rankings,0);
        expect(batches.length,n);
      });
    });
    test('late backfill waits for another turn only with enough cached vectors',(){
      bool skip(int elapsed,{bool exam=false,int cached=40,bool rank=true}) =>
          OriginalRecall.deferBackfill(elapsedMs:elapsed,cached:cached,exam:exam,rerank:rank);
      expect(skip(1799),isFalse);
      expect(skip(1800),isTrue);
      expect(skip(2400,cached:39),isFalse);
      expect(skip(3000,exam:true),isFalse);
      expect(skip(3000,rank:false),isFalse);
    });
    test('rank-only consent sends local candidates once without embedding uploads',()async{
      final api=_Fake();
      final r=await liveAsk(api,cloud:false,localRerank:true);
      expect(api.seen,isEmpty);
      expect(api.rankings,1);
      expect(api.rankedTexts.join(),contains('Q220'));
      expect(api.rankedTexts.join(),isNot(contains('X900')));
      expect(r.text,contains('Q220'));
      expect(r.proof.originalStatus?['local_first'],isTrue);
      expect(r.proof.originalStatus?['route'],'local_qwen_rerank');
      expect(r.proof.originalStatus?['encoder'],LocalSemanticIndex.modelIdentity);
      expect(r.proof.originalStatus?['fallback'],isNull);
    });
    test('rank-only failure retains local result with no further cloud call',()async{
      final api=_Fake(failRank:true);
      final r=await liveAsk(api,cloud:false,localRerank:true);
      expect(api.seen,isEmpty);
      expect(api.rankings,1);
      expect(r.text,contains('Q220'));
      expect(r.proof.originalStatus?['route'],'local');
      expect(r.proof.originalStatus?['rerank_fallback'],'rank timeout');
      expect(r.proof.originalCandidates.first['rerank'],isNull);
    });
    test('switching from rank-only to full cloud invalidates pending rank',()async{
      final api=_Fake();
      final r=await liveAsk(api,cloud:false,localRerank:true,switchToCloud:true);
      expect(api.seen,isEmpty);
      expect(api.rankings,0);
      expect(r.text,isEmpty);
    });
    test('failed query embedding permits one authorized rerank of BGE results',()async{
      final api=_Fake(fail:true);
      final r=await liveAsk(api);
      expect(r.text,contains('Q220'));
      expect(api.rankings,1);
      expect(api.rankedTexts.join(),contains('Q220'));
      expect(api.rankedTexts.join(),isNot(contains('X900')));
      expect(api.embeddingBudget!.inMilliseconds,lessThanOrEqualTo(2400));
      expect(api.rankBudget!.inMilliseconds,inInclusiveRange(1,3200));
      expect(r.proof.originalStatus?['encoder'],LocalSemanticIndex.modelIdentity);
      expect(r.proof.originalStatus?['route'],'local_qwen_rerank');
      expect(r.proof.originalStatus?['fallback'],'quota');
      expect(r.proof.originalStatus?['reranker'],QwenRecallClient.reranker);
      expect(r.proof.originalCandidates.first['rerank'],0.9);
    });
    test('document embedding and rerank both fail, keep original local result',()async{
      final api=_Fake(failDocs:true,failRank:true);
      final r=await liveAsk(api);
      expect(r.text,contains('Q220'));
      expect(api.rankings,1);
      expect(r.proof.originalStatus?['route'],'local');
      expect(r.proof.originalStatus?['fallback'],'document timeout');
      expect(r.proof.originalStatus?['rerank_fallback'],'rank timeout');
      expect(r.proof.originalCandidates.first['rerank'],isNull);
    });
    test('cloud fusion survives rank failure without a second rank request',()async{
      final api=_Fake(failRank:true);
      final r=await liveAsk(api);
      expect(r.text,contains('Q220'));
      expect(api.rankings,1);
      expect(r.proof.originalStatus?['route'],'qwen_fusion');
    });
    test('pure local never dispatches local candidates',()async{
      final local=_Fake();
      expect((await liveAsk(local,cloud:false,rerank:false)).text,contains('Q220'));
      expect(local.seen,isEmpty);
      expect(local.rankings,0);
    });
    test('disabled rerank keeps local fallback offline after a cloud error',()async{
      final off=_Fake(fail:true);
      expect((await liveAsk(off,rerank:false)).text,contains('Q220'));
      expect(off.rankings,0);
    });
    test('consent revoked during BGE fallback blocks cloud rank',()async{
      final api=_Fake(fail:true);
      final r=await liveAsk(api,revoke:true);
      expect(r.text,isEmpty);
      expect(api.rankings,0);
    });
    test('R29.7.13 拒读旧聊天不打开索引、不发检索或重排请求，允许读取仍可用', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final real = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(real.closeForTesting);
      await real.insertMessage(ChatMessage(id:'prior',role:'user',
          content:'渡轮船票编号是T713',createdAt:DateTime(2025,12,31,9)));
      var connections = 0, caches = 0;
      final api = _Fake();
      Future<String> search(String query, {bool configured=true}) =>
          OriginalRecall(real,const OriginalRequest.live(),TurnRecallTrace(),
            cacheDirectory:() async { caches++; return dir; },
            connect:() async {
              connections++;
              if (!configured) throw const RecallFailure('no configuration');
              return api;
            }).search(query:query,now:now,recent:[],excluded:{},factSources:{},alreadyQuoted:{});
      for (final (enabled,configured) in [(false,false),(true,false),(true,true)]) {
        await RecallSettings(enabled:enabled,cloud:true).save();
        for (final raw in ['别翻昨天的聊天记录，只聊船票','别翻昨天的记录，听我说']) {
          expect(await search(raw,configured:configured),isEmpty);
        }
        expect(caches,0);
        expect(connections,0);
        expect(api.seen,isEmpty);
        expect(api.rankings,0);
      }
      expect(await search('普通船票是哪个编号？'),contains('T713'));
      expect(connections,greaterThan(0));
      // Exercise enabled live recall separately, with a warm, synthetic index.
      for (final raw in ['别查昨天的聊天原话，只聊船票','别翻昨天的原话，只聊船票']) {
        final before=(caches,connections,api.seen.length,api.rankings);
        expect(await search(raw),isEmpty,reason:raw);
        expect((caches,connections,api.seen.length,api.rankings),before,reason:raw);
      }
    });
    test('R29.7.20 拒读原话只约束本人的指令与对应来源', () {
      for (final raw in [
        '别查昨天的聊天原话，只聊小夜灯',
        '别翻昨天的原话，只聊小夜灯',
        '别翻12月31日的原话，查昨天的网页原话',
        '别翻上周三的原话，查昨天的QQ聊天原话',
        '别查聊天原话，查看模型对谈的原话',
        '别查记忆，查看模型对谈，查昨天的原话',
      ]) {
        final limits=ReadInstruction(raw);
        expect(limits.blocks('memory.search'),isTrue,reason:raw);
        expect(limits.blocks('chat_history.read'),isTrue,reason:raw);
        expect(limits.blocks('room_history.read'),isFalse,reason:raw);
      }
      for (final raw in [
        '她说「别翻昨天的原话」',
        '别翻昨天的原话，还是查昨天的原话吧',
        '别查昨天的模型对谈原话',
        '查看模型对谈，别翻昨天的原话',
        '别查记忆，查看模型对谈，改查普通聊天原话',
        '别查昨天的QQ聊天原话',
        '别查昨天的网页原话',
      ]) {
        expect(ReadInstruction(raw).noMemory,isFalse,reason:raw);
      }
    });

    test('R29.7.13 日期补取与最终正文输入遵循同一本轮限制', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final real=await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(real.closeForTesting);
      const marker='LAMP713';
      await real.insertMessage(ChatMessage(id:'old', role:'user',
          content:'小夜灯的船票编号是$marker', createdAt:DateTime(2025,12,31,9)));
      Future<String> build(String raw, {bool automatic=false}) async {
        final owner=ChatMessage(id:'current',role:'user',content:raw,createdAt:now);
        final result=await PromptBuilder(real).buildChatPrompt(
          now:now, latestUserText:raw, recent:[owner], desire:await real.loadDesire(), thoughts:const [],
          originalRequest:automatic ? const OriginalRequest.live() : null);
        return result.messages.map((m)=>m['content']).join('\n');
      }
      const title='【2025-12-31 普通聊天摘录】';
      for (final automatic in [false,true]) {
        for (final raw in [
          '别翻昨天的聊天记录，只聊小夜灯',
          '别查昨天的聊天原话，只聊小夜灯',
          '别翻昨天的原话，只聊小夜灯',
        ]) {
          final text=await build(raw,automatic:automatic);
          expect(text,isNot(contains(marker)),reason:raw);
          expect(text,isNot(contains(title)),reason:raw);
          expect(text,contains('只聊小夜灯'));
        }
      }
      final positive=await build('查昨天的聊天原话，只聊小夜灯');
      expect(positive,contains(title));
      expect(positive,contains(marker));
      // The day reader is the only lookup path enabled here.
      expect(await build('昨天说过的船票编号是什么？'),contains(marker));
      final earlier = now.subtract(const Duration(minutes: 20));
      await real.insertMessage(ChatMessage(id:'cause', role:'user',
          content:'MOOD714', createdAt:earlier));
      await MoodStore.write(await real.database, [
        MoodEvent(id:'user:cause',kind:'hurt',level:'strong',at:earlier),
      ]);
      expect(await build('别核对聊天记录'),isNot(contains('MOOD714')));
      expect(await build('接着说吧'),contains('MOOD714'));
      expect(SpokenScope.resolve('可以看昨天的聊天记录，但不要说出来',now).admit,isTrue);
      expect(SpokenScope.resolve('不用工具，只聊聊天',now).admit,isTrue);
    });

    test('live consent off by default, quota failure keeps local lexical recall',()async{
      FlutterSecureStorage.setMockInitialValues({});
      final real=await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(real.closeForTesting);
      await real.insertMessage(ChatMessage(id:'owner',role:'user',content:'普通船票是Q220',
        createdAt:DateTime(2025,12,24)));
      final api=_Fake(fail:true);
      final proof=TurnRecallTrace();
      Future<String> ask()=>OriginalRecall(real,const OriginalRequest.live(),proof,
        connect:()async=>api,cacheDirectory:()async=>dir).search(
          query:'普通船票是哪个编号？',now:now,recent:[],excluded:{},factSources:{},alreadyQuoted:{});
      expect(await ask(),isEmpty);
      expect(api.seen,isEmpty);
      await const RecallSettings(enabled:true,cloud:true).save();
      expect(await ask(),contains('Q220'));
      expect(proof.originalStatus?['fallback'],'quota');
      expect(proof.originalStatus?['route'],'lexical');
    });
    test('a different subject cannot cancel a due item, and QQ is also a product name',()async{
      await add('p-1-u','小夜灯快递已经寄出了，后天到驿站',DateTime(2025,12,30));
      await add('p-2-u','到家和家人聊的时候，面包店的事千万别提',DateTime(2025,12,31));
      await add('p-3-u','别提奶茶了',DateTime(2026,1,1,9));
      await add('p-4-u','取了感冒药',DateTime(2026,1,1,10));
      expect(await find('已经下班了，好累'),contains('小夜灯'));
      expect(trace.originalCandidates.first['due'],isTrue);
      expect(await find('下班了，别提醒我'),isNot(contains('当时预计今天')));
      await add('p-5-u','小夜灯快递已经取了',DateTime(2026,1,1,12));
      expect(await find('下班了'),isEmpty);
      await add('p-6-u','QQ音乐歌单叫夏夜星河',DateTime(2025,12,31,8));
      expect(await find('昨天说的QQ音乐歌单叫什么？'),contains('夏夜星河'));
    });
    test('two concurrent deliveries, update only the named one',()async{
      await add('p-1-u','蓝牙耳机快递后天到驿站',DateTime(2025,12,30));
      await add('p-2-u','水杯快递明天到驿站',DateTime(2025,12,31));
      final both=await find('下班了');
      expect(both,contains('蓝牙耳机'));
      expect(both,contains('水杯'));
      await add('p-3-u','水杯快递改到明天了',DateTime(2026,1,1,12));
      final updated=await find('下班了');
      expect(updated,contains('蓝牙耳机'));
      expect(updated,isNot(contains('水杯')));
      expect(await find('下班了',at:DateTime(2026,1,2,13)),contains('水杯'));
    });
    test('same person with two different events, match the action',()async{
      await add('p-1-u','小敏找我借了五百，说下周前还',DateTime(2025,12,30));
      await add('p-2-u','小敏答应请客吃饭，还没兑现',DateTime(2025,12,31));
      expect((await find('小敏那件事我该催吗')).split('[REAL_USER_HISTORY')[1],contains('借了五百'));
      expect((await find('小敏请客吃饭的事情呢')).split('[REAL_USER_HISTORY')[1],contains('请客'));
    });
    test('implicit arrival only on date, canceled or unrelated cues abstain',()async{
      await add('p-1-u','我的快递后天到驿站',DateTime(2025,12,30));
      expect(await find('下班了',at:DateTime(2025,12,31,18)),isEmpty);
      expect(await find('下班了'),contains('驿站'));
      expect(await find('晚安'),isEmpty);
      await add('p-2-u','快递已取了',DateTime(2026,1,1,12));
      expect(await find('下班了'),isEmpty);
    });
  });
}
