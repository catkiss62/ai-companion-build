import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/game_record_query.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:flutter_test/flutter_test.dart';

const valley = GameSource.valley;
const arcade = GameSource.arcade;
const island = GameSource.island;

class _Turn {
  final reads = <GameSource>[];
  final menus = <List<String>>[];
  final proposals = <String>[];
  final outcomes = <GameSource,AgentToolResult>{};
  int budget = 5;
  bool stopped = false;

  Future<String> ask(String query, {List<String> recent = const [],
      bool active = false, bool bound = true}) =>
      GameRecordQuery.parse(query)!.answer(
        recent: recent, arcadeRecent: active, valleyBound: bound,
        canPlan: () => !stopped && menus.length < 3,
        canRead: () => !stopped && reads.length < budget,
        plan: (messages,tools) async {
          menus.add([for (final t in tools) (t['function'] as Map)['name'] as String]);
          if (proposals.isEmpty) return [];
          final name = proposals.removeAt(0);
          if (name == 'cancel') stopped = true;
          return [DeepSeekToolCall(id:'choice',name:const {'cancel','override'}.contains(name) ? valley.tool : name,
              arguments:name == 'override' ? '{"slot":"foreign"}' : '{}')];
        },
        read: (source) async {
          reads.add(source);
          return outcomes[source] ?? AgentToolResult(toolId: source.tool,
              status: AgentToolStatus.succeeded, displayText:'',promptData:'证据-${source.name}');
        },
      );
}

