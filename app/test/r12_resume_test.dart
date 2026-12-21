import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../lib/core/ai/deepseek_client.dart';
import '../lib/core/database/app_database.dart';
import '../lib/core/memory/local_semantic_index.dart';
import '../lib/features/system/memory_benchmark.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _Exam extends MemoryExam22 {
  _Exam(this.settings, this.calls, this.prompts, void Function(String) progress)
      : super('dev','NAT',progress,useQwen:false);
  @override
  final AppDatabase settings;
  final List<String> calls;
  final List<String> prompts;

  @override
  DeepSeekClient createClient(Future<void> Function(DeepSeekUsageEvent) meter) {
    http.Client mock() => MockClient((request) async {
      final body = jsonDecode(request.body);
      final stream = body['stream']==true;
      if (stream) prompts.add(jsonEncode(body['messages']));
      final data = jsonEncode({
        'choices':[{
          if (stream) 'delta':{'content':'reply ${prompts.length}'}
          else 'message':{'content':'{}'},
          'finish_reason':'stop',
        }],
        'usage':{'prompt_tokens':150,'completion_tokens':12},
      });
      return http.Response(stream ? 'data: $data\n\ndata: [DONE]\n\n' : data,200,
          headers:{'content-type':stream ? 'text/event-stream' : 'application/json; charset=utf-8'});
    });
    return DeepSeekClient(client:mock(),streamClientFactory:mock,jsonClientFactory:mock,
        onUsage:(event) async {
          calls.add(event.lane);
          await meter(event);
        });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  for (final scenario in ['continue','resume','wrong-scope','wrong-input']) {
    test('R12 2.2 $scenario keeps paid scope isolated and counts actual extractions',() async {
      final temp = await Directory.systemTemp.createTemp('exam-r12-');
      final paths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(temp.path);
      databaseFactory = databaseFactoryFfi;
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-only'});
      final settings = await AppDatabase.simulation(databaseFactoryFfi,LocalSemanticIndex(enabled:false));
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() async {
        messenger.setMockMethodCallHandler(OfficialMemoryExam.channel,null);
        PathProviderPlatform.instance = paths;
        await settings.close();
        await temp.delete(recursive:true);
      });
      messenger.setMockMethodCallHandler(OfficialMemoryExam.channel,(call) async {
        final d = jsonDecode(call.arguments as String);
        switch (d['op']) {
          case 'plan':
            return jsonEncode({'items':[{'id':'one','persona':'M01','cutoff':2,'steps':2}],
              'revision':MemoryExam22.revision,'prices':{'in_per_mtok':1.296,'out_per_mtok':5.184}});
          case 'history':
            return jsonEncode({'rows':[for(int n=1;n<=2;n++)
              {'turn':n,'time':'2026-09-01T12:00:0$n+08:00','user':'history $n','assistant':'ok $n'}]});
          case 'timeline':
            return jsonEncode({'tail':[
              {'turn':3,'time':'2026-09-01T12:01:01+08:00','user':'TAIL-ONLY','assistant':'ok'}],
              'steps':[for(int n=0;n<2;n++)
                {'time':'2026-09-01T12:02:0$n+08:00','user':'hello $n','visible':3+n}]});
          case 'judge':
            if ((d['calls'] as List).isEmpty) {
              return jsonEncode({'call':{'prompt':'judge','tag':'judge','stamp':'abc','maxTokens':500}});
            }
            return jsonEncode({'result':{'id':d['id'],'k':d['k'],'score':1}});
          case 'item_report':return jsonEncode({'id':d['id'],'score':1.0});
          case 'summary':return jsonEncode({'complete':d['results'].length==2});
          case 'release':return '{}';
          default:throw StateError('Unexpected operation');
        }
      });
      final root = '${temp.path}/chat-exam-v22/${MemoryExam22.revision}/original-v1/local/dev/NAT';
      final scratch = Directory('$root/question');
      final calls = <String>[], prompts = <String>[];
      int count(String lane) => calls.where((e)=>e==lane).length;
      late final _Exam exam;
      exam = _Exam(settings,calls,prompts,(stage) {
        if (scenario!='continue' && stage.contains('作答 2 / 2')) exam.stop();
      });
      await exam.run();
      if (scenario!='continue') {
        final paused = await exam.status();
        expect(paused['state'],'paused',reason:paused.toString());
        expect(paused['answered'],1);
        expect(count('memory_extraction'),4);
        expect(await scratch.exists(),isTrue);
        expect(await MemoryExam22('dev','NAT',(_){},useQwen:true).status(),isEmpty);
        expect(await MemoryExam22('dev','NAT',(_){}).status(),isEmpty);
        if (scenario.startsWith('wrong-')) {
          final db = await databaseFactoryFfi.openDatabase('${scratch.path}/simulation.sqlite');
          try {
            if (scenario=='wrong-scope') {
              expect(await db.update('settings',{'value':'another run'},
                  where:"key='bench22_question_v1'"),1);
            } else {
              expect(await db.update('messages',{'content':'stale draft'},
                  where:"id='live-4-a'"),1);
            }
          } finally { await db.close(); }
        }
        await _Exam(settings,calls,prompts,(_){}).run();
      }
      final end = await exam.status();
      expect(end['state'],'completed',reason:end.toString());
      expect(end['done'],1);
      expect(end['turns'],2);
      expect(end['answered'],2);
      expect(end['judged'],2);
      expect(count('memory_extraction'),scenario.startsWith('wrong-') ? 6 : 4);
      expect(count('memory_benchmark_judge'),2);
      expect(prompts,hasLength(2));
      expect(prompts.last,contains('reply 1'));
      expect(prompts.last,isNot(contains('stale draft')));
      expect(end['usage']['n'],calls.length);
      expect(await scratch.exists(),isFalse);
      final base = await databaseFactoryFfi.openDatabase('$root/M01/simulation.sqlite');
      try {
        expect(await base.query('messages',where:"id GLOB 'live-*' OR id GLOB 'tail-*'"),isEmpty);
      } finally { await base.close(); }
      expect(await settings.messageById('tail-3-u'),isNull);
      final reset = _Exam(settings,calls,prompts,(_){});
      await reset.run(fresh:true,turnBatch:0);
      final empty = await reset.status();
      expect(empty['run_id'],isNot(end['run_id']));
      expect([empty['turns'],empty['answered'],empty['done']],[0,0,0]);
    });
  }
}
