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
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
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
  utf8.encode('data: ${jsonEncode({'choices':[{'delta':delta,'finish_reason':finish}], 'usage':{'prompt_tokens':10,'completion_tokens':5,'total_tokens':15}})}\n\ndata: [DONE]\n\n'),200,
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
  // R29.7.20. Keep the same turn, planner and real tool store across writer failures.
  for(final route in ['first','second','plan','third','all']){
    final second = route == 'second' || route == 'all';
    final third = route == 'third' || route == 'all';
    final preferred = third ? 'third' : second ? 'second' : 'first';
    for(final action in [
      'direct','choose','withdraw','false_positive',
      if (route=='first') 'deep_false_positive',
      if (!third) ...['switch_family','cancel','no_tools'],
      if (third || second) 'fail_after_read',
      if (route == 'all') ...['both_fail_after_read','draft_after_read'],
    ]){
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
        if (third) {
          await secure.writeThirdChannel(const ThirdChannelConfig(enabled:true, modelName:'third-custom',
            baseUrl:'https://third.invalid/v1', apiKey:'test-third'));
        }
        final mistaken = action.endsWith('false_positive');
        final deep = action=='deep_false_positive';
        final failThird = third && action.endsWith('fail_after_read');
        final failSecond = second && (action=='both_fail_after_read' ||
            !third && action=='fail_after_read');
        final author = failSecond ? 'first' : failThird ? (second ? 'second' : 'first') : preferred;
        final attempts = <String>[];
        final failedWriters = <Map>[];
        Future<http.Response> send(http.Request request) async {
          if (request.url.path == '/health') return http.Response('{"status":"ok"}',200);
          final lane = switch(request.url.host){
            'third.invalid'=>'third', 'relay.invalid'=>'second', _=>'first',
          };
          final body=jsonDecode(utf8.decode(request.bodyBytes)) as Map;
          final names=[for(final t in body['tools'] as List? ?? [])((t as Map)['function'] as Map)['name']];
          if(names.contains('system_self_read') || mistaken && names.any((n)=>n!='agent_request')){
            plannerRequests.add(body);
            if (route=='plan') expect(request.url.host,'api.minimax.cn');
            plans++;expect(lane,'first');
            if(mistaken) return _reply({'content':'「那聊聊窗外的雨吧。」'});
            if(action=='cancel')token.cancel();
            if(plans==1)return _reply(_call('system_self_read',{'scope':'facts'}),finish:'tool_calls');
            if(plans==2 && action=='switch_family'){
              expect(names,contains('album_search'));
              expect(jsonEncode(body['messages']),contains('system_self.read'));
              return _reply(_call('album_search',{'order':'latest'}),finish:'tool_calls');
            }
            return _reply({'content':'已经足够。'});
          }
          if(lane!='third' && (body.containsKey('max_tokens') || body.containsKey('max_completion_tokens')))return _reply({'content':'{}'});
          attempts.add(lane);
          if (finals==1 && ((failThird && lane=='third') || (failSecond && lane=='second'))) {
            failedWriters.add(body);
            return http.Response('fixture unavailable',503);
          }
          writerRequests.add(body);
          if (route=='plan') expect(request.url.host,'api.minimax.cn');
          finals++;expect(lane,finals==1 ? preferred : author);
          if(mistaken) return _reply({'content':'「那聊聊窗外的风吧。」'});
          if(finals==1){
            if(action=='no_tools'){
              expect(names,isEmpty);
              return _reply({'content':'「好。」'});
            }
            expect(names,['agent_request']);
            if(action!='direct')return _reply(_call('agent_request',
              {'goal':'我想核实一下自己有哪些实际能力','families':['system']}),finish:'tool_calls');
          }else{
            expect(names,everyElement('agent_request'));
            if(action!='withdraw')expect(jsonEncode(body['messages']),contains('system_self.read'));
            if(action=='withdraw'){
              final tool=(body['messages'] as List).lastWhere((m)=>m['role']=='tool') as Map;
              expect(jsonDecode(tool['content'] as String)['outcomes'],isEmpty);
            }
            expect(jsonEncode(body['messages']),contains('outcomes'));
            if (action=='draft_after_read') return _reply({'content':'「我刚核对了'},finish:'length');
          }
          return _reply({'content':'「嗯，我知道了。」'});
        }
        final client=DeepSeekClient(secureConfig:secure,streamClientFactory:()=>MockClient(send),
          thirdClientFactory:()=>ThirdChannelClient(clientFactory:()=>MockClient(send)),
          jsonClientFactory:()=>MockClient((_)async=>http.Response(
          jsonEncode({'choices':[{'message':{'content':'{}'},'finish_reason':'stop'}]}),200)));
        try{
          await db.tryAcquireLocalLease('chat_turn_lease');
          if (action == 'direct') {
            final now = DateTime.now();
            await db.insertMessage(ChatMessage(id:'before-u',role:'user',
              content:'故事讲完了。',createdAt:now.subtract(const Duration(minutes:2))));
            await db.insertMessage(ChatMessage(id:'before-a',role:'assistant',
              content:'「接下来想聊点什么？」',createdAt:now.subtract(const Duration(minutes:1))));
          }
          final job=await db.createGenerationTurn(user:ChatMessage(id:'u',role:'user',content:switch(action){
            'withdraw'=>second?'这次不用检查':'算了别查了',
            'no_tools'=>'不要调用任何工具，也不要检查系统',
            _=>'今天就随便聊聊吧'},createdAt:DateTime.now()),
            assistantMessageId:'a',model:'first-configured',reasoningEffort:'high',deepThinking:deep);
          final source=(await ConversationSourceStore.captureMessage(await db.database,'u'))!;
          final key='${source.contentHash}:${source.revision}';
          await db.setSetting('nsfw_route_turn_id','u');await db.setSetting('nsfw_route_source_key_v2',key);
          await db.setSetting('route_tool_intent_v1',jsonEncode({'turn_id':'u','source_key':key,
            'route':mistaken
              ? const SemanticToolRoute(available:true,kind:'mixed',multiStep:true).toJson()
              : const SemanticToolRoute(available:true).toJson()}));
          await db.setSetting('route_task_intent_v1',jsonEncode({'turn_id':'u','source_key':key,
            'intent':const TurnTaskIntent(available:true).toJson()}));
          final result=await DurableGenerationRunner(db:db,client:client,
            secureConfig:secure).run(job,cancellationToken:token)
            .timeout(const Duration(seconds:25));
          if(action=='cancel'){
            expect(result.status,'cancelled_by_user');expect(await db.messageById('a'),isNull);
          }else if(mistaken){
            // A router can overestimate a casual turn. Only the plain first
            // channel may keep the short answer when no tool or goal remains.
            expect(result.status,'completed',reason:result.error?.toString());
            final reuse = preferred=='first' && !deep;
            expect(plans,1);
            expect(attempts,reuse ? isEmpty : equals([preferred]));
            final saved=(await db.messageById('a'))!;
            if (preferred=='third') expect(saved.model,'third-custom');
            if (preferred=='second') expect(saved.model,'second-custom');
            if (route=='first') expect(saved.model,'first-configured');
            expect(saved.content,contains(reuse ? '窗外的雨' : '窗外的风'));
            expect(saved.content,isNot(contains(reuse ? '窗外的风' : '窗外的雨')));
            expect(await db.recentAgentToolOutcomeRecords(limit:10),isEmpty);
          }else if(action=='draft_after_read'){
            expect(result.status,'incomplete',reason:result.error?.toString());
            expect(attempts,['third','third']);
            expect(plans,2);
            expect(result.assistant!.content,contains('我刚核对了'));
            expect((await db.generationDraftSource(job.id))!.model,'third-custom');
            expect((await db.generationJobById(job.id))!.status,'awaiting_confirmation');
            expect(await db.messageById('a'),isNull);
            expect(await db.nextRecoverableGenerationJob(),isNull);
            final records=await db.recentAgentToolOutcomeRecords(limit:10);
            expect(records.where((r)=>r.toolId=='system_self.read'),hasLength(1));
          }else{
            expect(result.status,'completed',reason:result.error?.toString());
            expect(attempts,[preferred,if(failThird) 'third',if(failSecond) ...['second','second'],
              if(action!='direct' && action!='no_tools') author]);
            final saved=(await db.messageById('a'))!;
            if (author=='third') expect(saved.model,'third-custom');
            if (author=='second') expect(saved.model,'second-custom');
            if (author=='first' && route!='plan') expect(saved.model,'first-configured');
            // A thrown expectation inside a transport may itself trigger fallback.
            expect(failedWriters,hasLength((failThird ? 1 : 0) + (failSecond ? 2 : 0)));
            for (final failed in failedWriters) {
              expect(jsonEncode(failed['messages']),contains('system_self.read'));
            }
            expect(finals,action=='direct'||action=='no_tools'?1:2);
            final first = writerRequests.first['messages'] as List;
            if (action == 'direct') {
              final tail = first.sublist(first.length - 3);
              expect(tail.map((m) => m['role']), ['user','assistant','user']);
              expect(tail.map((m) => m['content']),
                  ['故事讲完了。','「接下来想聊点什么？」','今天就随便聊聊吧']);
            }
            if (action == 'choose' || action == 'no_tools') {
              expect(first.last['role'], 'user');
              expect(first.last['content'], action == 'choose'
                  ? '今天就随便聊聊吧' : '不要调用任何工具，也不要检查系统');
            }
            expect(plans,switch(action){'direct'||'withdraw'||'no_tools'=>0,'switch_family'=>3,_=>2});
            for (final requests in [plannerRequests,writerRequests]) {
              for (var i=1;i<requests.length;i++) {
                final previous=requests[i-1];
                final sent=requests[i];
                final before=previous['messages'] as List;
                final now=sent['messages'] as List;
                final switched=identical(requests,writerRequests) && author!=preferred;
                if (!switched) {
                  expect(jsonEncode(sent['tools']),jsonEncode(previous['tools']));
                  expect(jsonEncode(now.take(before.length).toList()),jsonEncode(before));
                }
                final entry=switched ? now.lastIndexWhere((m)=>m['tool_calls']!=null) : before.length;
                expect(entry,greaterThanOrEqualTo(0));
                expect(now[entry]['role'],'assistant');
                final callId=now[entry]['tool_calls'][0]['id'];
                expect(now[entry+1]['role'],'tool');
                expect(now[entry+1]['tool_call_id'],callId);
                expect(now.where((m)=>m['tool_call_id']==callId),hasLength(1));
              }
            }
            for (var i=0;i<plannerRequests.length;i++) {
              final messages=plannerRequests[i]['messages'] as List;
              expect(messages.last['content'],contains('剩余规划${18-i}回合'));
              expect(messages.where((m)=>m['content']==OnDemandAgentEntry.prompt),isEmpty);
            }
            final records=await db.recentAgentToolOutcomeRecords(limit:10);
            expect(records.where((r)=>r.toolId=='system_self.read'),hasLength(plans==0?0:1));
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
