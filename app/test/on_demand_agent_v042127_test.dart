import 'dart:convert';
import 'dart:io';
import 'package:ai_companion_localfirst/core/agent/on_demand_agent_entry.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/agent/turn_task_intent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/durable_generation_runner.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/ai/prompt_cache_layout.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
class _Paths extends PathProviderPlatform {
  _Paths(this.path);final String path;
  @override Future<String?> getApplicationSupportPath()async=>path;
  @override Future<String?> getTemporaryPath()async=>path;
}
http.Response _reply(Map<String,Object?> delta,{String finish='stop'}) => http.Response.bytes(
  utf8.encode('data: ${jsonEncode({'choices':[{'delta':delta,'finish_reason':finish}]})}\n\ndata: [DONE]\n\n'),200,
  headers:{'content-type':'text/event-stream; charset=utf-8'});
Map<String,Object?> _call(String name,Map<String,Object?> args)=>{'tool_calls':[{
  'index':0,'id':'call-$name','type':'function','function':{'name':name,'arguments':jsonEncode(args)}}]};
void main(){
  TestWidgetsFlutterBinding.ensureInitialized();sqfliteFfiInit();
  test('variable tool notices follow the actual active books and never cross a user turn', () {
    const fixed = [
      {'role':'system','content':'identity'},
      {'role':'system','content':'layers'},
      {'role':'system','content':'behavior book'},
      {'role':'system','content':'active world book'},
    ];
    const rest = [
      {'role':'system','content':'current recall'},
      {'role':'user','content':'上次那个呢？'},
    ];
    final build = PromptBuildResult(messages:const [...fixed, ...rest],
        stablePrefixLength:fixed.length, worldBookContext:const WorldBookTurnContext());
    for (final text in ['tool available','tool deferred']) {
      final notices = [{'role':'system','content':text},
        {'role':'system','content':'receipt: $text'}];
      final sent = build.withTurnNotices(notices);
      expect(sent, [...fixed,...notices,...rest]);
      expect(build.islandAnswerWith(notices),sent);
      expect(jsonEncode(sent.take(fixed.length).toList()), jsonEncode(fixed));
    }
    expect(build.withTurnNotices(const []),same(build.messages));
    expect(build.messages,[...fixed,...rest]);
    const incomplete = PromptBuildResult(messages:rest,stablePrefixLength:2,
        worldBookContext:WorldBookTurnContext());
    const fresh = {'role':'system','content':'new notice'};
    expect(incomplete.withTurnNotices([fresh]), [fresh,...rest]);
  });

  test('tool order is local and never restores a revoked schema or stale permissions', () {
    Map<String,Object?> tool(String name, int revision) => {
      'type':'function','function':{'name':name,'description':'v$revision',
        'parameters':{'enum':['second','first']}},
    };
    final a=tool('read',1), b=tool('lookup',1), c=tool('write',1);
    final fresh=tool('read',2);
    final order=PlanningToolOrder();
    expect(order.arrange([a,b]), [a,b]);
    expect(order.arrange([c,b,a]), [a,b,c]);
    final narrowed = order.arrange([b,fresh]);
    expect(narrowed,[fresh,b]);
    expect(narrowed.first,same(fresh));
    expect(PlanningToolOrder().arrange([b,a]),[b,a]);
    expect(order.arrange([]),isEmpty);
    expect(order.arrange([b,a]),[b,a]);
    final ambiguous=[a,a,b];
    expect(order.arrange(ambiguous),same(ambiguous));
  });
  test('optional entry validates the request and never exposes write or capture permissions',(){
    final request=OnDemandAgentEntry.parse([DeepSeekToolCall(id:'r',name:'agent_request',
      arguments:jsonEncode({'goal':'查一下实际能力','families':['system','game','device']}))])!;
    final ids=request.toolIds(cedarConfigured:true);
    expect(ids,contains('cedar_toy.list_games'));expect(ids,contains('device_context.read'));
    expect(ids,contains('system_self.read'));expect(ids,isNot(contains('cedar_toy.play')));
    expect(ids,containsAll(['album.search','album.inspect','qq_history.read']));
    expect(ids,isNot(contains('screen_observation.inspect')));
    expect(request.definitions(ids),isNotEmpty);
    final blind = const OnDemandAgentEntry('问题',{'web'}).toolIds(cedarBlindPlay:true);
    expect(blind, isNot(contains('public_web.search')));
    expect(blind, isNot(contains('public_web.read')));
    expect(blind, contains('album.inspect'));
    expect(OnDemandAgentEntry.parse([const DeepSeekToolCall(id:'r',name:'agent_request',
      arguments:'{"goal":"","families":["system"]}')]),isNull);
  });
  for(final route in ['first','second','plan']){
    final second = route == 'second';
    for(final action in ['direct','choose','switch_family','cancel',
      if(route=='first') ...['probe_dual','probe_separate','probe_normal','probe_no','probe_change','probe_back','probe_duplicate','probe_wrong_success'],
      if(second) ...['probe_no','probe_wrong_success']]){
      final checking=action.startsWith('probe_');
      test('real $route channel $action chooses the optional entry without per-turn planning',()async{
        final files=await Directory.systemTemp.createTemp('optional-agent-');
        final previous=PathProviderPlatform.instance;PathProviderPlatform.instance=_Paths(files.path);
        final db=await AppDatabase.createForTesting(databaseFactoryFfi);
        const channel=MethodChannel('ai_companion/system');
        final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel,(_)async=>null);
        FlutterSecureStorage.setMockInitialValues({'deepseek_api_key':'test-first',
          'chat_api_provider':second?'aiwangyou_gemini':'deepseek',
          'aiwangyou_gemini_api_key':'test-second',
          'aiwangyou_final_reply_endpoint':'https://relay.invalid/v1/chat/completions',
          'aiwangyou_final_reply_model':'second-custom'});
        final token=GenerationCancellationToken();var finals=0;var plans=0;
        final secure=SecureConfig.forTesting(const FlutterSecureStorage());
        if (route=='plan') {
          await const FirstChannelPlan(enabled:true,apiKey:'test-plan').save(secure);
        }
        final plannerRequests=<Map>[], writerRequests=<Map>[];
        final client=DeepSeekClient(secureConfig:secure,streamClientFactory:()=>MockClient((request)async{
          final body=jsonDecode(utf8.decode(request.bodyBytes)) as Map;
          final names=[for(final t in body['tools'] as List? ?? [])((t as Map)['function'] as Map)['name']];
          if(names.contains('system_self_read')){
            plannerRequests.add(body);
            if (route=='plan') expect(request.url.host,'api.minimax.cn');
            plans++;expect(request.url.host,isNot('relay.invalid'));
            if(action=='cancel')token.cancel();
            if(checking){
              if(action=='probe_dual' && plans==1){
                return _reply({'tool_calls':[
                  for(var index=0;index<2;index++)
                    {'index':index, 'id':'pair-$index','type':'function','function':{
                      'name':'system_self_read','arguments':jsonEncode({'scope':index==0?'facts':'outcomes'})}}
                ]},finish:'tool_calls');
              }
              if(action=='probe_separate'&&plans==2){
                return _reply(_call('system_self_read',{'scope':'outcomes'}),finish:'tool_calls');
              }
              if(plans==1 || (plans==2 && action=='probe_duplicate')){
                if(action=='probe_wrong_success')return _reply(_call('album_search',{'order':'latest'}),finish:'tool_calls');
                return _reply(_call('system_self_read',{'scope':'facts'}),finish:'tool_calls');
              }
              return _reply({'content':'已经足够。'});
            }
            if(plans==1)return _reply(_call('system_self_read',{'scope':'facts'}),finish:'tool_calls');
            if(plans==2 && action=='switch_family'){
              expect(names,contains('album_search'));
              expect(jsonEncode(body['messages']),contains('system_self.read'));
              return _reply(_call('album_search',{'order':'latest'}),finish:'tool_calls');
            }
            return _reply({'content':'已经足够。'});
          }
          if(body.containsKey('max_tokens') || body.containsKey('max_completion_tokens'))return _reply({'content':'{}'});
          writerRequests.add(body);
          if (route=='plan') expect(request.url.host,'api.minimax.cn');
          finals++;expect(request.url.host=='relay.invalid',second);
          if(checking){
            if(finals==1&&names.contains('agent_request')){
              return _reply(_call('agent_request',{'goal':'确认实际情况','families':['system']}),finish:'tool_calls');
            }
            return _reply({'content':action=='probe_wrong_success'?'「找到了你说的照片，我已经看过小鹿和花了。」':'「嗯，我知道了。」'});
          }
          if(finals==1){
            expect(names,['agent_request']);
            if(action!='direct')return _reply(_call('agent_request',
              {'goal':'我想核实一下自己有哪些实际能力','families':['system']}),finish:'tool_calls');
          }else{
            expect(names,everyElement('agent_request'));expect(jsonEncode(body['messages']),contains('system_self.read'));
            expect(jsonEncode(body['messages']),contains('outcomes'));
          }
          return _reply({'content':'「嗯，我知道了。」'});
        }),jsonClientFactory:()=>MockClient((_)async=>http.Response(
          jsonEncode({'choices':[{'message':{'content':'{}'},'finish_reason':'stop'}]}),200)));
        try{
          await db.tryAcquireLocalLease('chat_turn_lease');
          final job=await db.createGenerationTurn(user:ChatMessage(id:'u',role:'user',content:switch(action){
            'probe_dual'||'probe_separate'=>'请分别查一下你的系统能力和最近工具记录。',
            'probe_normal'||'probe_duplicate'=>'请查一下你的系统能力。',
            'probe_no'=>'这轮不要调用任何工具，也不要检查系统，和我聊聊天。',
            'probe_change'=>'请检查一下你的系统能力，算了别查了。',
            'probe_back'=>'刚才检查过系统了，这次不用检查，聊聊天吧。',
            'probe_wrong_success'=>'你相册里有我说的那张照片吗？',
            _=>'今天就随便聊聊吧'},createdAt:DateTime.now()),
            assistantMessageId:'a',model:'first-configured',reasoningEffort:'high');
          final source=(await ConversationSourceStore.captureMessage(await db.database,'u'))!;
          final key='${source.contentHash}:${source.revision}';
          await db.setSetting('nsfw_route_turn_id','u');await db.setSetting('nsfw_route_source_key_v2',key);
          await db.setSetting('route_tool_intent_v1',jsonEncode({'turn_id':'u','source_key':key,
            'route':const SemanticToolRoute(available:true).toJson()}));
          await db.setSetting('route_task_intent_v1',jsonEncode({'turn_id':'u','source_key':key,
            'intent':const TurnTaskIntent(available:true).toJson()}));
          final result=await DurableGenerationRunner(db:db,client:client,
            secureConfig:secure).run(job,cancellationToken:token)
            .timeout(const Duration(seconds:25));
          if(checking){
            final records=await db.recentAgentToolOutcomeRecords(limit:10);
            final received=jsonEncode(writerRequests.lastOrNull?['messages']);
            final finalMsg=await db.messageById('a');
            print('AUD5 tool entry=$route/$action status=${result.status} rounds=$finals/$plans observed=${records.map((r)=>[r.toolId,r.status.name,r.resultCount]).toList()} writer=${received.contains("outcomes")} pair=${jsonEncode(plannerRequests).contains("pair-1")} text=${finalMsg?.content}');
            return;
          }
          if(action=='cancel'){
            expect(result.status,'cancelled_by_user');expect(await db.messageById('a'),isNull);
          }else{
            expect(result.status,'completed',reason:result.error?.toString());
            expect(finals,action=='direct'?1:2);
            expect(plans,switch(action){'direct'=>0,'switch_family'=>3,_=>2});
            for (final requests in [plannerRequests,writerRequests]) {
              for (var i=1;i<requests.length;i++) {
                final previous=requests[i-1];
                final sent=requests[i];
                final before=previous['messages'] as List;
                final now=sent['messages'] as List;
                expect(jsonEncode(sent['tools']),jsonEncode(previous['tools']));
                expect(jsonEncode(now.take(before.length).toList()),jsonEncode(before));
                expect(now[before.length]['role'],'assistant');
                final callId=now[before.length]['tool_calls'][0]['id'];
                expect(now[before.length+1]['role'],'tool');
                expect(now[before.length+1]['tool_call_id'],callId);
                expect(now.where((m)=>m['tool_call_id']==callId),hasLength(1));
              }
            }
            for (var i=0;i<plannerRequests.length;i++) {
              final messages=plannerRequests[i]['messages'] as List;
              expect(messages.last['content'],contains('剩余规划${18-i}回合'));
              expect(messages.where((m)=>m['content']==OnDemandAgentEntry.prompt),isEmpty);
            }
            final records=await db.recentAgentToolOutcomeRecords(limit:10);
            expect(records.where((r)=>r.toolId=='system_self.read'),hasLength(action=='direct'?0:1));
            expect(records.where((r)=>r.toolId=='album.search'),hasLength(action=='switch_family'?1:0));
            expect((await db.messageById('a'))!.content,isNot(contains('agent_request')));
          }
        }finally{
          FlutterSecureStorage.setMockInitialValues({});
          token.cancel();client.close();await db.releaseLocalLease('chat_turn_lease');await db.closeForTesting();
          messenger.setMockMethodCallHandler(channel,null);PathProviderPlatform.instance=previous;
          await files.delete(recursive:true);
        }
      });
    }
  }
}
