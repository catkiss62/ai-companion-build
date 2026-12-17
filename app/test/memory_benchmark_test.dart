import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import '../lib/features/system/memory_benchmark_page.dart';
import '../lib/features/system/official_memory_exam_page.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import '../lib/core/ai/deepseek_client.dart';
import '../lib/core/ai/memory_extractor.dart';
import '../lib/core/desire/desire_engine.dart';
import '../lib/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../lib/core/database/app_database.dart';
import '../lib/core/memory/local_semantic_index.dart';
import '../lib/features/system/memory_benchmark.dart';

class _ExamPaths extends PathProviderPlatform {
  _ExamPaths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  testWidgets('2.2 is first and deleting a stopped simulation preserves both original exams', (tester) async {
    final temp = Directory.systemTemp.createTempSync('benchmark-controls-');
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _ExamPaths(temp.path);
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final requests = <String>[];
    messenger.setMockMethodCallHandler(OfficialMemoryExam.channel, (call) async {
      final data = jsonDecode(call.arguments as String);
      requests.add('${call.method}/${data["op"]}/${data["split"]}/${data["board"]}');
      return jsonEncode({
        'revision': MemoryExam22.revision,
        'items': [{'id':'probe', 'persona':'M01', 'cutoff':12, 'steps':1}],
      });
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      messenger.setMockMethodCallHandler(OfficialMemoryExam.channel, null);
      PathProviderPlatform.instance = previous;
      temp.deleteSync(recursive:true);
    });
    final file = File('${temp.path}/memory_benchmark_last.json')
      ..writeAsStringSync(jsonEncode({'state':'stopped','rows':[],'known_cny':0}));
    const page = MaterialApp(home: Scaffold(body: MemoryBenchmarkPage()));
    Future<void> waitForIO(bool Function() complete) async {
      for (var i=0; i<80 && !complete(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(complete(), isTrue);
    }
    await tester.pumpWidget(page);
    final stopped = find.text('小鲸鱼从零模拟 · 已停止');
    await waitForIO(() => stopped.evaluate().isNotEmpty);
    final newest = find.text('原版聊天记忆评测 2.2');
    expect(newest.hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(newest).dy,
        lessThan(tester.getTopLeft(find.text('原版聊天记忆评测 1.0')).dy));
    expect(find.text('开始四轮模拟'), findsOneWidget);
    await tester.tap(newest);
    await tester.pump();
    await waitForIO(() => find.text('开始本榜').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(requests, ['bench22/plan/dev/M01']);
    expect(find.text('写入 10 轮'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    final kept = [
      'chat-exam-v1/demo/journal.sqlite',
      'chat-exam-v22/${MemoryExam22.revision}/dev/M01/journal.sqlite',
      'memory_benchmark_export.json',
    ].map((name) => File('${temp.path}/$name')..createSync(recursive:true)..writeAsStringSync('keep')).toList();
    expect(tester.getCenter(find.text('删除')).dx, greaterThan(tester.getCenter(stopped).dx));
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(file.existsSync(), isTrue);
    expect(stopped, findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of:find.byType(AlertDialog),matching:find.text('删除')));
    await tester.pumpAndSettle();
    await waitForIO(() => stopped.evaluate().isEmpty);
    expect(file.existsSync(), isFalse);
    expect(find.text('导出本次测试报告'), findsNothing);
    expect(find.text('删除'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(page);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pumpAndSettle();
    expect(stopped, findsNothing);
    expect(newest, findsOneWidget);
    for (final saved in kept) {
      expect(saved.readAsStringSync(), 'keep');
    }
    expect(tester.takeException(), isNull);
  });
  test('original exam uses declared +08 wall clock and private resumable storage',() async {
    const page=OfficialMemoryExamPage();
    expect(page.key,isNull);
    expect(OfficialMemoryExam.wallClock('2026-01-07T19:10:01+08:00'),DateTime(2026,1,7,19,10,1));
    final dir=await Directory.systemTemp.createTemp('resume-exam-');
    try {
      final index=LocalSemanticIndex(enabled:false);
      final first=await AppDatabase.simulation(databaseFactoryFfi,index,directory:dir);
      await first.setSetting('fixed_exam_last_turn','5');
      await first.close();
      final reopened=await AppDatabase.simulation(databaseFactoryFfi,index,directory:dir);
      expect(await reopened.getSetting('fixed_exam_last_turn'),'5');
      final separate=await AppDatabase.simulation(databaseFactoryFfi,index);
      expect(await separate.getSetting('fixed_exam_last_turn'),isNull);
      await reopened.close();await separate.close();
    } finally {await dir.delete(recursive:true);}
  });
  test('page and exported report recover committed turns and grades without running models', () async {
    final temp = await Directory.systemTemp.createTemp('exam-checkpoints-');
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _ExamPaths(temp.path);
    databaseFactory = databaseFactoryFfi;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var summaries = 0;
    messenger.setMockMethodCallHandler(OfficialMemoryExam.channel, (call) async {
      expect(call.method, 'summary');
      final grades = jsonDecode(call.arguments as String)['judgments'] as List;
      expect(grades, [{'passed': true}]);
      summaries++;
      return jsonEncode({'scored': grades.length, 'passed': 1});
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(OfficialMemoryExam.channel, null);
      PathProviderPlatform.instance = previous;
      await temp.delete(recursive:true);
    });
    final exam = OfficialMemoryExam('formal', (_) {});
    expect(await exam.status(), isEmpty);
    final root = Directory('${temp.path}/chat-exam-v1/formal');
    for (final entry in {'first':5, 'second':1, 'question':99}.entries) {
      final home = await Directory('${root.path}/${entry.key}').create(recursive:true);
      final sim = await AppDatabase.simulation(databaseFactoryFfi, LocalSemanticIndex(enabled:false),directory:home);
      await sim.setSetting('fixed_exam_last_turn', entry.value.toString());
      await sim.close();
    }
    final journal = await databaseFactoryFfi.openDatabase('${root.path}/journal.sqlite',
        options:OpenDatabaseOptions(version:1,onCreate:(db,_) =>
          db.execute('CREATE TABLE records (key TEXT PRIMARY KEY, value TEXT NOT NULL)')));
    await exam.put(journal,'turns',3);
    await exam.put(journal,'cursor:first',{'person':'first','turn':4});
    await exam.put(journal,'summary',{'passed':0,'scored':0});
    await exam.put(journal,'judge:q',{'id':'q','judgment':{'passed':true}});
    await exam.put(journal,'answer:q',{'id':'q'});
    await journal.close();
    final state = await exam.status();
    expect(state['turns'],6);
    expect(state['summary'],{'scored':1,'passed':1});
    final file = await exam.export();
    final report = jsonDecode(utf8.decode(gzip.decode(await file.readAsBytes())));
    expect(report['suite'],'formal');
    expect(report['status'],state);
    expect(report['status']['judged'],report['reviews'].length);
    expect(report['status']['answered'],report['answers'].length);
    expect(summaries,2);
  });

  test('two open simulations do not share messages or settings; closed simulation fails closed', () async {
    final a = await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:false));
    final b = await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:false));
    try {
      await a.setSetting('isolation_marker','A');
      expect(await b.getSetting('isolation_marker'),isNull);
      await a.close();
      await expectLater(a.database,throwsStateError);
      expect(await b.getSetting('isolation_marker'),isNull);
    } finally {await a.close();await b.close();}
  });
  test('from-zero replay uses real source ownership and charges only its run recorder', () async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only'});
    final db = await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:false));
    final events = <Map<String,Object?>>[];
    final client = DeepSeekClient(runCostRecorder:(e) async { events.add(e); },
      client:MockClient((request) async => http.Response(jsonEncode({
        'choices':[{'message':{'content':'{}'},'finish_reason':'stop'}],
        'usage':{'prompt_tokens':15,'completion_tokens':2,'prompt_cache_hit_tokens':0,'prompt_cache_miss_tokens':15},
      }),200,headers:{'content-type':'application/json; charset=utf-8'})));
    try {
      final when = MemoryBenchmark.anchor;
      final u = ChatMessage(id:'u',role:'user',content:'我看到了第十集。',createdAt:when);
      final a = ChatMessage(id:'a',role:'assistant',content:'记下了。',createdAt:when.add(const Duration(seconds:1)));
      await db.insertMessage(u);
      await db.insertMessage(a);
      await MemoryExtractor(db:db,client:client,desireEngine:DesireEngine(db)).extractSimulationTurn(u,a);
      expect(events.where((e)=>e['lane']=='memory_extraction' && e['usage'] is Map),isNotEmpty);
      expect(await db.getSetting('last_memory_error'),'');
      expect(await (await db.database).query('post_turn_jobs'),isEmpty);
      final ordered=MemoryExtractor(db:db,client:client,desireEngine:DesireEngine(db));
      await ordered.ingestExamTurn(u,a);
      final calls=events.length;
      await ordered.ingestExamTurn(u,a);
      expect(events,hasLength(calls));
      expect((await (await db.database).query('post_turn_jobs')).single['status'],'done');
    } finally { client.close(); await db.close(); }
  });
}
