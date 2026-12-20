import '../lib/core/memory/conversation_recall_policy.dart';
import '../lib/core/ai/prompt_builder.dart';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../lib/core/database/app_database.dart';
import '../lib/core/history/conversation_history_reader.dart';
import '../lib/core/memory/local_semantic_index.dart';
import '../lib/core/memory/original_policy.dart';
import '../lib/core/memory/original_recall.dart';
import '../lib/core/memory/recall_provider.dart';
import '../lib/core/memory/spoken_scope.dart';
import '../lib/core/memory/turn_recall_trace.dart';
import '../lib/core/models/chat_message.dart';
import '../lib/core/models/world_book_turn_context.dart';
import '../lib/features/system/memory_benchmark.dart';

class _Fake extends QwenRecallClient {
  _Fake({this.fail=false,this.mutate}):super('invalid.example','mock');
  final bool fail;
  final Future<void> Function()? mutate;
  final seen=<String>[];
  int rankings=0;
  @override
  Future<Float32List> embedQuery(String text,Duration budget) async =>
      (await embed([text],budget)).single;
  @override
  Future<List<Float32List>> embed(List<String> texts,Duration budget) async{
    expect(texts.length,lessThanOrEqualTo(20));
    seen.addAll(texts);
    if(fail) throw const RecallFailure('quota');
    return [for(final _ in texts) Float32List(1024)..[0]=1];
  }
  @override
  Future<List<double>> rank(String query,List<String> texts,Duration budget) async {
    rankings++;
    expect(texts.length,lessThanOrEqualTo(40));
    await mutate?.call();
    return [for(final s in texts) s.contains('船票')?0.9:0.01];
  }
}


