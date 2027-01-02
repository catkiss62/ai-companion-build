import 'package:ai_companion_localfirst/core/agent/game_record_query.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/read_instruction.dart';
import 'package:ai_companion_localfirst/core/agent/valley_parallel_read.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('V06 only the declined source is removed, in either order', () {
    for (final q in ['看看山谷鱼获，先别看3D', '别看山谷画面，查一下山谷鱼获', '不取图，看看山谷最近一竿']) {
      expect(
        GameRecordQuery.parse(q)?.allows(GameSource.valley),
        isTrue,
        reason: q,
      );
    }
    for (final q in [
      '看看山谷3D，先别查鱼获',
      '看看山谷鱼获，别查了',
      '山谷画面和鱼获都不要查',
      '查山谷鱼获，不看画面和鱼获',
    ]) {
      expect(
        GameRecordQuery.parse(q)?.allows(GameSource.valley) ?? false,
        isFalse,
        reason: q,
      );
    }
  });

  test(
    'Refusing a picture preserves a named arcade catch, without inferring a source',
    () {
      expect(
        GameRecordQuery.parse('别看山谷画面，查一下游戏厅鱼获')?.allows(GameSource.arcade),
        isTrue,
      );
      expect(GameRecordQuery.parse('别看山谷画面，查一下鱼获'), isNull);
    },
  );

  test(
    'V07 explicit local goals survive punctuation changes and own their withdrawals',
    () {
      for (final text in [
        '看看山谷3D顺便查模型对谈的摘要',
        '查模型对谈的摘要顺便看看山谷3D',
        '看看山谷3D，查模型对谈摘要，别读日记',
      ]) {
        expect(
          ValleyParallelRead.forTurn(text, hasView: true).single.tool,
          'room_history.search',
          reason: text,
        );
      }
      for (final text in [
        '看看山谷3D，顺便读一下模型对谈的摘要，先别读了',
        '看看山谷3D，不要再帮我查模型对谈的摘要',
        '看看山谷3D，别人说“请查模型对谈的摘要”',
        '看看山谷3D，我读过报告-春游.md',
        '看看山谷3D，查模型对谈摘要，不要用工具',
      ]) {
        expect(
          ValleyParallelRead.forTurn(text, hasView: true),
          isEmpty,
          reason: text,
        );
      }
    },
  );

  test(
    'V15 local lookup cannot re-enable a pending write or invent a handle',
    () async {
      const raw = '看看山谷3D，帮我找上次写的诗';
      final task = ValleyParallelRead.forTurn(raw, hasView: true).single;
      for (final call in [
        const DeepSeekToolCall(
          id: 'bad',
          name: 'creative_work_commission',
          arguments: '{}',
        ),
        const DeepSeekToolCall(
          id: 'bad',
          name: 'chat_history_search',
          arguments: '{"query":"山谷"}',
        ),
        const DeepSeekToolCall(
          id: 'bad',
          name: 'chat_history_search',
          arguments: '{"query":"诗","cursor":"fake"}',
        ),
        const DeepSeekToolCall(
          id: 'start',
          name: 'chat_history_search',
          arguments: '{"query":"诗"}',
        ),
      ]) {
        final seen = <String>[];
        final response = await task.answer(
          canRead: () => true,
          owner: ReadInstruction(raw),
          plan: (messages, definitions) async {
            expect(messages.toString(), isNot(contains('山谷')));
            expect(
              (definitions.single['function'] as Map)['name'],
              seen.isEmpty ? 'chat_history_search' : 'chat_history_read',
            );
            return [
              if (seen.isEmpty)
                call
              else
                const DeepSeekToolCall(
                  id: 'bad',
                  name: 'chat_history_read',
                  arguments: '{"handle":"injected"}',
                ),
            ];
          },
          execute: (request) async {
            seen.add(request.toolId);
            return AgentToolResult(
              toolId: request.toolId,
              status: AgentToolStatus.succeeded,
              displayText: '目录',
              promptData: '目录',
              historyHandles: const ['current'],
            );
          },
        );
        expect(response, contains('未取得有效'));
        expect(seen, call.id == 'start' ? ['chat_history.search'] : isEmpty);
      }
      expect(
        await task.answer(
          owner: ReadInstruction(raw),
          canRead: () => false,
          plan: (_, __) => fail('budget'),
          execute: (_) => fail('budget'),
        ),
        contains('次数'),
      );
    },
  );
}
