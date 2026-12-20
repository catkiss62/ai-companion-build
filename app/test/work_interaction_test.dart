import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/agent/commission_session.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/work_interaction.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('only final quiz receipts can be remembered; repeated saves are atomic', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final result = {'title':'24岁','url':'https://example.org/age','display':'已取得网页结果'};
    final row = {'id':'turn','orderId':'order','quizResult':result};
    final memory = WorkQuizMemory.fromTurn(row)!;
    expect(await memory.saved(db),isFalse);
    expect(WorkQuizMemory.fromTurn({...row,'quizResult':{...result,'forUser':true}}),isNull);
    expect(WorkQuizMemory.fromTurn({...row,'quizResult':{...result,'display':'已按要求作答 2 题'}}),isNull);
    await Future.wait([memory.save(db), memory.save(db)]);
    final restored = WorkQuizMemory.fromTurn({...row,'id':'next'})!;
    expect(await restored.saved(db),isTrue);
    final entries = await (await db.database).query('memory_items',where:'source = ?',whereArgs:['work_quiz']);
    expect(entries.single['content'],contains('网站给我的结果是「24岁」'));
  });

  for (final select in [true,false]) {
    test('one order survives ${select ? "a persisted question" : "a revised target"}',() async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'fixture'});
      final config = SecureConfig.forTesting(const FlutterSecureStorage());
      final directory = await Directory.systemTemp.createTemp();
      addTearDown(() => directory.delete(recursive:true));
      final workspace = CommissionWorkspace(directory:directory);
      var ask = select;
      var interruptRevision = false;
      final calls = <String>[];
      final client = DeepSeekClient(streamClientFactory:()=>MockClient((request) async {
        final payload = jsonDecode(request.body) as Map;
        calls.add(jsonEncode(payload['messages']));
        final delta = <String,dynamic>{'content':'CCC'};
        if (ask) {
          ask = false;
          delta.remove('content');
          delta['tool_calls'] = [{'index':0,'id':'ask','type':'function','function':{
            'name':WorkQuestion.name,'arguments':jsonEncode({'question':'改哪一处？','options':['标题','正文']})}}];
        }
        final finish = interruptRevision ? 'length' : delta.containsKey('tool_calls') ? 'tool_calls' : 'stop';
        interruptRevision = false;
        final frame = {'choices':[{'delta':delta,'finish_reason':finish}]};
        return http.Response.bytes(utf8.encode('data: ${jsonEncode(frame)}\n\ndata: [DONE]\n\n'),200);
      }));
      addTearDown(client.close);
      Future<String> run(String goal,{String? file,String? revised,String? turn}) => CommissionSession.run(
          workspace:workspace,goal:goal,client:client,config:config,db:db,cancel:GenerationCancellationToken(),
          previousTask:file,revisedFrom:revised,revisedTurnId:turn,progress:(_){});
      const original = '把 AAA 改成 BBB';
      await run(original);
      final file = (await workspace.list()).single;
      final first = (await workspace.conversation(file)).single;
      if(select) {
        expect(first['state'],'waiting_for_user');
        expect(WorkQuestion.parse(first['question'])!.options,['标题','正文']);
      }
      if (!select) {
        interruptRevision = true;
        await expectLater(run('还是改成 CCC',file:file,revised:original,turn:first['id'] as String), throwsStateError);
        final paused = (await workspace.conversation(file)).last;
        expect(paused['state'],'interrupted');
        expect(paused['revisionText'],'还是改成 CCC');
      }
      final answer = await run(select?'正文':'继续任务',file:file);
      expect(answer,'CCC');
      final rows = await workspace.conversation(file);
      expect(rows.length,select ? 2 : 3);
      expect(rows.last.containsKey('revisionText'),isFalse);
      expect(rows.last['orderId'],first['orderId']);
      expect(rows.last['state'],'completed');
      expect(calls.any((s)=>s.contains(original) && s.contains(select?'正文':'还是改成 CCC')),isTrue);
    });
  }
}
