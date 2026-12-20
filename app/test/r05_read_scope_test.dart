import 'dart:io';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/commission_workspace.dart';
import 'package:ai_companion_localfirst/core/agent/work_history_lookup.dart';
import 'package:ai_companion_localfirst/core/agent/read_instruction.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override Future<String?> getApplicationDocumentsPath() async => root;
}

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('system check opt-out is local to the action and can be superseded',(){
    for(final text in ['这次不用检查','算了别查了','【检查系统】查系统，算了别查了',
        '不要调用任何工具，也不要检查系统']){
      expect(ReadInstruction(text).blocks('system_self.read'),isTrue,reason:text);
      expect(AgentToolPlanner.routeLocally(text)?.calls.any((c)=>c.toolId=='system_self.read')??false,isFalse);
    }
    for(final text in ['不要查天气，请检查系统','别检查系统，还是检查系统','你能检查系统吗','她说「别检查系统」，你检查系统']){
      expect(ReadInstruction(text).blocks('system_self.read'),isFalse,reason:text);
    }
    expect(ReadInstruction('不用检查系统').blocks('album.search'),isFalse);
  });

  test('workspace raw request bounds a rewritten query and a conflicting file argument',() async {
    final root=await Directory.systemTemp.createTemp('scope-');
    final old=PathProviderPlatform.instance;
    PathProviderPlatform.instance=_Paths(root.path);
    final db=await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(()async{
      await db.closeForTesting();
      PathProviderPlatform.instance=old;
      await root.delete(recursive:true);
    });
    final workspace=await CommissionWorkspace.open();
    const a='报告-潮汐.md',b='报告-海岛.md';
    await workspace.write(a,'TIDE_SENTINEL');
    await workspace.write(b,'ISLAND_SENTINEL');
    Future<String> run(String text) async => (await WorkHistoryLookup.run(db,text,'',
        {'query':'读工作区的$b','name':b})).promptData;
    for(final text in ['别读工作区的$a','不用读工作区的$a','读工作区的$a，算了，别读了',
        '她说「读工作区的$a」','先别查工作区','不要读工作区的$a','读工作区的$a，不要读$a']){
      expect(WorkHistoryLookup.explicit(text),isFalse,reason:text);
      expect(AgentToolPlanner.routeLocally(text)?.calls.any((c)=>c.toolId==WorkHistoryLookup.tool)??false,isFalse);
      expect(await run(text),isNot(contains('SENTINEL')),reason:text);
    }
    for(final text in ['读工作区的$a，不要读$b','别读$b，读工作区的$a','读工作区的$b，改读$a','读工作区的“$a”','读工作区的潮汐，不要读海岛']){
      final result=await run(text);
      expect(result,contains('TIDE_SENTINEL'),reason:text);
      expect(result,isNot(contains('ISLAND_SENTINEL')));
    }
    for(final text in ['读工作区的报告-海岛年度总结.md','看看工作区的$b，只确认文件名，不要读内容','别读正文，只看工作区文件名','只确认工作区文件名']){
      final result=await run(text);
      expect(result,contains(b),reason:text);
      expect(result,isNot(contains('SENTINEL')));
      expect(result,isNot(contains('"tasks"')));
    }
  });
}
