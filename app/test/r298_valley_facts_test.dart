import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_registry.dart';
import 'package:ai_companion_localfirst/core/agent/game_record_query.dart';
import 'package:ai_companion_localfirst/core/agent/valley_fishing_tool.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/memory/valley_memory_origin.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/core/self/dream_contract.dart';
import 'package:flutter_test/flutter_test.dart';

import 'valley_fishing_test.dart' show Device, factRow, original;

void main() {
  const water = '山谷里的草莓浇了吗，是你浇的吗';
  const diary = '看看山谷日记';
  const joined = '看看山谷日记，再查日程';
  Future<bool> current() async => true;
  ChatMessage message(String text, int n, {String role = 'user'}) => ChatMessage(
    id: 'owner-$n', content: text, role: role, createdAt: DateTime.utc(2026,12,31,8,n));
  final history = [message(water,0), message('我在游戏里查过啦。',1,role:'assistant')];

  test('R29.8 明确的山谷问题一次只打开相应的有限摘录，钓鱼维持旧接口', () async {
    final device = Device();
    await device.bind();
    final def = AgentToolRegistry.byId(ValleyFishingTool.factsId)!;
    expect(def.risk, AgentToolRisk.readOnly);
    expect(def.autonomousAvailable, isFalse);
    final generic = AgentToolPlanner.nativeToolDefinitionsFor(water,
        semanticToolIds: const {ValleyFishingTool.factsId});
    expect(generic.toString(),isNot(contains(GameRecordQuery.factsTool)));
    for (final (text, topic) in [
      (water,'results'), ('刚才在拉拉米山谷去哪儿了','results'),
      ('在山谷买了多少种子，花了多少','results'), ('山谷里我和你约了什么','commitments'),
      (diary,'diary'), ('山谷游戏内你和我聊了什么','chat'), ('查山谷最近的聊天记录','chat'),
      ('山谷今天有什么安排？','schedule'), ('明天在山谷的日程是什么？','schedule'),
      ('山谷日记里写了哪些约定','diary'), ('别查聊天，改查山谷日记','diary'),
      ('看看山谷日记，别读聊天','diary'),
    ]) {
      device.factReads.clear();
      final query = GameRecordQuery.parse(text)!;
      expect(query.valleyTopics, {topic}, reason:text);
      final call = (await AgentToolPlanner.valleyForTurn(text,device.link))!.calls.single;
      expect(call.toolId, ValleyFishingTool.factsId);
      expect(call.arguments, isEmpty);
      final result = await ValleyFishingTool.runFacts(device.link,text,current);
      expect(result.status, AgentToolStatus.succeeded);
      expect(result.promptData, contains('灯塔橙花'));
      expect(result.displayText, isNot(contains('灯塔橙花')));
      for (final key in ['residentId','revision','branch','saveId']) {
        expect(result.promptData, isNot(contains(original[key])));
      }
      expect(device.factReads,[topic], reason:text);
      expect((await ValleyFishingTool.run(device.link,text,current)).status,AgentToolStatus.blocked);
    }
    expect(device.reads,2);
    expect((await AgentToolPlanner.valleyForTurn('山谷最新一竿结果怎么样', device.link))!
        .calls.single.toolId, ValleyFishingTool.id);
  });

  test('R29.8 拒读、例句、无关话题、新游戏操作和未核实的话题一律不打开摘录', () async {
    final d = Device();
    await d.bind();
    for (final text in ['明天有什么安排？','我今天去了山谷。','你能读山谷日记吗？',
        '不要读山谷日记','不要用工具，看看山谷日记','查山谷聊天，算了',
        '他问我「看看山谷日记」','举例，山谷安排了什么？','如果问山谷日记写什么？',
        '去山谷帮我浇草莓好吗？','去山谷买点种子好吗？','山谷日记怎么写？',
        'QQ上你提到山谷的聊天记录了吗','查山谷游戏里的聊天原话','查山谷日记全文',
        '在山谷开始游戏吗','山谷最近一竿钓到了什么？']) {
      final result = await ValleyFishingTool.runFacts(d.link,text,current);
      expect(result.status,AgentToolStatus.blocked,reason:text);
    }
    expect((await ValleyFishingTool.runFacts(d.link,'查山谷日记，再查聊天，再查日程',current))
        .status,AgentToolStatus.blocked);
    expect(d.factReads,isEmpty);
  });

  test('R29.8 空、旧版、未授权均无证据，无绑定不触达提供端', () async {
    final d = Device();
    expect((await ValleyFishingTool.runFacts(d.link,diary,current)).errorCode,'valley_unbound');
    expect(d.factReads,isEmpty);
    await d.bind();
    for (final (row,error) in [
      (factRow('diary',lines:[]),''),
      (original,'valley_unsupported_version'),
      ({...factRow('diary'),'status':'disabled'},'valley_facts_disabled'),
      (factRow('chat'),'valley_invalid'),
    ]) {
      d.factOverride = (_) async => row;
      final result = await ValleyFishingTool.runFacts(d.link,diary,current);
      expect(result.status,AgentToolStatus.noResult);
      expect(result.errorCode,error);
      expect(result.valleyDetails,isEmpty);
      expect(result.promptData,isNot(contains('灯塔橙花')));
    }
  });

  test('R29.8 联查必须同一居民、存档和 revision，失败不能带出先查到的摘录', () async {
    final d = Device();
    await d.bind();
    final result = await ValleyFishingTool.runFacts(d.link,joined,current);
    expect(d.factReads,['diary','schedule']);
    expect(result.resultCount,2);
    const plusCast = '看看山谷日记，最近一竿钓到了什么';
    final ok = await ValleyFishingTool.runFacts(d.link,plusCast,current);
    expect(ok.promptData,contains('鲫鱼'));
    expect(ok.resultCount,2);
    for (final key in ['revision','saveId']) {
      d.factOverride = (topic) async => {...factRow(topic),
        if (topic == 'schedule') key:'a8234567-1234-1234-1234-123456789abc'};
      final changed = await ValleyFishingTool.runFacts(d.link,joined,current);
      expect(changed.errorCode,'valley_changed');
      expect(changed.promptData,isNot(contains('灯塔橙花')));
      expect(changed.valleyDetails,isEmpty);
    }
    d.row = {...original,'revision':'a8234567-1234-1234-1234-123456789abc'};
    final stale = await ValleyFishingTool.runFacts(d.link,plusCast,current);
    expect(stale.errorCode,'valley_changed');
    expect(stale.promptData,isNot(contains('灯塔橙花')));
    expect(stale.promptData,isNot(contains('鲫鱼')));
    final cancelled = await ValleyFishingTool.runFacts(d.link,diary,() async => false);
    expect(cancelled.errorCode,'valley_interrupted');
  });

  test('R29.8 最后一次确认本轮时撤销授权或重新绑定同居民也丢弃结果', () async {
    for (final rebind in [false,true]) {
      final d = Device();
      await d.bind();
      var checks = 0;
      final result = await ValleyFishingTool.runFacts(d.link,diary,() async {
        if (++checks == 3) {
          await d.link.disconnect();
          if (rebind) await d.bind();
        }
        return true;
      });
      expect(result.errorCode,'valley_changed');
      expect(result.valleyDetails,isEmpty);
      expect(result.promptData,isNot(contains('灯塔橙花')));
    }
  });

  test('R29.8 复查不能扩权，省略来源需紧邻的真实提问、分类和规划共同支持', () async {
    final retry = GameRecordQuery.forTurn(message('再查一下',2),history)!;
    expect(retry.valleyTopics,{'results'});
    expect(retry.sameEvidence(message('再查一下',2),history),isTrue);
    expect(retry.sameEvidence(message('再查一下',2),history.skip(1).toList()),isFalse);
    final next = message('那买了多少种子？',2);
    expect(GameRecordQuery.forTurn(next,history),isNull);
    final query = GameRecordQuery.forTurn(next,history,recordHint:true)!;
    expect(query.needsReview,isTrue);
    expect(query.valleyTopics,{'results'});
    for (final raw in ['再查聊天记录','看看日记','算了','别再查了','查鱼缸岛']) {
      expect(GameRecordQuery.forTurn(message(raw,2),history,recordHint:true)?.valleyTopics ?? {},
          isEmpty,reason:raw);
    }
    var reads = 0;
    for (final (name,args) in [('valley_latest_fishing','{}'),
        (GameRecordQuery.factsTool,'{"topic":"diary"}'),(GameRecordQuery.factsTool,'{}')]) {
      await query.answer(
        recent:[],arcadeRecent:false,valleyBound:true,canPlan:()=>true,canRead:()=>true,
        plan:(messages,tools) async {
          expect((tools.single['function'] as Map)['name'],GameRecordQuery.factsTool);
          return [DeepSeekToolCall(id:'test',name:name,arguments:args)];
        },
        read:(source) async {
          reads++;
          expect(source,GameSource.valley);
          return const AgentToolResult(toolId:ValleyFishingTool.factsId,
              status:AgentToolStatus.noResult,displayText:'',promptData:'');
        });
    }
    expect(reads,1);
  });

  test('R29.8 只保留命中摘录的回答分句摘要，独立生活事实不随游戏归档', () {
    const answer = '我给草莓浇过水了，晚饭吃鸡蛋。';
    final facts = ValleyMemoryOrigin.factClauses(answer,['第2天 你已给草莓浇水。']);
    expect(facts,hasLength(1));
    final wire = const WorldBookTurnContext().encode(verifiedFacts:facts);
    expect(wire,contains('valley_facts_v1'));
    expect(wire,isNot(contains('草莓')));
    expect(const WorldBookTurnContext(roleplaySessionId:'session').encode(verifiedFacts:facts),
        isNot(contains('valley_facts_v1')));
    final source = WorldBookTurnContext.decode(wire);
    expect(source.valleyCast,isFalse);
    expect(ValleyMemoryOrigin.original(answer,wire),isTrue);
    expect(ValleyMemoryOrigin.original('晚饭吃鸡蛋。',wire),isFalse);
    final ordinary = ValleyMemoryOrigin.ordinaryExcerpt(answer,wire,matchesTopic:(_)=>true);
    expect(ordinary,contains('晚饭吃鸡蛋'));
    expect(ordinary,isNot(contains('草莓')));
    final dream = DreamSource(id:'msg',kind:'assistant_text',at:1,text:answer,valleyFacts:source.valleyFacts);
    expect(dream.valleyEvidence('草莓'),isTrue);
    expect(dream.valleyEvidence('晚饭吃鸡蛋'),isFalse);
    final origin = ValleyMemoryOrigin.forTurn(water,answer,verifiedCast:false,facts:source.valleyFacts);
    expect(origin.confirmed([
      {'kind':'shared_experience','content':'我给草莓浇过水了'},
      {'kind':'shared_experience','content':'晚饭吃鸡蛋'},
    ]),[0]);
  });
}
