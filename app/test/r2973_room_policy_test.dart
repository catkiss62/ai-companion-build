import 'package:ai_companion_localfirst/core/agent/ordinary_read_route.dart';
import 'package:ai_companion_localfirst/core/agent/read_instruction.dart';
import 'package:ai_companion_localfirst/core/agent/semantic_tool_route.dart';
import 'package:flutter_test/flutter_test.dart';

const _summary = SemanticToolRoute(
  kind: 'room',
  roomId: 'dialogue-a',
  roomKind: 'model_dialogue',
  view: 'summary',
  available: true,
  singleRead: true,
);

SemanticToolRoute _effective(String text, SemanticToolRoute hint) =>
    OrdinaryReadRoute.resolve(text, hint) ?? hint;

bool _canFinish(SemanticToolRoute route) => route.canFinishAfterSummary(
  succeeded: true,
  otherGoalsPending: false,
);

void main() {
  const original = '读刚结束的模型对谈，给我原话';

  test('R29.7.13 话题中的功能不撤销用户指定的摘要上限', () {
    const raw = '查看昨天讨论拍照功能的模型对谈，只要摘要，不要读原文';
    final wrong = SemanticToolRoute.decode({..._summary.toJson(), 'view': 'transcript'});
    final resolved = _effective(raw, wrong);
    expect(resolved.directPlan!.calls.single.arguments['view'], 'summary');
    expect(_effective(raw, const SemanticToolRoute(available:true)).discoveryPlan, isNotNull);
    expect(ReadInstruction('查看模型对谈，不要只读摘要，给我原话').roomView, 'transcript');
    expect(_effective('如果查看拍照功能的模型对谈，只要摘要呢？',
        const SemanticToolRoute(available:true)).needsTools, isFalse);
  });

  test('R29.7.7 排除原文不能把摘要升级成逐字稿，也不能反向排除用户要的原话', () {
    final wrong = SemanticToolRoute.decode({..._summary.toJson(), 'view': 'transcript'});
    for (final text in [
      '查看模型对谈摘要，不要读取原文',
      '查看模型对谈摘要，不要给我看原话',
      '查看模型对谈摘要不要读原文',
      '不要读取原文，查看模型对谈摘要',
      '不要读取原文，查看模型对谈',
      '查看模型对谈摘要，原话别发',
      '查看模型对谈摘要，原文不用看',
      '查看模型对谈，别查原话',
      '查看模型对谈摘要，不需要给我看逐字稿',
    ]) {
      final route = _effective(text, wrong);
      expect(route.directPlan?.calls.single.arguments['view'], 'summary', reason: text);
      expect(ReadInstruction(text).roomView, 'summary', reason: text);
    }
    for (final text in ['查看模型对谈，不要摘要，给我原话', '读模型对谈原文，不要只给摘要']) {
      expect(_effective(text, _summary).view, 'transcript', reason: text);
    }
    expect(_effective('别查模型对谈，改查普通聊天原文', wrong).directPlan, isNull);
    expect(_effective('不要读取模型对谈原文', wrong).directPlan, isNull);
    expect(ReadInstruction('不要读取原文').blocks('room_history.read'), isTrue);
    expect(ReadInstruction('查看模型对谈原话，工作区只读摘要').roomView, 'transcript');
    expect(ReadInstruction('工作区不要读取原文，查看模型对谈原话').roomView, 'transcript');
  });

  test('R29.7.3 已定位的模型对谈按本轮要求读原话，不能用摘要结束', () {
    final route = _effective(original, _summary);
    final call = route.directPlan!.calls.single;
    expect(call.toolId, 'room_history.read');
    expect(call.arguments['kind'], 'model_dialogue');
    expect(call.arguments['room_id'], 'dialogue-a');
    expect(call.arguments['view'], 'transcript');
    expect(_canFinish(route), isFalse);
    expect(_summary.view, 'summary');
  });

  test('R29.7.3 缺少目标、缺分类或指向沉浸房间时只查模型对谈目录', () {
    for (final hint in const [
      SemanticToolRoute(),
      SemanticToolRoute(available: true),
      SemanticToolRoute(kind: 'room', available: true, targetUncertain: true),
      SemanticToolRoute(
        kind: 'room',
        roomId: 'immersive-b',
        roomKind: 'immersive',
        available: true,
        singleRead: true,
      ),
    ]) {
      final route = _effective(original, hint);
      final reason = hint.toJson().toString();
      expect(route.directPlan, isNull, reason: reason);
      expect(route.discoveryPlan, isNotNull, reason: reason);
      final search = route.discoveryPlan!.calls.single;
      expect(search.toolId, 'room_history.search');
      expect(search.arguments['kind'], 'model_dialogue');
      expect(search.arguments.containsKey('room_id'), isFalse);
      expect(search.arguments.containsKey('handle'), isFalse);
      expect(_canFinish(route), isFalse);
    }
  });

  test('R29.7.3 明确只要已定位对谈的摘要时仍可一次完成', () {
    final route = _effective('查看刚结束的模型对谈，只要摘要', _summary);
    final call = route.directPlan!.calls.single;
    expect(call.toolId, 'room_history.read');
    expect(call.arguments['room_id'], 'dialogue-a');
    expect(call.arguments['view'], 'summary');
    expect(_canFinish(route), isTrue);
    expect(route.canFinishAfterSummary(
      succeeded: true,
      otherGoalsPending: true,
    ), isFalse);
  });

  test('R29.7.3 缓存与新判定缺少视图时都不能默认摘要已经满足用户', () {
    final cached = _summary.toJson()..remove('view');
    final decoded = SemanticToolRoute.decode(cached);
    final questions = SemanticToolQuestions(const {
      'r0': {'kind': 'model_dialogue', 'id': 'dialogue-a'},
    });
    final interpreted = questions.interpret(const {
      'tool_route': 'room',
      'tool_scope': 'single',
      'tool_room_target': 'r0',
    });
    for (final route in [decoded, interpreted]) {
      expect(route.roomId, 'dialogue-a');
      expect(_canFinish(route), isFalse);
      expect(_canFinish(SemanticToolRoute.decode(route.toJson())), isFalse);
    }
  });

  test('R29.7.3 多场对谈不得把第一场当成全部', () {
    for (final text in ['查看最近三场模型对谈摘要', '查看所有模型对谈摘要', '比较昨天和今天的模型对谈']) {
      final route = _effective(text, _summary);
      expect(route.directPlan, isNull, reason:text);
      expect(route.discoveryPlan!.calls.single.arguments['kind'], 'model_dialogue');
      expect(_canFinish(route), isFalse);
    }
    final mixed = _effective('查看模型对谈只要摘要，再查普通聊天原文', _summary);
    expect(mixed.view, 'summary');
    expect(_canFinish(mixed), isFalse);
  });

  test('R29.7.3 讨论界面与功能不发起历史查阅', () {
    expect(_effective('模型对谈的原话按钮放在哪里比较好？', _summary).directPlan, isNull);
    for (final text in ['模型对谈的功能应该怎么设计？', '模型对谈的原话按钮放在哪里比较好？',
        '新建模型对谈，主题是年度总结', '模型对谈的原话真经典']) {
      final route = _effective(text, const SemanticToolRoute(available: true));
      expect(route.directPlan, isNull, reason: text);
      expect(route.discoveryPlan, isNull, reason: text);
      expect(route.toolIds, isEmpty, reason: text);
    }
  });

  test('R29.7.3 有效空分类保留泛问的按需入口，明确命令或原话可纠正空分类', () {
    const none = SemanticToolRoute(available:true);
    expect(_effective('昨天模型对谈说了什么？', none).needsTools, isFalse);
    expect(_effective('查看昨天的模型对谈', none).discoveryPlan, isNotNull);
    final original = _effective('昨天模型对谈的原话是什么？', none);
    expect(original.view,'transcript');
    expect(original.discoveryPlan, isNotNull);
  });
}