class _Audit3Picker extends _Fake {
  @override
  Future<List<double>> rank(String query,List<String> texts,Duration budget) async {
    rankings++;
    return [for(final t in texts) t.contains('小敏')?0.98:0.10];
  }
}
class _Audit3Topic extends _Fake {
  final inputs=<String>[];
  @override
  Future<Float32List> embedQuery(String text,Duration budget) async {
    inputs.add(text);
    return (await embed([text],budget)).single;
  }
  @override
  Future<List<double>> rank(String query,List<String> texts,Duration budget) async {
    inputs.add(query);
    return [for(final t in texts) query.contains('雾港') && t.contains('雾港')?0.98:0.01];
  }
}
void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory=databaseFactoryFfi;
  final now=DateTime(2026,1,1,18);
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

    for(final count in [1,3]){
      test('AUD3 recall affinity $count',()async{
        await add('target','小敏从我这拿了300，说下周归还',DateTime(2025,12,1));
        for(int i=0;i<count;i++) {
          await add('other-$i','${['阿明','小宇','小梦'][i]}的借款金额是${i+4}00元',DateTime(2025,12,3+i));
        }
        final api=_Audit3Picker();
        final proof=TurnRecallTrace();
        final text=await OriginalRecall(db,OriginalRequest.exam(qwen:true,
          cachePath:'${dir.path}/qwen.sqlite',check:(){},show:(_){}),proof,connect:()async=>api)
          .search(query:'小敏的借款金额是多少',now:now,recent:[],excluded:{},factSources:{},alreadyQuoted:{});
        final rank=proof.originalCandidates.where((m)=>m['source_turn'].toString().contains('target')).map((e)=>[e['rerank'],e['final_rank']]).toList();
        print('AUD3 recall affinity=$count targetRank=$rank actual=${text.split("REAL_USER_HISTORY").skip(1).map((s)=>s.split("]").skip(1).join().trim()).toList()}');
      });
    }
    test('AUD3 recall repeated correction and action',()async{
      await add('previous','小敏的船票座位编号是G421',DateTime(2025,12,5));
      await add('correction','不是，改成G528了',DateTime(2025,12,5,0,1));
      await add('later','小敏的船票座位编号是G806，改成G528了',DateTime(2025,12,7));
      final text=await find('小敏的船票座位编号是多少');
      print('AUD3 recall control hasUpdated=${text.contains("G528")} hasOld=${text.contains("G421")}');
    });
    test('AUD3 recall date of speech and activity',()async{
      await add('spoken-am','晚上聚餐的时间定在七点半，海湾餐厅',DateTime(2025,12,31,9));
      await add('spoken-pm','快递放在楼下',DateTime(2025,12,31,19));
      for(final q in ['昨天说的聚餐时间是几点？','昨天说的晚上聚餐时间是几点？','昨天晚上说的聚餐时间是几点？']){
        final window=SpokenScope.resolve(q,now).window;
        final text=await find(q);
        final backup=await ConversationHistoryReader(db).recallDay(DateTime(2025,12,31),query:q,anchor:now);
        print('AUD3 recall date=$q hour=${window?.from.hour} catalog=${trace.originalStatus?["visible"]} selected=${text.contains("七点半")} backup=${backup.contains("七点半")}');
      }
    });
    test('AUD3 recall repeated identical phrase on two dates',()async{
      for(final day in [30,31]) {
        await add('day-$day','今天去了星海公园',DateTime(2025,12,day,9));
      }
      final output=await find('12月30日到12月31日说过哪些星海公园的事？');
      print('AUD3 recall identical catalog=${trace.originalStatus?["visible"]} candidates=${trace.originalCandidates.length} dates=${[30,31].where((i)=>output.contains("2025-12-$i")).toList()}');
    });
    for(final wording in ['今天所有事都别提醒我','今天所有事都不要提醒我','今天所有事都不要再提醒我']){
      test('AUD3 recall stopped event $wording',()async{
        final when=DateTime(2025,12,31,9);
        final refused=DateTime(2026,1,1,9);
        const plan='小夜灯快递明天到驿站';
        await add('planning',plan,when);
        await add('refusal',wording,refused);
        final direct=MentionDate.openToday([(text:plan,at:when),(text:wording,at:refused)],now);
        final text=await find('下班了');
        print('AUD3 recall stop=$wording direct=$direct indexed=${trace.originalStatus?["event_candidates"]} actual=${text.contains("小夜灯")}');
      });
    }

    for(final full in [true,false]) {
      test('AUD3 promptRecall abbreviated correction $full',()async{
        const q='上次我告诉你的船票座位编号是多少？';
        final when=DateTime(2025,12,4,9);
        await add('previous','船票座位编号是G471',when);
        await add('amend',full?'说错了，船票座位编号是M582':'说错了，是M582',when.add(const Duration(minutes:1)));
        final raw=await find(q);
        final user=ChatMessage(id:'live-now-u',role:'user',content:q,createdAt:now);
        final built=await PromptBuilder(db).buildChatPrompt(latestUserText:q,
          originalRequest:OriginalRequest.exam(qwen:false,cachePath:'${dir.path}/derived.db',
              check:(){},show:(_){}),recent:[user],desire:await db.loadDesire(),thoughts:const [],
          skipPublicWeb:true,now:now,nsfwActive:false,nsfwReferenceActive:false);
        final actual=built.messages.map((m)=>m['content']).join('\n');
        print('AUD3 promptRecall full=$full originalOld=${raw.contains("G471")} originalNew=${raw.contains("M582")} sentOld=${actual.contains("G471")} sentNew=${actual.contains("M582")} role=${built.messages.last["role"]}');
      });
    }


    test('AUD3 followRecall topic gets stripped',()async{
      await add('earlier','我看完《雾港》了，最后船长回家了',DateTime(2025,12,4));
      for(final q in ['后来呢','《雾港》后来呢']){
        final api=_Audit3Topic();
        final proof=TurnRecallTrace();
        final recent=[ChatMessage(id:'before',role:'user',content:'你还记得我看过《雾港》吗',createdAt:now.subtract(const Duration(minutes:2))),ChatMessage(id:'latest',role:'user',content:q,createdAt:now)];
        final contextual=ConversationRecallPolicy.contextualQuery(q,recent,currentMessageId:'latest',now:now);
        final text=await OriginalRecall(db,OriginalRequest.exam(qwen:true,
          cachePath:'${dir.path}/qwen.sqlite',check:(){},show:(_){}),proof,connect:()async=>api)
          .search(query:q,now:now,recent:recent,excluded:{'latest'},factSources:{},alreadyQuoted:{});
        print('AUD3 followRecall contextual=$contextual embeddedAndRanked=${api.inputs} hasTarget=${text.contains("船长")} lexical=${proof.originalCandidates.map((e)=>e["lexical"]).toList()}');
      }
    });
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
