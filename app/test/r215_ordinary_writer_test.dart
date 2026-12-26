import 'dart:convert';

import 'package:ai_companion_localfirst/core/grounding/prompt_history_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/personality/form_context_snapshot.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Row = Map<String, Object?>;

ChatMessage _turn(int id, String role, String text, {bool proactive = false,
    String form = 'normal'}) => ChatMessage(
  id: 'fixture-$id', role: role, content: text,
  createdAt: DateTime(2026, 1, 1, 9, id), isProactive: proactive,
  formContextJson: FormContextSnapshot(form: form).encode(),
);

_Row _notice(String text) => {'role': 'system', 'content': text};

List<_Row> _writer(List<_Row> rows, _Row current, List<ChatMessage> recent) =>
    PromptHistoryPolicy.ordinaryWriterPrefix(rows,
      currentUser: current, recent: recent, currentForm: 'normal');

void main() {
  final recent = [
    _turn(1, 'user', '两朵'),
    _turn(2, 'assistant', '「好。」'),
    _turn(3, 'user', '画完了'),
    _turn(4, 'assistant', '「画了几朵？」'),
    _turn(5, 'user', '两朵'),
  ];

  test('one pair and short answer end the writer copy, even on retry', () {
    final history = PromptHistoryPolicy.userTurnHistory(recent);
    final stable = [_notice('固定规则'), ...history.take(2)];
    final before = [_notice('旧记录'), _notice('当前形态')];
    final after = [_notice('能力说明'), _notice('回答对象'), _notice('表情候选')];
    for (final retry in [false, true]) {
      final extras = [...after, if (retry) _notice('纠正')];
      final rows = List<_Row>.unmodifiable([
        ...stable, ...history.getRange(2, 4), ...before, history.last, ...extras,
      ]);
      final original = jsonEncode(rows);
      final result = _writer(rows, history.last, recent);
      expect(result, orderedEquals([...stable, ...before, ...extras, ...history.skip(2)]));
      expect(result.last, same(history.last));
      expect(result.where((m) => m['role'] != 'system'), orderedEquals(history));
      expect(result.length, rows.length);
      for (final row in rows) {
        expect(result.where((m) => identical(m, row)), hasLength(1));
      }
      expect(jsonEncode(rows), original);
      expect(_writer(result, history.last, recent), orderedEquals(result));
    }
  });

  test('first message and incomplete, proactive or changed-form history stay separate', () {
    for (final old in [
      <ChatMessage>[],
      [recent[2]],
      [recent[2], _turn(4, 'assistant', '「你好」', proactive: true)],
      [recent[2], _turn(4, 'assistant', '「你好」', form: 'q')],
    ]) {
      final turns = [...old, recent.last];
      final history = PromptHistoryPolicy.userTurnHistory(turns);
      final prior = history.take(history.length - 1);
      final before = _notice('当前形态');
      final after = _notice('表情候选');
      final rows = [...prior, before, history.last, after];
      expect(_writer(rows, history.last, turns),
          orderedEquals([...prior, before, after, history.last]));
    }
  });

  test('stale anchors and tool protocols are never reassembled', () {
    final history = PromptHistoryPolicy.userTurnHistory(recent);
    final rows = [...history, _notice('规则')];
    expect(_writer(rows, {...history.last}, recent), same(rows));
    expect(_writer(rows, history.first, recent), same(rows));
    final call = <String, Object?>{'role': 'assistant', 'tool_calls': [
      {'id': 'call'},
    ]};
    final receipt = <String, Object?>{'role': 'tool', 'tool_call_id': 'call'};
    for (final payload in [
      [...rows, call, receipt, _notice('核对结果')],
      [call, receipt, ...rows],
      [...rows, <String, Object?>{'role': 'user', 'content': '内部任务'}],
    ]) {
      expect(_writer(payload, history.last, recent), same(payload));
    }
  });
}
