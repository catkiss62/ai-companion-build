import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../lib/core/ai/deepseek_client.dart';
import '../lib/core/ai/first_channel_route.dart';
import '../lib/features/system/memory_exam_22_page.dart';
import '../lib/core/database/app_database.dart';
import '../lib/core/database/turn_context_source.dart';
import '../lib/core/models/chat_message.dart';
import '../lib/core/memory/local_semantic_index.dart';
import '../lib/features/system/memory_benchmark.dart';
import '../lib/features/system/memory_benchmark_page.dart';

class _Paths extends PathProviderPlatform {
  final String path;
  _Paths(this.path);
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _Exam extends MemoryExam22 {
  @override
  final AppDatabase settings;
  final List<String> sent;
  _Exam(this.settings,this.sent):super('dev','NAT',(_) {});
  @override
  DeepSeekClient createClient(Future<void> Function(DeepSeekUsageEvent) meter) {
    http.Client make() => MockClient((request) async {
      final body=jsonDecode(request.body);
      final messages=body['messages'] as List;
      final streaming=body['stream']==true;
      if (streaming) {
        expect(request.url.host,'api.minimax.cn');
        expect(request.headers['authorization'],'Bearer exam-plan-key');
        expect(body['model'],'DeepSeek-Flash');
        sent.add(jsonEncode(messages));
      }
      final item=jsonEncode({
        'choices':[{
          if(streaming) 'delta':{'content':'mock answer ${sent.length}'}
          else 'message':{'content':'{}'},
          'finish_reason':'stop',
        }],
        'usage':{'prompt_tokens':150,'completion_tokens':12,
          if(streaming) 'prompt_tokens_details':{'cached_tokens':100}
          else ...{'prompt_cache_hit_tokens':0,'prompt_cache_miss_tokens':150}},
      });
      return http.Response(streaming?'data: $item\n\ndata: [DONE]\n\n':item,200,
          headers:{'content-type':streaming?'text/event-stream':'application/json; charset=utf-8'});
    });
    return DeepSeekClient(client:make(),streamClientFactory:make,jsonClientFactory:make,onUsage:meter);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('peak rates and source counts are independent of the judge', () {
    expect(MemoryExam22.peakPrice(635457,31151,535808),closeTo(.46993832,1e-9));
    expect(MemoryExam22.peakPrice(1000000,0,1000000),closeTo(.04,1e-9));
    expect(MemoryExam22.sourceTurns(null,'M01'),isNull);
    final traced = MemoryExam22.sourceTurns([{'source_turn':[
      for(final id in ['M01-106-u','M01-106-a','M02-104-u','tail-104','live-104','q-104-0'])
        {'message_id':id},
    ]}],'M01');
    expect(traced,[106]);
  });

  testWidgets('item history uses coverage and verdict separately, newest first',(tester) async {
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:SingleChildScrollView(
      child:Exam22Results(natural:false,evidence:true,rows:[
        for(int i=1;i<=7;i++) {'pass':i!=7,if(i==7)...{'injected':1,'expected':2}},
      ])))));
    expect(find.text('第 7 题'),findsOneWidget);
    expect(find.text('1/2'),findsOneWidget);
    expect(find.byIcon(Icons.cancel_outlined),findsOneWidget);
    expect(find.text('第 1 题'),findsNothing);
    await tester.tap(find.byTooltip('较早记录'));
    await tester.pumpAndSettle();
    expect(find.text('第 1 题'),findsOneWidget);
  });

  testWidgets('original tests coexist',(tester) async {
    await tester.pumpWidget(const MaterialApp(home:Scaffold(body:MemoryBenchmarkPage())));
    await tester.pump();
    for(final text in ['原版聊天记忆评测 1.0','原版聊天记忆评测 2.2','小鲸鱼从零模拟']){
      expect(find.text(text),findsOneWidget);
    }
    await tester.pumpWidget(const SizedBox());
  });
  test('2.2 thread time survives resume, update, closure and expiration', () async {
    databaseFactory=databaseFactoryFfi;
    final db = await AppDatabase.simulation(
        databaseFactoryFfi, LocalSemanticIndex(enabled:false));
    addTearDown(db.closeForTesting);
    final day = DateTime.utc(2026, 9, 1);
    final later = day.add(const Duration(days: 2));
    int ms(DateTime at) => at.millisecondsSinceEpoch;
    db.setSimulationTime(day);
    final user = ChatMessage(id:'M01-1-u', role:'user', content:'明天问我', createdAt:day);
    await db.insertMessage(user);
    await db.upsertUnfinishedThread(id:'a', title:'首项', detail:'第一次', importance:0.4,
        sourceMessageId:user.id, evidenceSource:TurnContextSource(user,null));
    await db.upsertUnfinishedThread(id:'b', title:'次项', detail:'另一个', importance:0.4);
    final sql = await db.database;
    Future<Map<String,Object?>> read(String id) async =>
        (await sql.query('unfinished_threads', where:'id=?', whereArgs:[id])).single;
    expect((await read('a'))['created_at'], ms(day));
    await sql.update('unfinished_threads', {'created_at':ms(later), 'updated_at':ms(later)});
    expect(await db.repairExamThreadClock(), 1);
    expect(await db.repairExamThreadClock(), 0);
    expect((await read('a'))['updated_at'], ms(day));
    expect((await read('b'))['updated_at'], ms(later)); // no verified source
    db.setSimulationTime(later);
    await db.upsertUnfinishedThread(id:'a', title:'首项', detail:'更新', importance:0.4);
    expect((await read('a'))['created_at'], ms(day));
    expect((await read('a'))['updated_at'], ms(later));
    expect(await db.repairExamThreadClock(), 0);
    await db.resolveUnfinishedThreadById('a');
    expect((await read('a'))['resolved_at'], ms(later));
    expect(await db.retireStaleUnfinishedThreads(), isEmpty);
    final expiry = later.add(const Duration(days:14));
    db.setSimulationTime(expiry);
    expect(await db.retireStaleUnfinishedThreads(), hasLength(1));
    expect((await read('b'))['retired_at'], ms(expiry));
  });

  test('ordinary thread writes stay on device time and reject exam repair', () async {
    databaseFactory=databaseFactoryFfi;
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    expect(() => db.setSimulationTime(DateTime.utc(2000)), throwsStateError);
    await expectLater(db.repairExamThreadClock(), throwsStateError);
    final before = DateTime.now().millisecondsSinceEpoch;
    await db.upsertUnfinishedThread(id:'a', title:'读书', detail:'读完再说', importance:0.4);
    final stamp = (await (await db.database).query('unfinished_threads')).single['updated_at'];
    expect(stamp, inInclusiveRange(before, DateTime.now().millisecondsSinceEpoch));
  });

  test('live probes isolate tail, stop and resume, export and do not re-answer',() async {
    final temp=await Directory.systemTemp.createTemp('exam-22-');
    final old=PathProviderPlatform.instance;
    PathProviderPlatform.instance=_Paths(temp.path);
    databaseFactory=databaseFactoryFfi;
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only',
      'minimax_first_plan_v1':const FirstChannelPlan(enabled:true,apiKey:'exam-plan-key').encode()});
    final settings=await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:false));
    final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final sent=<String>[];
    final rows=[
      {'id':'one','cutoff':2,'persona':'M01','steps':2},
      {'id':'two','cutoff':2,'persona':'M01','steps':1},
    ];
    final history=[for(int i=1;i<=2;i++)
      {'turn':i,'time':'2026-09-01T12:00:0$i+08:00','user':'history $i','assistant':'okay $i'}];
    final judges=<String>[];
    var interrupt=true;
    messenger.setMockMethodCallHandler(OfficialMemoryExam.channel,(call) async {
      final d=jsonDecode(call.arguments as String);
      expect(call.method,'bench22');
      switch(d['op']){
        case 'plan':
          return jsonEncode({'items':rows,'revision':MemoryExam22.revision,
            'prices':{'in_per_mtok':1.296,'out_per_mtok':5.184},'config':{'run_cost_ceiling_cny':50}});
        case 'history':
          return jsonEncode({'rows':history.skip(d['start'] as int).toList()});
        case 'timeline':
          final first=d['id']=='one';
          return jsonEncode({'tail':[if(first)
            {'turn':3,'time':'2026-09-01T12:01:01+08:00','user':'TAIL-ONLY','assistant':'ok'}],
            'steps':[for(int i=0;i<(first?2:1);i++)
              {'time':'2026-09-01T12:02:0$i+08:00','user':'hello $i','visible':(first?3:2)+i}]});
        case 'judge':
          if(interrupt) { interrupt=false; throw StateError('simulated interruption'); }
          if((d['calls'] as List).isEmpty) {
            return jsonEncode({'call':{'prompt':'JUDGE-ONLY','tag':'judge','stamp':'abc','maxTokens':500}});
          }
          judges.add('${d["id"]}-${d["k"]}');
          return jsonEncode({'result':{'id':d['id'],'k':d['k'],'score':1}});
        case 'item_report':
          expect((d['judgments'] as List).length,d['id']=='one'?2:1);
          return jsonEncode({'id':d['id'],'score':1.0});
        case 'summary':
          return jsonEncode({'complete':d['results'].length==3});
        case 'release':return '{}';
        default:throw StateError('unexpected operation');
      }
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(OfficialMemoryExam.channel,null);
      PathProviderPlatform.instance=old;
      await settings.close();
      await temp.delete(recursive:true);
    });
    final exam=_Exam(settings,sent);
    // Pre-upgrade, stopped by the original ceiling. Today's price is separate.
    final root=Directory('${temp.path}/chat-exam-v22/${MemoryExam22.revision}/dev/NAT');
    await root.create(recursive:true);
    final path='${root.path}/journal.sqlite';
    final db=await databaseFactoryFfi.openDatabase(path,options:OpenDatabaseOptions(version:1));
    await db.execute('CREATE TABLE records(key TEXT PRIMARY KEY,value TEXT NOT NULL)');
    await db.insert('records',{'key':'state','value':jsonEncode('limit')});
    await db.execute('CREATE TABLE usage22(phase TEXT,lane TEXT,provider TEXT,model_hash TEXT,'
        'input INTEGER,output INTEGER,estimate REAL,memory INTEGER)');
    await db.insert('usage22',{'input':40000000,'output':0,'estimate':51.84,'phase':'ingest','memory':0});
    await db.close();
    final legacy=await exam.status();
    expect(legacy['state'],'paused');
    expect(legacy['usage']['peak_cny'],80);
    expect(legacy['usage']['unknown_cache'],1);
    await exam.run(turnBatch:1);
    final initial=await exam.status();
    expect(initial['state'],'paused',reason:initial.toString());
    expect(initial['turns'],1);
    expect(sent,isEmpty);
    await _Exam(settings,sent).run();
    final interrupted=await exam.status();
    expect(interrupted['answered'],2,reason:interrupted.toString());
    expect(interrupted['state'],'error');
    await _Exam(settings,sent).run();
    final end=await exam.status();
    expect(end['state'],'completed',reason:end.toString());
    expect(end['done'],2);
    expect(end['judged'],3);
    expect(end['usage']['unknown_cache'],1);
    expect(end['usage']['hits'],300);
    expect(end['items'],hasLength(2));
    expect(end['items'][0]['provider'],'minimax_plan');
    expect(end['items'][0]['score'],1);
    final reopened=await databaseFactoryFfi.openDatabase(path);
    await reopened.delete('records',where:'key LIKE ?',whereArgs:['item22:%']);
    await reopened.close();
    expect((await exam.status())['items'],end['items']);
    expect(sent,hasLength(3));
    expect(sent.first,contains('TAIL-ONLY'));
    expect(sent[1],contains('mock answer 1'));
    expect(sent.last,isNot(contains('TAIL-ONLY')));
    expect(sent.last,isNot(contains('mock answer')));
    expect(sent.join(),isNot(contains('JUDGE-ONLY')));
    expect(judges,['one-0','one-1','two-0']);
    expect(await OfficialMemoryExam('demo',(_){}).status(),isEmpty);
    expect(await MemoryExam22('sealed','NAT',(_){}).status(),isEmpty);
    final data=utf8.decode(gzip.decode(await (await exam.export()).readAsBytes()));
    expect(data,isNot(contains('test-only')));
    expect(data,isNot(contains('exam-plan-key')));
    final exported=jsonDecode(data);
    final calls = [for (final review in exported['review']) ...review['calls'] as List];
    expect(calls,hasLength(3));
    for (final record in [...calls, ...exported['answer'] as List]) {
      expect(record['model'],'DeepSeek-Flash');
      expect(record['provider'],'minimax_plan');
      expect(record['fallback'],isFalse);
    }
    final receipts=(exported['usage'] as List).cast<Map>();
    expect(receipts.first['cache_miss'],isNull);
    expect(receipts.first['estimate'],51.84);
    expect(receipts.first['peak_cny'],80);
    expect(receipts.firstWhere((r)=>r['phase']=='answer')['cache_miss'],50);
    final total=receipts.fold<double>(0,(sum,r)=>sum+(r['peak_cny'] as num).toDouble());
    expect(total,closeTo(end['usage']['peak_cny'] as double,1e-8));
    expect(exported['status']['items'],end['items']);
    expect(jsonDecode(data)['answer'],hasLength(3));
    expect(await settings.messageById('M01-1-u'),isNull);
    expect(OfficialMemoryExam.occupied,false);
  });
}
