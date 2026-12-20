import 'package:ai_companion_localfirst/core/agent/work_quiz.dart';
import 'package:ai_companion_localfirst/core/agent/research_commission.dart';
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


  test('AUD5 work classification',(){
    for(final goal in ['只看第一题，不作答','先打开这个网页，不要点击，只看题','先别做测试，给我看看题目','我自己来，你别替我作答','这个测试我自己填','只答前两题','只答第2题','先答三题，改成只答一道','不用答完，只做两题','把这份问卷全部做完','不要截图，做完后告诉我','截图就不用了，直接答题','过程不用截图，只要结果截图','先只看题，后来改成你自己答完','不要联网，只看这个文件','不联网完成','只用附件','两份都只读，不准联网','第一项只根据附件概括。第二项联网查开源项目']){
      final q = WorkQuiz.requested('https://example.org/quiz $goal');
      final policy=WorkQuiz.photoPolicy(goal);
      print('AUD5 work route=$goal page=${q!=null} forUser=${WorkQuiz.forUser(goal)} count=${WorkQuiz.answerLimit(goal)} snaps=${policy.process}/${policy.result} offline=${ResearchCommission.offline(goal)} split=${ResearchCommission.sourceTasks(goal).length}');
    }
  });
  for (final mode in ['plain','missing','ringMissing','mixed','askThenKeep','askThenOmit','askThenRespect','cancel']){
    test('AUD5 work order $mode',()async{
      final db=await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'fixture'});
      final config=SecureConfig.forTesting(const FlutterSecureStorage());
      final dir=await Directory.systemTemp.createTemp();
      addTearDown(()=>dir.delete(recursive:true));
      final workspace=CommissionWorkspace(directory:dir);
      final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var played=0,requests=0;
      messenger.setMockMethodCallHandler(CommissionWorkspace.channel,(call)async{
        if(call.method=='previewCompanionNotificationSound'){played++;return {'played':true};}
        return null;
      });
      addTearDown(()=>messenger.setMockMethodCallHandler(CommissionWorkspace.channel,null));
      final ask=mode.startsWith('ask');
      final goal=ask?'把这份资料整理完后响铃':
        mode=='mixed'?'第一项只根据附件概括。第二项联网查开源项目':
        mode=='plain'||mode=='cancel'?'简单说说雨后的天空':
        mode=='ringMissing'?'查 Acme/One 仓库最新情况，整理完后响铃':'查 Acme/One 仓库最新情况';
      var token=GenerationCancellationToken();
      var latestSeen=false;
      final client=DeepSeekClient(streamClientFactory:()=>MockClient((request)async{
        requests++;
        final body=jsonDecode(request.body) as Map;
        final history=jsonEncode(body['messages']);
        latestSeen=latestSeen||history.contains('这次不要响铃');
        final revise=history.contains('合成一份当前执行指令');
        final delta=<String,dynamic>{'content':revise?(mode=='askThenRespect'?'只整理这份资料，不用响铃':goal):'整理结果'};
        if(ask&&requests==1){
          delta.remove('content');
          delta['tool_calls']=[{'index':0,'id':'ask','type':'function','function':{
           'name':WorkQuestion.name,'arguments':jsonEncode({'question':'选哪个主题？','options':['春天','秋天']})}}];
        }
        if(mode=='cancel'&&requests==1)token.cancel();
        final packet={'choices':[{'delta':delta,'finish_reason':delta.containsKey('tool_calls')?'tool_calls':'stop'}]};
        return http.Response.bytes(utf8.encode('data: ${jsonEncode(packet)}\n\ndata: [DONE]\n\n'),200);
      }));
      addTearDown(client.close);
      String? file;
      Future<String> run(String text) => CommissionSession.run(workspace:workspace,goal:text,
        client:client,config:config,db:db,cancel:token,previousTask:file,progress:(_){},onRecordCreated:(name)=>file=name);
      String err='';
      try{
        await run(goal);
        if(ask){
          token=GenerationCancellationToken();
          await run(mode=='askThenKeep'?'春天':'春天，这次不要响铃');
        }
      } catch(e){err=e.runtimeType.toString();}
      final records=file==null?<Map>[]:await workspace.conversation(file!);
      final last=records.isEmpty?<String,dynamic>{}:records.last;
      print('AUD5 work session=$mode err=$err requests=$requests reads=${last["live_readmes"]} end=${last["researchEnd"]} status=${last["state"]} played=$played latest=$latestSeen merged=${last["orderGoal"]} answer=${last["answer"].toString().replaceAll("\n","/")}');
    });
  }
  for(final mode in ['limit','reduced','onlySee','stop','early','full','handoff','point','text','stale','replay','changedChoice','link']){
    test('AUD5 work quiz $mode',() async {
      final dir=await Directory.systemTemp.createTemp();
      addTearDown(()=>dir.delete(recursive:true));
      final workspace=CommissionWorkspace(directory:dir);
      const id='269254ed-86bc-4613-bffa-142a78ea5755';
      final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var actions=0, scans=0, asks=0, closed=0;
      final controls=<String>[];
      final history=<Map>[];
      final goal=switch(mode){
        'limit'=>'只答一道题',
        'reduced'=>'先答两道，改成只答一道',
        'onlySee'=>'只看题目，不作答',
        'stop'=>'先别做测试，先给我看看题目',
        'early'=>'帮我做一下这个测试',
        'full'=>'帮我答完这个测试',
        'handoff'=>'我自己答题',
        'link'=>'只答一道题',
        _=>'答题',
      };
      String state()=>jsonEncode({'key':mode=='stale'&&actions==1?'changed':'q$actions',
         'page':'/quiz','position':'第${actions+1}题','question':'题目${actions+1}',
         if(actions>=2)'title':'蓝鲸',
         'controls':[
           {'kind':mode=='point'?'canvas':mode=='link'&&actions==0?'link':'button',
             'name':mode=='link'&&actions==0?'跳到规则页':'选项一'},
           if(mode=='text'){'kind':'canvas','name':'图像'},
         ]});
      messenger.setMockMethodCallHandler(CommissionWorkspace.channel,(call)async{
        if(call.method=='workPageOpen'){actions=0;return state();}
        if(call.method=='workPageRead')return state();
        if(call.method=='workPageAct'){
          final arg=call.arguments as Map;
          controls.add(arg['point']!=null?'point':'id${arg["control"]}');
          actions++;
          return mode=='stale'&&actions==1?'changed':'ok';
        }
        if(call.method=='workPageFrame')return 'AA==';
        if(call.method=='workQuizClose'){closed++;return null;}
        return null;
      });
      addTearDown(()=>messenger.setMockMethodCallHandler(CommissionWorkspace.channel,null));
      Future<Map<String,Object?>> run()=>WorkQuiz.run(uri:Uri.parse('https://example.org/quiz'),order:id,id:id,goal:'$goal，不要截图',
         workspace:workspace,cancel:GenerationCancellationToken(),answers:history,save:()async{},
         ask:(_)async{
           asks++;
           if((mode=='early'||mode=='full')&&asks==1)return '{"finish":"已完成测试"}';
           if(mode=='point')return '{"point":[0.5,0.25]}';
           if(mode=='replay'&&asks==2||mode=='changedChoice'&&asks==2)return '{"stop":"暂时停止"}';
           return '{"id":0}';
         },vision:(_)async{scans++;throw StateError('fixture');},progress:(_){});
      final result=await run();
      var end=result;
      if(mode=='replay'||mode=='changedChoice'){
        if(mode=='changedChoice'&&history.isNotEmpty)history.first['before']='different';
        end=await run();
      }
      print('AUD5 work quiz=$mode acts=$controls scans=$scans closed=$closed ask=$asks count=${end["questions"]} answered=${end["answers"]} display=${end["display"]} error=${end["error"]} first=${result["display"]}');
    });
  }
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
