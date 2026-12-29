import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/on_demand_agent_entry.dart';
import 'package:ai_companion_localfirst/core/agent/ordinary_read_route.dart';
import 'package:ai_companion_localfirst/core/agent/read_instruction.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:flutter_test/flutter_test.dart';

Set<String> _names(List<Map<String, Object?>> menu) => {
  for (final tool in menu) (tool['function'] as Map)['name'] as String,
};

void main() {
  const none = SemanticToolRoute(available:true);

  test('R29.7.3 原话明确查记忆时可复核，未附加网页或写入许可', () {
    for (final hint in const [none, SemanticToolRoute(),
        SemanticToolRoute(kind:'island',available:true),
        SemanticToolRoute(kind:'web',available:true,singleRead:true)]) {
      for (final raw in ['请查一下长期记忆里我喜欢的颜色','请检索我们普通聊天的原文']) {
        final route = OrdinaryReadRoute.resolve(raw,hint)!;
        expect(route.kind,'memory');
        expect(route.toolIds,containsAll(['memory.search','chat_history.read']));
        expect(route.toolIds, isNot(contains('public_web.search')));
      }
    }
    for (final raw in ['如果查一下长期记忆呢','「请查一下长期记忆」',
        '你的记忆真好','网上搜索一下记忆力训练方法','查一下相册里叫《记忆》的照片']) {
      expect(OrdinaryReadRoute.resolve(raw,none)?.needsTools ?? false,isFalse,reason:raw);
    }
  });

  test('R29.7.3 不允许模型改写本轮拒绝，独立查询仍可用', () {
    for (final raw in ['不要检索我的长期记忆','别核对聊天记录','不查记忆了','不用查，聊聊记忆']) {
      final instruction = ReadInstruction(raw);
      expect(instruction.blocks('memory.search'),isTrue,reason:raw);
      expect(instruction.blocks('chat_history.read'),isTrue,reason:raw);
      expect(instruction.memoryRequest,isFalse);
    }
    final room = ReadInstruction('别查记忆，查看模型对谈，只要摘要，别查原话');
    expect(room.blocks('memory.search'),isTrue);
    expect(room.blocks('room_history.read'),isFalse);
    expect(room.roomView,'summary');
    expect(ReadInstruction('别查模型对谈').blocks('room_history.read'),isTrue);
  });

  test('R29.7.3 主规划和按需入口复用真实文件范围', () {
    const request = OnDemandAgentEntry('请打开工作区的报告-例子.md', {'workspace'});
    for (final (raw,anchor,available) in const [
      ('请读工作区的报告-例子.md',false,true),
      ('继续读',true,true),('读第二段',true,true),('读第二段',false,false),
      ('把第二段读给我',true,true),('把第二段读给我',false,false),
      ('把视频的第二段读给我',true,false),
      ('继续读',false,false),('不用继续读',true,false),('视频原文',true,false),
      ('不用工具，读工作区的报告-例子.md',true,false),('普通闲聊',false,false),
    ]) {
      final menus = [
        request.definitions(request.toolIds(),latestUserText:raw,workspaceContinuation:anchor),
        AgentToolPlanner.nativeToolDefinitionsFor(raw,workspaceContinuation:anchor,
            semanticToolIds:const {'workspace.lookup'},semanticReadAuthoritative:true),
      ];
      for (final menu in menus) {
        expect(_names(menu).contains('workspace_lookup'),available,reason:raw);
      }
    }
    expect(_names(request.definitions(request.toolIds())),isNot(contains('workspace_lookup')));
  });

  test('R29.7.3 缺少模型对谈目标时保留明确的目录检索词', () {
    const raw = '查看模型对谈「苹果计划」的原话';
    final route = OrdinaryReadRoute.resolve(raw,none)!;
    final call = AgentToolPlanner.routeForTurn(raw,route)!.calls.single;
    expect(call.toolId,'room_history.search');
    expect(call.arguments['kind'],'model_dialogue');
    expect(call.arguments['query'],'苹果计划');
  });
}
