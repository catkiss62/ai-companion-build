import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../lib/core/database/app_database.dart';
import '../lib/core/history/conversation_history_reader.dart';
import '../lib/core/memory/local_semantic_index.dart';
import '../lib/core/memory/original_policy.dart';
import '../lib/core/memory/original_recall.dart';
import '../lib/core/memory/recall_provider.dart';
import '../lib/core/memory/turn_recall_trace.dart';
import '../lib/core/models/chat_message.dart';
import '../lib/core/models/world_book_turn_context.dart';
import '../lib/features/system/memory_benchmark.dart';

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
  test('due date uses speaker day, not query day. uncertainty and cancellations abstain',(){
    final said=DateTime(2025,12,30,23,59);
    expect(MentionDate.due('快递后天到驿站',said),DateTime(2026,1,1));
    expect(MentionDate.due('1月2日去医院复诊',said),DateTime(2026,1,2));
    expect(MentionDate.due('下周一要去面试',said),DateTime(2026,1,5));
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
