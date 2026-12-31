import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_planner.dart';
import 'package:ai_companion_localfirst/core/agent/game_record_query.dart';
import 'package:ai_companion_localfirst/core/agent/valley_fishing_tool.dart';
import 'package:ai_companion_localfirst/core/memory/valley_memory_origin.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/core/self/dream_contract.dart';
import 'package:flutter_test/flutter_test.dart';

import 'valley_fishing_test.dart' show Device;

void main() {
  Future<bool> current() async => true;

  test('R29.9.1 询问界面、能力或拒读时，误选工具也不读取游戏正文', () async {
    final d = Device();
    await d.bind();
    final before = d.reads;
    for (final question in [
      '山谷的日记界面长什么样？',
      '山谷的聊天界面长什么样？',
      '山谷的3D画面里有聊天气泡吗？',
      '山谷的日记页面会显示鱼获吗？',
      '山谷的聊天框在哪里？',
      '你能读山谷日记吗？',
      '你能读山谷日记里关于鱼获的内容吗？',
      '别读山谷日记',
    ]) {
      expect(await AgentToolPlanner.valleyForTurn(question, d.link, selected: true),
          isNull, reason: question);
      for (final run in [ValleyFishingTool.runFacts, ValleyFishingTool.run]) {
        final result = await run(d.link, question, current);
        expect(result.status, AgentToolStatus.blocked, reason: question);
        expect(result.promptData, isNot(contains('灯塔橙花')));
        expect(result.promptData, isNot(contains('鲫鱼')));
      }
    }
    expect(d.factReads, isEmpty);
    expect(d.reads, before);
  });

  test('R29.9.1 混问独立来源，日记或聊天里的鱼获不附带山谷一竿', () async {
    final d = Device();
    await d.bind();
    final before = d.reads;
    for (final (question, topic) in [
      ('山谷日记里有没有提到鱼获？游戏厅刚才钓到了什么？', 'diary'),
      ('游戏厅刚才钓到了什么？山谷聊天里有没有提到鱼获？', 'chat'),
    ]) {
      d.factReads.clear();
      final query = GameRecordQuery.parse(question)!;
      expect(query.valleyCast, isFalse);
      expect(query.valleyTopics, {topic});
      expect(query.allows(GameSource.arcade), isTrue);
      expect(query.compare, isTrue);
      final result = await ValleyFishingTool.runFacts(d.link, question, current);
      expect(result.status, AgentToolStatus.succeeded);
      expect(result.promptData, contains('灯塔橙花'));
      expect(result.promptData, isNot(contains('鲫鱼')));
      expect(d.factReads, [topic]);
      expect(d.reads, before);
    }
  });

  test('R29.9.1 界面问题不丢掉独立查询，明确联查及同范围重试仍可用', () async {
    final d = Device();
    await d.bind();
    final before = d.reads;
    const mixed = '山谷的3D聊天气泡能看到吗？看看日记';
    final diary = await ValleyFishingTool.runFacts(d.link, mixed, current);
    expect(diary.status, AgentToolStatus.succeeded);
    expect(d.factReads, ['diary']);
    expect(d.reads, before);
    expect(GameRecordQuery.parse('能查一下山谷刚才钓到了什么吗？')!.valleyCast, isTrue);
    expect(GameRecordQuery.parse('刚才你钓到了什么？')!.valleyCast, isTrue);
    const joined = '看看山谷日记，最近一竿钓到了什么？';
    ChatMessage line(String text, int n, {String role = 'user'}) => ChatMessage(
        id: 'q$n', content: text, role: role, createdAt: DateTime.utc(2026, 12, 31, 8, n));
    final retry = GameRecordQuery.forTurn(line('再查一下', 2), [
      line(joined, 0), line('查过了', 1, role: 'assistant'),
    ])!;
    expect(retry.valleyCast, isTrue);
    expect(retry.valleyTopics, {'diary'});
    final result = await ValleyFishingTool.runFacts(d.link, retry.text, current, retry: retry);
    expect(result.promptData, contains('灯塔橙花'));
    expect(result.promptData, contains('鲫鱼'));
    expect(d.reads, before + 1);
  });

  const ledger = '第2天 07:40 本人账本支出75G，账目说明「买了 草莓种子×1（75G）」';
  for (final game in ['花了75G买了草莓种子', '在拉拉米山谷买了草莓种子']) {
    test('R29.9.1 $game 不给同轮买鸡蛋的日常分句附加山谷来源', () {
      const dinner = '晚饭你买了鸡蛋';
      final answer = '$game，$dinner。';
      final facts = ValleyMemoryOrigin.factClauses(answer, [ledger]);
      expect(facts, hasLength(1));
      final wire = const WorldBookTurnContext().encode(verifiedFacts: facts);
      expect(ValleyMemoryOrigin.original(dinner, wire), isFalse);
      final excerpt = ValleyMemoryOrigin.ordinaryExcerpt(answer, wire,
          matchesTopic: (part) => part.contains('晚饭'));
      expect(excerpt, contains(dinner));
      expect(excerpt, isNot(contains('草莓')));
      final dream = DreamSource(id: 'msg', kind: 'assistant_text', at: 1,
          text: answer, valleyFacts: facts);
      expect(dream.valleyEvidence('草莓种子'), isTrue);
      expect(dream.valleyEvidence('鸡蛋'), isFalse);
      final origin = ValleyMemoryOrigin.forTurn('花了多少？', answer,
          verifiedCast: false, facts: facts);
      expect(origin.confirmed([
        {'kind': 'shared_experience', 'content': game},
        {'kind': 'shared_experience', 'content': dinner},
      ]), [0]);
    });
  }

  test('R29.9.1 通用动作和金额片段不作凭据，具体名称和完整数额可保留', () {
    expect(ValleyMemoryOrigin.factClauses('送了鸡蛋', ['送了草莓']), isEmpty);
    expect(ValleyMemoryOrigin.factClauses('花了175G', [ledger]), isEmpty);
    expect(ValleyMemoryOrigin.factClauses('花了75G', [ledger]), hasLength(1));
    expect(ValleyMemoryOrigin.factClauses('鲫鱼。', ['钓到了一条鲫鱼']), hasLength(1));
  });
}
