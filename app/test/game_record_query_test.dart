import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/game_record_query.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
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
      bool active = false, bool bound = true, GameRecordQuery? resolved}) =>
      (resolved ?? GameRecordQuery.parse(query)!).answer(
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
  final now = DateTime.utc(2026,12,29,13);
  ChatMessage line(String text, int n, {String role='user'}) => ChatMessage(
    id:'line-$n', content:text, role:role, createdAt:now.add(Duration(minutes:n)));
  List<ChatMessage> pair(String text,int n) => [
    line(text,n),line('收到。',n+1,role:'assistant')];
  const question = '拉拉米山谷里的3D场景看得到吗？去看看刚才钓到了什么？';
  test('R29.7.13 拒读不能被上轮鱼获、错误预判或再次核对恢复', () async {
    final prior = pair('核对山谷最近一竿', 0);
    for (final raw in ['别核对山谷最近一竿', '别核对山谷刚才那一竿',
        '别查山谷最近一竿', '不要核对山谷最近一竿', '山谷最近一竿，别核对',
        '核对山谷最近一竿，算了，别核对了']) {
      final user = line(raw, 2);
      for (final hint in [false, true]) {
        expect(GameRecordQuery.forTurn(user, prior, recordHint: hint), isNull, reason: raw);
      }
      expect(GameRecordQuery.forTurn(line('再核对一次', 4), [...prior, ...pair(raw, 2)]),
          isNull, reason: raw);
    }
    final turn = _Turn()..proposals.add(valley.tool);
    final answer = await turn.ask('你刚才钓到什么了？', recent: ['别核对山谷最近一竿']);
    expect(turn.menus, isEmpty);
    expect(turn.reads, isEmpty);
    expect(answer, isNot(contains('证据-valley')));
  });

  test('R29.7.13 排除山谷仍可明确核对游戏厅，引用不构成本轮拒绝', () async {
    final prior = pair('核对山谷最近一竿', 0);
    for (final raw in ['别核对山谷最近一竿，只查游戏厅最近一竿',
        '核对游戏厅鱼获，别核对山谷最近一竿', '别核对山谷，查游戏厅']) {
      final query = GameRecordQuery.forTurn(line(raw, 2), prior, recordHint: true)!;
      expect(query.excluded, {valley}, reason: raw);
      expect(query.allows(valley), isFalse);
      final turn = _Turn()..proposals.add(valley.tool);
      final answer = await turn.ask(raw, resolved: query, recent: ['山谷'], active: true);
      expect(turn.reads, [arcade], reason: raw);
      expect(answer, contains('证据-arcade'));
      expect(answer, isNot(contains('证据-valley')));
    }
    final compare = _Turn();
    final answer = await compare.ask('别核对山谷最近一竿，分别核对游戏厅和鱼缸岛最近一竿');
    expect(compare.reads, unorderedEquals([arcade, island]));
    expect(answer, contains('证据-arcade'));
    expect(answer, contains('证据-island'));
    expect(answer, isNot(contains('证据-valley')));
    final quoted = _Turn();
    await quoted.ask('她说「别核对山谷最近一竿」，现在请核对山谷最近一竿');
    expect(quoted.reads, [valley]);
  });

  test('R29.7.7 省略问号和“下”的明确查询，仍只读点名的游戏', () async {
    for (final (raw, source) in const [
      ('帮我查山谷最新鱼获', valley),
      ('查山谷最近一竿', valley),
      ('请查游戏厅最近一竿', arcade),
      ('查一下鱼缸岛最新鱼获', island),
      ('你在山谷去钓鱼了，结果怎么样？', valley),
    ]) {
      final turn = _Turn();
      await turn.ask(raw, recent: ['游戏厅、鱼缸岛、山谷'], active: true);
      expect(turn.reads, [source], reason: raw);
      expect(turn.menus, isEmpty, reason: raw);
    }
    const past = '刚才你去钓鱼，钓到了什么？';
    final unknown = _Turn();
    expect(await unknown.ask(past), contains('问清楚'));
    expect(unknown.reads, isEmpty);
    final withContext = _Turn()..proposals.add(arcade.tool);
    await withContext.ask(past, recent: ['刚才在游戏厅玩']);
    expect(withContext.reads, [arcade]);
    expect(withContext.menus.single, [arcade.tool]);
  });

  test('R29.7.7 两个来源按语义纠正，可先肯定也可先排除', () async {
    final prior = pair('游戏厅刚才钓到了什么？', 0);
    for (final raw in ['我说的是山谷，不是鱼缸岛', '查错了，不是鱼缸岛，是山谷',
        '不是鱼缸岛，是山谷', '查错了，是山谷，不是鱼缸岛']) {
      final user = line(raw, 2);
      expect(GameRecordQuery.forTurn(user, [], recordHint: true), isNull);
      expect(GameRecordQuery.forTurn(user, pair('今天吃什么？', 0)), isNull);
      final query = GameRecordQuery.forTurn(user, prior)!;
      expect(query.named, {valley}, reason: raw);
      expect(query.excluded, {island}, reason: raw);
      expect(query.sameEvidence(user, prior), isTrue);
      final turn = _Turn();
      await turn.ask(raw, resolved: query, active: true);
      expect(turn.reads, [valley]);
      expect(turn.menus, isEmpty);
    }
    for (final raw in ['我说的是山谷，不是山谷', '查错了，不是游戏厅，不是山谷',
        '我说的是山谷，不是鱼缸岛，算了', '查错了，去山谷钓鱼，不是鱼缸岛',
        '她说的是山谷，不是鱼缸岛', '是山谷，是游戏厅', '查错了，不是鱼缸岛']) {
      expect(GameRecordQuery.forTurn(line(raw, 2), prior, recordHint: true),
          isNull, reason: raw);
    }
  });

  test('R29.7.7 陈述、转述、否定和真实行动不可借“查”或过去式读档', () {
    for (final raw in ['我查山谷最新鱼获', '已经查山谷最近一竿', '别查山谷最近一竿',
        '她说“查山谷最近一竿”', '不用工具，查山谷最新鱼获', '查@好友最新鱼获',
        '去钓鱼，钓到了什么？', '刚才你去钓鱼，钓鱼好玩吗？',
        '刚才你去钓鱼，结果鱼缸岛晚餐怎么样？',
        '你在山谷去钓鱼，结果怎么样？', '我刚才去钓鱼，钓到了什么？',
        '你刚才去钓鱼了，去钓鱼给我看看钓到了什么？',
        '刚才你去钓鱼，帮我钓一条看看结果怎么样？']) {
      expect(GameRecordQuery.parse(raw), isNull, reason: raw);
    }
  });

  test('R29.7.2 本轮原文与来源分开，连续重查不被助手提到的岛或游戏厅劫走', () async {
    final prior = [line(question,0),line('先确定绑定，鱼缸岛和游戏厅也有钓鱼。',1,role:'assistant')];
    for (final text in ['好，再去查查','是查山谷的','是查拉拉米山谷']) {
      final user = line(text,prior.length);
      final q = GameRecordQuery.forTurn(user,prior)!;
      expect(q.text,text);
      expect(q.named,{valley});
      expect(q.allows(valley),isTrue);
      expect(q.allows(arcade),isFalse);
      expect(q.allows(island),isFalse);
      expect(q.unsupported,isFalse);
      expect(q.sameEvidence(user,prior),isTrue);
      expect(q.sameEvidence(user,prior.skip(1).toList()),isFalse);
      expect(q.sameEvidence(line(text,30),prior),isFalse);
      prior.add(user);
      prior.add(line('再试一次。',prior.length,role:'assistant'));
    }
  });
  test('R29.7.2 只改查询来源，明确纠正优先且保留钓鱼范围', () {
    final prior = pair(question,0);
    for (final correction in [('我说的是游戏厅',arcade),('不是山谷，是鱼缸岛',island),
        ('是查「拉拉米山谷」的',valley),('那游戏厅呢？',arcade),
        ('查的是山谷',valley),('不是鱼缸岛，我是说山谷',valley),
        ('不是游戏厅，只查山谷',valley)]) {
      final q = GameRecordQuery.forTurn(line(correction.$1,2),prior)!;
      expect(q.named,{correction.$2},reason:correction.$1);
      expect(q.target(correction.$2),contains('鱼获'));
    }
    final follow = GameRecordQuery.forTurn(line('再查一遍',4),
      [...prior,...pair('是查游戏厅的',2)])!;
    expect(follow.named,{arcade});
    expect(follow.target(arcade),contains('鱼获'));
    expect(GameRecordQuery.forTurn(line('游戏厅刚才钓到了什么？',1),prior)!.named,{arcade});
  });
  test('R29.7.2 不能跨越否定、非查询、无关用户、过期或仅助手提供的历史', () {
    final retry = line('再查查',5);
    for (final previous in <List<ChatMessage>>[
      [],[line(question,1,role:'assistant')],pair(question,-121),
      [line(question,1)], [...pair(question,0),line('是查游戏厅的',2)],
      [...pair(question,0),...pair('先聊晚餐',2)],
      [...pair(question,0),...pair('不用了',2)],
      pair('去山谷帮我钓鱼',1),pair('山谷3D什么样？',1),
      pair('别查山谷最近一竿',1),pair('假如我问山谷最近一竿呢？',1),
      pair('帮我转告朋友“山谷钓到了什么？”',1),
    ]) {
      expect(GameRecordQuery.forTurn(retry,previous),isNull);
    }
    for (final s in ['别再查了','「再去查查」','如果再查查呢','她说是查山谷的',
        '去鱼缸岛书店看看','帮我给她带话：是查山谷的','游戏厅继续玩','现在去钓鱼',
        '去鱼缸岛','再去鱼缸岛','你去鱼缸岛','去游戏厅','不是鱼缸岛',
        '再查查相册','山谷','刚才聊得很开心','不用工具，查一下山谷']) {
      expect(GameRecordQuery.forTurn(line(s,2),pair(question,0)),isNull,reason:s);
    }
  });

  test('R29.7.2 只取原问题紧邻的用户话题，不扩大范围或采用助手猜测', () async {
    final user = line('再查查刚才那条',8);
    final query = pair('刚才钓到了什么？',6);
    final old = GameRecordQuery.forTurn(user,[
      ...pair('鱼缸岛的甜品不错',0),...pair('今天冷吗',2),...pair('晚饭吃了吗',4),...query])!;
    final noHint = _Turn()..proposals.add(island.tool);
    await noHint.ask(user.content,resolved:old,recent:['鱼缸岛','小鲸鱼：游戏厅吧']);
    expect(noHint.menus,isEmpty);
    expect(noHint.reads,isEmpty);
    final near = GameRecordQuery.forTurn(user,[...pair('刚刚打开了山谷',4),...query])!;
    expect(near.sameEvidence(user,query),isFalse);
    final confirmed = _Turn()..proposals.add(valley.tool);
    await confirmed.ask(user.content,resolved:near,recent:['小鲸鱼：游戏厅吧']);
    expect(confirmed.menus.single,[valley.tool]);
    expect(confirmed.reads,[valley]);
  });

  test('R29.7.2 重查具体战绩保留项目名，不能错当鱼获', () {
    final prior = pair('查一下游戏厅的21点游戏战绩',0);
    final q = GameRecordQuery.forTurn(line('再查查',2),prior)!;
    expect(q.named,{arcade});
    expect(q.target(arcade),contains('21点'));
    expect(q.fishing,isFalse);
    expect(GameRecordQuery.forTurn(line('是查山谷的',2),prior),isNull);
  });

  test('R29.7.2 弱提示必须有先前问题和 Agent 确认，可拒绝或纠错一次', () async {
    final prior = pair('拉拉米山谷最近一竿是什么？',0);
    final user = line('麻烦再认真核实一下刚才的结果',2);
    expect(GameRecordQuery.forTurn(user,prior),isNull);
    expect(GameRecordQuery.forTurn(user,[],recordHint:true),isNull);
    final q = GameRecordQuery.forTurn(user,prior,recordHint:true)!;
    expect(q.needsReview,isTrue);
    final declined = _Turn();
    await declined.ask(user.content,resolved:q);
    expect(declined.menus.single,[valley.tool]);
    expect(declined.reads,isEmpty);
    final checked = _Turn()..proposals.addAll([arcade.tool,valley.tool]);
    await checked.ask(user.content,resolved:q,active:true);
    expect(checked.menus.length,2);
    expect(checked.reads,[valley]);
  });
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
