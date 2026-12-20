import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/grounding/operational_claim_grounding_guard.dart';
import 'dart:io';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/work_history_lookup.dart';
import 'package:ai_companion_localfirst/core/agent/workspace_archive.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';

class _Files5 extends PathProviderPlatform {
  final String root;
  _Files5(this.root);
  @override Future<String?> getTemporaryPath() async=>root;
  @override Future<String?> getApplicationDocumentsPath() async=>root;
}
class _Size5 extends CommissionWorkspace {
  int bytes=0, hits=0;
  _Size5(Directory dir):super(directory:dir);
  @override Future<String> read(String name)async{
    final text=await super.read(name);
    bytes+=utf8.encode(text).length; hits++;
    return text;
  }
}
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(()=>FlutterSecureStorage.setMockInitialValues({}));

  sqfliteFfiInit();
  group('AUD5 workspace',(){
    late Directory root;
    late PathProviderPlatform old;
    late AppDatabase d;
    late CommissionWorkspace ws;
    const channel=MethodChannel('ai_companion/system');
    final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const f='报告-潮汐.md';
    const g='报告-海岛.md';
    const first='00000000-0000-0000-0000-000000000001';
    setUp(()async{
      root=await Directory.systemTemp.createTemp('isolated-work5');
      old=PathProviderPlatform.instance;PathProviderPlatform.instance=_Files5(root.path);
      d=await AppDatabase.createForTesting(databaseFactoryFfi);
      ws=await CommissionWorkspace.open();
      await ws.write(f,'TIDAL1\n\nTIDAL2');
      await ws.write(g,'ISLAND1\n\nISLAND2');
    });
    tearDown(()async{
      messenger.setMockMethodCallHandler(channel,null);
      await d.closeForTesting();
      PathProviderPlatform.instance=old;
      await root.delete(recursive:true);
    });

    test('AUD5 tools archive read guard',(){
      for(final tool in ['chat_history.read','chat_history.search','none']){
        for(final line in ['我查了昨天那段聊天记录。','我翻看了我们的聊天。','我没查过聊天记录。']){
          final value=OperationalClaimGroundingGuard.evaluate(text:line,currentToolResults:[
            if(tool!='none') AgentToolResult(toolId:tool,status:AgentToolStatus.succeeded,displayText:'已读取指定原话',promptData:'合成的历史片段',resultCount:1)
          ]);
          print('AUD5 files guard=$tool line=$line allowed=${value.allowed} reason=${value.reason}');
        }
      }
    });
    test('lookup',()async{
      var i=0;
      for(final q in ['读一下工作区的报告-潮汐.md','别读工作区的报告-潮汐.md','不用读工作区的报告-潮汐.md',
        '不要读工作区的报告-潮汐.md','读工作区的报告-潮汐.md，算了，别读了',
        '我说的是台词“读一下工作区的报告-潮汐.md”','读工作区的报告-潮汐.md，改成报告-海岛.md',
        '请读工作区的报告-海岛年度总结.md','读工作区的潮汐，不要读海岛','先别查工作区','工作模式怎么设置']) {
        final plan=AgentToolPlanner.routeForTurn(q,const SemanticToolRoute(available:true));
        final call=plan?.calls.where((e)=>e.toolId==WorkHistoryLookup.tool).firstOrNull;
        final r=await WorkHistoryLookup.run(d,q,'msg${i++}',call?.arguments??{'query':q});
        print('AUD5 files ask=$q planned=${call!=null} status=${r.status.name} tidal=${r.promptData.contains("TIDAL1")} island=${r.promptData.contains("ISLAND1")}');
      }
    });
    for(final mode in ['same','modified','switched','gap']){
      test('follow $mode',()async{
        final t=DateTime.now();
        const q='读一下工作区的报告-潮汐.md';
        await d.insertMessage(ChatMessage(id:'origin',role:'user',content:q,createdAt:t.subtract(Duration(days:mode=='gap'?3:0,minutes:3))));
        final one=await WorkHistoryLookup.run(d,q,'origin',const {'query':q});
        if(mode=='modified')await ws.write(f,'CHANGED1\n\nCHANGED2');
        final next=mode=='switched'?'读工作区的报告-海岛.md第二段':'把第二段读给我';
        await d.insertMessage(ChatMessage(id:'after',role:'user',content:next,createdAt:t));
        final two=await WorkHistoryLookup.run(d,next,'after',{'query':next});
        print('AUD5 files follow=$mode first=${one.promptData.contains("TIDAL1")} old=${two.promptData.contains("TIDAL2")} new=${two.promptData.contains("CHANGED2")} other=${two.promptData.contains("ISLAND2")} status=${two.status.name}');
      });
    }
    test('paragraph and partial results',()async{
      await ws.write(f,'START${'a'*5300}ENDING\n\nSECOND');
      for(final q in ['读工作区的报告-潮汐.md原文','读工作区的报告-潮汐.md第一段','读工作区的报告-潮汐.md第二段','读工作区的报告-潮汐.md第十二段','读工作区的报告-潮汐.md第12段']){
        final r=await WorkHistoryLookup.run(d,q,'u',{'query':q});
        print('AUD5 files paragraph=$q size=${r.promptData.length} status=${r.status.name} hasStart=${r.promptData.contains("START")} hasEnd=${r.promptData.contains("ENDING")} second=${r.promptData.contains("SECOND")} next=${r.promptData.contains("next_offset")}');
      }
    });
    test('large workspace',()async{
      final size=_Size5(ws.directory!);
      const name='会话-$first.json';
      final now=DateTime.now();
      for (var i=1;i<=24;i++) {
        final id='00000000-0000-0000-0000-${i.toString().padLeft(12,"0")}';
        await size.mergeTurns('会话-$id.json',[{'id':id,'threadId':id,'goal':'验收$i',
          'state':'completed','answer':'x'*65536,'at':now.subtract(Duration(hours:i)).millisecondsSinceEpoch}]);
      }
      size.bytes=0;size.hits=0;
      final turn=await size.conversation(name);
      final one=size.bytes, hits=size.hits;
      size.bytes=0;size.hits=0;
      final recent=await size.recent(now:now);
      print('AUD5 files load direct=${turn.length}/$hits/$one recent=${recent.length}/${size.hits}/${size.bytes}');
    });
    for(final conflict in [false,true]){
      test('zip collision $conflict', ()async{
        final target=CommissionWorkspace(directory:await Directory('${root.path}/dest').create());
        final zip=File('${root.path}/backup.zip');
        messenger.setMockMethodCallHandler(channel,(call)async{
          if(call.method=='saveCollectedStickerZip'){
            await File(call.arguments['sourcePath'] as String).copy(zip.path);return {'verified':true};
          }
          if(call.method=='openPlainBackup')return {'filePath':zip.path};
          return null;
        });
        if(conflict){await target.write(f,'DESTINATION');await target.savePage('潮汐','<p>DESTINATION</p>',null);}
        final html=await ws.savePage('潮汐','<p>ORIGINAL</p>',null);
        await ws.mergeTurns('会话-$first.json',[{'id':first,'threadId':first,'goal':'潮汐报告','answer':'验收',
          'state':'completed','at':DateTime.now().millisecondsSinceEpoch,'delivered_html':html,
          'evidence':[{'saved':f},{'artifact':html}]}]);
        final ok=await WorkspaceArchive.export(ws);
        final receipt=await WorkspaceArchive.import(target);
        final row=(await target.conversation('会话-$first.json')).single;
        final saved=((row['evidence'] as List).first as Map)['saved'] as String;
        final all=await target.list();
        final linked=await target.read(saved);
        final page=await target.readHtml(row['delivered_html'] as String);
        print('AUD5 files zip=$conflict ok=$ok mdOriginal=${linked.contains("TIDAL1")} local=${linked.contains("DESTINATION")} htmlOriginal=${page.contains("ORIGINAL")} mdCount=${all.where((n)=>n.endsWith(".md")).length} result=$receipt');
      });
    }
  });
  test('retired work settings cannot override the live first profile',() async {
    const storage = FlutterSecureStorage();
    final secure = SecureConfig.forTesting(storage);
    await secure.saveFirstProfile('live-key','https://first.test/v1/chat/completions');
    const retired = 'creative_work_connection_v1';
    await storage.write(key: retired, value: '{"mode":"independent","key":"old","endpoint":"https://work.test"}');
    final live = (await secure.workConnection())!;
    expect(live.apiKey, 'live-key');
    expect(live.endpoint, 'https://first.test/v1/chat/completions');
    await secure.retireWorkCredentials();
    final reopened = SecureConfig.forTesting(storage);
    expect(await reopened.workConnection(profileId: live.id),live);
    expect(await storage.read(key: retired), isNull);
    expect((await storage.readAll()).keys.where((key) => key.startsWith('creative_work_connection_snapshot_v1:')), isEmpty);
  });
}