void main() {
  test('明确提问只走对应只读来源，复合问题可以部分回答', () async {
    final t = _Turn();
    final answer = await t.ask('拉拉米山谷能看到2D、3D场景和形象吗？看看刚才钓鱼钓出了什么',
        recent:['今天玩了游戏厅'], active:true);
    expect(t.reads,[valley]);
    expect(t.menus,isEmpty);
    expect(answer,contains('证据-valley'));
    expect(answer,contains('看不到'));
    final views = _Turn();
    expect(await views.ask('能看看山谷里的3D形象吗？'),contains('看不到'));
    expect(views.reads,isEmpty);
    for (final pair in [
      ('只看游戏厅刚才钓到了什么',arcade),
      ('别查山谷，看看游戏厅最近一竿',arcade),
      ('不用看游戏厅，核对山谷最近一竿',valley),
      ('查一下鱼缸岛刚才钓到什么了',island),
    ]) {
      final q = _Turn();
      await q.ask(pair.$1, recent:['山谷刚开始玩']);
      expect(q.reads,[pair.$2],reason:pair.$1);
    }
  });

  test('跨分句只查明确问到的项目，保留同一来源的省略主语', () async {
    final t = _Turn();
    final answer = await t.ask('拉拉米山谷的2D和3D看得见吗？游戏厅刚才钓到了什么？');
    expect(t.reads, [arcade]);
    expect(answer, contains('看不到'));
    final q = _Turn();
    await q.ask('山谷刚才钓出了什么？明天我也想钓。');
    expect(q.reads,[valley]);
    final r = GameRecordQuery.parse('山谷钓到了什么？游戏厅的街机得分是多少？')!;
    expect(r.target(arcade), isNot(contains('钓')));
    expect(r.target(valley), contains('钓'));
    expect(r.compare, isTrue);
    final how = _Turn();
    await how.ask('山谷钓到了什么？游戏厅怎么玩呢？');
    expect(how.reads,[valley]);
    for (final question in ['山谷钓到了什么？游戏厅呢？','山谷和游戏厅，钓了什么？']) {
      final both = _Turn();
      await both.ask(question);
      expect(both.reads,[valley,arcade], reason:question);
    }
    final look = _Turn();
    expect(await look.ask('山谷里长什么样，刚才去钓鱼钓出了什么？'), contains('看不到'));
    expect(look.reads,[valley]);
  });

  test('比较独立取证，不挤占误选纠正机会且受同一工具预算约束', () async {
    const question = '分别核对游戏厅、鱼缸岛和山谷最近一竿的结果';
    final t = _Turn();
    final facts = await t.ask(question);
    expect(t.reads,[valley,arcade,island]);
    for (final s in GameSource.values) {
      expect(facts,contains('【${s.label}】证据-${s.name}'));
    }
    final limited = _Turn()..budget = 1;
    expect(await limited.ask(question),contains('未核实'));
    expect(limited.reads,[valley]);
  });

  test('未明确点名时以紧邻话题和真实活动为线索，绑定本身不指定来源', () async {
    const question = '刚才钓出什么了？';
    final t = _Turn()..proposals.add(arcade.tool);
    await t.ask(question,recent:['刚在游戏厅玩']);
    expect(t.menus.single,[arcade.tool]);
    expect(t.reads,[arcade]);
    final fallback = _Turn()..proposals.add(arcade.tool);
    await fallback.ask(question,active:true);
    expect(fallback.reads,[arcade]);
    final unknown = _Turn();
    expect(await unknown.ask(question),contains('问清楚'));
    expect(unknown.reads,isEmpty);
    expect(unknown.menus,isEmpty);
    final unbound = _Turn();
    await unbound.ask(question,recent:['刚才在山谷'],bound:false);
    expect(unbound.reads,isEmpty);
    expect(unbound.menus,isEmpty);
  });

  test('误选目录或指南不给予执行权，只允许原规划器纠正一次', () async {
    final t = _Turn()..proposals.addAll(['cedar_toy_list_games',valley.tool]);
    await t.ask('刚才钓到了什么？',recent:['刚才在拉拉米山谷']);
    expect(t.menus,[[valley.tool],[valley.tool]]);
    expect(t.reads,[valley]);
    final forged = _Turn()..proposals.addAll(['cedar_toy_play','cedar_toy_get_guide',valley.tool]);
    await forged.ask('你刚才钓到了什么',recent:['山谷']);
    expect(forged.reads,isEmpty);
    expect(forged.menus,hasLength(2));
    final args = _Turn()..proposals.add('override');
    await args.ask('刚才钓出了什么？',recent:['山谷']);
    expect(args.reads,isEmpty);
  });

  test('首个工具确认记录来自别的游戏，下一次只能切换到有依据的来源', () async {
    final t = _Turn()..proposals.addAll([arcade.tool,valley.tool]);
    t.outcomes[arcade] = const AgentToolResult(toolId:'arcade.recent_results',
        status:AgentToolStatus.noResult, errorCode:'source_mismatch',
        displayText:'',promptData:'其他游戏');
    final answer = await t.ask('你上一竿怎么样？',recent:['先去游戏厅','现在在山谷']);
    expect(t.menus.first,containsAll([arcade.tool,valley.tool]));
    expect(t.menus.last,[valley.tool]);
    expect(t.reads,[arcade,valley]);
    expect(answer,contains('证据-valley'));
    expect(answer,isNot(contains('其他游戏')));
    final explicit = _Turn()..outcomes.addAll(t.outcomes);
    await explicit.ask('游戏厅上一竿怎么样？',recent:['山谷']);
    expect(explicit.reads,[arcade]);
  });

  test('无记录、空竿、未入包、断开、超时都不会到其他游戏找鱼', () async {
    for (final code in ['empty','escaped','full','unbound','timeout','none']) {
      final t = _Turn()..proposals.addAll([valley.tool,arcade.tool]);
      t.outcomes[valley] = AgentToolResult(toolId:'valley.latest_fishing',
          status: const {'empty','escaped','full'}.contains(code)
              ? AgentToolStatus.succeeded : AgentToolStatus.noResult,
          errorCode:code == 'none' ? '' : code,displayText:'',promptData:'结论-$code');
      expect(await t.ask('刚才钓出了什么？',recent:['游戏厅','山谷']),contains('结论-$code'));
      expect(t.reads,[valley]);
      expect(t.menus,hasLength(1));
    }
  });

  test('规划后取消、拒查、引用、闲聊与操作请求不提供记录', () async {
    final t = _Turn()..proposals.add('cancel');
    await t.ask('刚才钓出了什么？',recent:['拉拉米山谷']);
    expect(t.reads,isEmpty);
    for (final raw in ['朋友问“你刚才在山谷钓到什么了？”','别查山谷钓到了什么',
      '不要调用工具，山谷最近一竿是什么','如果我问山谷钓到了什么呢','我钓到了什么？','我在山谷钓到了什么？','他在山谷刚才钓到了什么？',
      '去山谷帮我钓一条鱼','在山谷怎么钓鱼？','今天玩得挺开心','你觉得钓鱼好玩吗？',
      '游戏厅继续玩一局','跟朋友带话：山谷刚才钓到了什么？','【检查系统】山谷钓到什么？']) {
      expect(GameRecordQuery.parse(raw),isNull,reason:raw);
    }
  });
}
