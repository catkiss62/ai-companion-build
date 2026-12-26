import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/commission_session.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/work_history_lookup.dart';
import 'package:ai_companion_localfirst/core/agent/work_quiz.dart';
import 'package:ai_companion_localfirst/core/agent/workspace_archive.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override Future<String?> getApplicationDocumentsPath() async => root;
  @override Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const id = '00000000-0000-0000-0000-000000000001';
  late Directory root;
  late CommissionWorkspace workspace;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('r17-');
    final old = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    addTearDown(() async {
      messenger.setMockMethodCallHandler(CommissionWorkspace.channel, null);
      PathProviderPlatform.instance = old;
      await root.delete(recursive: true);
    });
    workspace = await CommissionWorkspace.open();
  });

  test('18-6 distinguish one numbered question, an inclusive limit, and corrections', () {
    expect(WorkQuiz.answerLimit('只答第十二题'), 1);
    expect(WorkQuiz.answerLimit('请答到第十二题'), 12);
    expect(WorkQuiz.answerLimit('先做两题，改成五题'), 5);
    expect(WorkQuiz.answerLimit('做两题，改为只答第 4 题'), 1);
    expect(WorkQuiz.answerLimit('答七题，算了，不用答'), 0);
    expect(WorkQuiz.reusable({'questions':0}, '做一下这个测试'), isFalse);
    expect(WorkQuiz.reusable({'questions':1, 'answers':[{'position':'第1题'}]}, '只答第二题'), isFalse);
  });

  final clicks = <Map>[];
  Future<Map> quiz(String goal, List<Map> states, List<Map> decisions, {
    List<String> frames = const ['same'], String? observation = '画面中有一个选项',
    List<Map>? saved,
  }) async {
    clicks.clear();
    var capture = 0, index = 0;
    messenger.setMockMethodCallHandler(CommissionWorkspace.channel,(call) async {
      switch (call.method) {
        case 'workPageOpen':
        case 'workPageRead':
          return jsonEncode(states[clicks.length.clamp(0, states.length - 1).toInt()]);
        case 'workPageFrame':
          return base64Encode(utf8.encode(frames[(capture++).clamp(0, frames.length-1).toInt()]));
        case 'workPageAct':
          clicks.add(call.arguments as Map);
          return 'ok';
        case 'workQuizClose':
          return null;
        default:
          throw StateError(call.method);
      }
    });
    return WorkQuiz.run(
      uri: Uri.parse('https://example.org/quiz'), order:id, id:id, goal:'$goal，不要截图',
      workspace:workspace, cancel:GenerationCancellationToken(), answers:saved ?? [],
      save:() async {}, progress:(_) {},
      ask:(_) async => jsonEncode(decisions[(index++).clamp(0,decisions.length-1).toInt()]),
      vision:(_) async => observation ?? (throw StateError('识图失败')),
    );
  }

  const first = {'key':'a','page':'/quiz','question':'选一项','position':'第 1 / 5 题',
    'controls':[{'kind':'button','name':'图片选项'}]};
  const second = {'key':'b','page':'/quiz','question':'选一种','position':'第 2 / 5 题',
    'controls':[{'kind':'button','name':'文字'}]};
  const point = {'point':[0.2, 0.3]};
  const button = {'id':0};
  test('02-2 failed or blank vision never authorizes a point, text controls still work', () async {
    for (final observation in [null, '']) {
      final result = await quiz('答一道题', [first,second], [point,button], observation:observation);
      expect(clicks.single['control'],0);
      expect(clicks.single.containsKey('point'),isFalse);
      expect(result['questions'],1);
    }
  });
  test('02-2 bind a point to the same pixels, including on resume', () async {
    final changed = await quiz('答一道题',[first,second],[point],frames:['a','b']);
    expect(changed['error'],contains('变化'));
    expect(clicks,isEmpty);
    final saved = <Map>[];
    final live = await quiz('答一道题',[first,second],[point],saved:saved);
    expect(live['questions'],1);
    expect(clicks.single['observedKey'],'a');
    expect(clicks.single['observedPage'],'/quiz');
    expect(saved.single['frame'],hasLength(64));
    final stale = await quiz('答一道题',[first,second],[point],frames:['b'],saved:saved);
    expect(stale['error'],contains('核实'));
    expect(clicks,isEmpty);
    saved.single.remove('frame');
    final legacy = await quiz('答一道题',[first,second],[point],saved:saved);
    expect(legacy['error'],contains('旧坐标'));
    expect(clicks,isEmpty);
  });
  test('18-6/7 only the requested question counts, a rules link never does', () async {
    final wrong = await quiz('只答第二题',[first,second],[button]);
    expect(wrong['error'],contains('指定'));
    expect(clicks,isEmpty);
    final navigation = {...first, 'controls':[{'kind':'link','name':'查看规则'}]};
    final receipt = await quiz('先答两题，改成只答第二题',
        [navigation, second, {'key':'done','title':'结果'}], [button]);
    expect(clicks,hasLength(2));
    expect(receipt['questions'],1);
    expect((receipt['answers'] as List).single['question'],'选一种');
  });
  test('18-11 zero answers cannot complete a quiz, inspection remains allowed', () async {
    const early = {'finish':'已完成','maxAnswers':0};
    final result = await quiz('你做一下这个测试',[second],[early]);
    expect(result['error'],isNotNull);
    expect(result['questions'],0);
    expect(clicks,isEmpty);
    final read = await quiz('看看题目的形式',[second],[{'finish':'看到题型了'}]);
    expect(read['summary'],'看到题型了');
    expect(clicks,isEmpty);
  });

  test('18-8 colliding reports retain both versions and imported links, repeated import is stable', () async {
    const name = '报告-旅行.md', copy = '报告-旅行-2.md', thread = '会话-$id.json';
    final incoming = CommissionWorkspace(directory:await Directory('${root.path}/source').create());
    await incoming.mergeTurns(thread,[{
      'id':id,'threadId':id,'goal':'读$name','state':'completed',
      'receipts':[{'saved':name}],
      'evidence':[{'reportTarget':name,'saved':name,'reportDigest':'old'}],
    }]);
    await incoming.write(name,'导入内容');
    await workspace.write(name,'本机内容');
    messenger.setMockMethodCallHandler(CommissionWorkspace.channel,(call) async {
      final archive = File('${root.path}/fixture.zip');
      if (call.method == 'saveCollectedStickerZip') {
        await File(call.arguments['sourcePath'] as String).copy(archive.path);
        return {'verified':true};
      }
      if (call.method == 'openPlainBackup') return {'filePath':archive.path};
      throw StateError(call.method);
    });
    for (var i=0;i<2;i++) {
      expect(await WorkspaceArchive.export(incoming),isTrue);
      await WorkspaceArchive.import(workspace);
      expect(await workspace.read(name),'本机内容');
      expect(await workspace.read(copy),'导入内容');
      expect(await workspace.list(),unorderedEquals([name,copy,thread]));
      final turn = (await workspace.conversation(thread)).single;
      expect(turn['goal'],'读$name');
      expect((turn['receipts'] as List).single['saved'],copy);
      expect((turn['evidence'] as List).single,{'reportTarget':copy,'saved':copy,'reportDigest':'old'});
    }
  });

  test('18-9/10 read a named report directly, resume a long paragraph only in the original version', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    const name = '报告-旅行.md', query = '读工作区的旅行报告第十二段';
    await workspace.mergeTurns('会话-$id.json',[{'id':id,'threadId':id,'goal':'无关内容'}]);
    final contents = [...List.filled(11,'开头'), '${'a'*4499}🐳末尾'].join('\n\n');
    await workspace.write(name, contents);
    final reads = <String>[];
    Future<String> read([String? offset]) => IOOverrides.runZoned(() async {
      final r = await WorkHistoryLookup.run(db,query,'turn',{if(offset != null)'offset':offset});
      return r.promptData;
    },createFile:(path) {
      if (path.endsWith('.json') || path.endsWith('.md')) reads.add(path);
      return Zone.root.run(()=>File(path));
    });
    final start = await read();
    expect(start,contains('"paragraph":12'));
    expect(start,contains('"next_offset":4499'));
    expect(start,isNot(contains('开头')));
    expect(reads.single,endsWith(name));
    final next = await read('4499');
    expect(next,contains('🐳末尾'));
    expect(next,isNot(contains('next_offset')));
    await read();
    await workspace.write(name,contents.replaceAll('末尾','已改版'));
    final changed = await read('4499');
    expect(changed,isNot(contains('已改版')));
    expect(changed,isNot(contains('末尾')));
    expect(reads.where((n)=>n.endsWith('.json')),isEmpty);
  });

  for (final missing in [true,false]) {
    test('18-4 single order completion controls the stored status and chime, missing=$missing', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'fixture'});
      final config = SecureConfig.forTesting(const FlutterSecureStorage());
      var chimes = 0;
      messenger.setMockMethodCallHandler(CommissionWorkspace.channel,(call) async {
        if (call.method != 'previewCompanionNotificationSound') throw MissingPluginException();
        chimes++;
        return {'played':true};
      });
      final client = DeepSeekClient(streamClientFactory:()=>MockClient((_) async {
        const frame = {'choices':[{'delta':{'content':'已整理。'},'finish_reason':'stop'}]};
        return http.Response.bytes(utf8.encode('data: ${jsonEncode(frame)}\n\ndata: [DONE]\n\n'),200);
      }));
      addTearDown(client.close);
      final answer = await CommissionSession.run(
        workspace:workspace, db:db, config:config, client:client,
        goal:missing ? '联网读取 https://github.com/octocat/hello-world 的最新 README，整理完后响铃' : '写一句话，整理完后响铃',
        cancel:GenerationCancellationToken(),progress:(_) {},
      );
      final turn = (await workspace.conversation((await workspace.list()).single)).single;
      expect(turn['state'],missing ? 'interrupted' : 'completed');
      expect(answer.contains('尚未完成'),missing);
      expect(chimes,missing ? 0 : 1);
    });
  }
}
