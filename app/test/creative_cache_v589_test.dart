import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/thinking_tool_history.dart';
import 'package:ai_companion_localfirst/core/creative/creative_workspace.dart';
import 'package:flutter_test/flutter_test.dart';

const _work = {
  'origin': 'commission',
  'original_request': '制作一张可以打开的卡片',
  'brief': '点一下显示祝福',
  'interaction': 'local',
};

List<Map<String, Object?>> _request(Map<String, dynamic> state) =>
    ThinkingToolHistory.prepare(
      CreativeWorkspace.messages(state, _work),
      thinking: true,
      toolsOffered: true,
    );

Map _payload(Map message) => jsonDecode(message['content'] as String) as Map;

List<Map<String, Object?>> _turn(String id, String tool, Map result) => [
  {
    'role': 'assistant',
    'content': '',
    'reasoning_content': '检查上一轮结果',
    'tool_calls': [
      {
        'id': id,
        'type': 'function',
        'function': {'name': tool, 'arguments': '{}'},
      },
    ],
  },
  {'role': 'tool', 'tool_call_id': id, 'content': jsonEncode(result)},
];

void main() {
  test(
    'prefix includes completed exchanges and the latest snapshot stays off disk',
    () {
      final state = CreativeWorkspace.create('card', 'request');
      final first = _request(state);
      expect(_payload(first[1])['original_request'], _work['original_request']);
      expect(_payload(first.last)['files'], isEmpty);

      final plan = {'plan': '打开时显示祝福'};
      state['plan'] = plan;
      final planned = _turn('a', 'work_plan', {'ok': true, 'saved_plan': plan});
      state['history'] = planned;
      final before = _request(state);
      expect(before.take(2), first.take(2));
      expect(_payload(before.last)['saved_plan'], plan);
      expect(_payload(before.last)['workspace_snapshot']['files'], isEmpty);

      // Recreate the worker's next turn from the checkpoint, not the wire copy.
      final restored = jsonDecode(jsonEncode(state)) as Map<String, dynamic>;
      restored['files'] = {'index.html': '<button>打开</button>'};
      restored['history'].addAll(
        _turn('b', 'work_write', {'ok': true, 'saved': true}),
      );
      final saved = jsonEncode(restored);
      final next = _request(restored);
      final stable = jsonEncode(before).split(r',\"workspace_snapshot\"').first;
      expect(stable, contains('work_plan'));
      expect(jsonEncode(next), startsWith(stable));
      expect(next.sublist(2, 4), planned);
      expect(next.last['role'], 'tool');
      expect(next.last['tool_call_id'], 'b');
      final result = _payload(next.last);
      expect(result['saved'], true);
      expect(
        result['workspace_snapshot']['files'],
        CreativeWorkspace.manifest(restored),
      );
      expect(jsonEncode(restored), saved);
      expect(saved, isNot(contains('workspace_snapshot')));
    },
  );

  test(
    'one current snapshot follows multi-tool results, including failure on recovery',
    () {
      final state = CreativeWorkspace.create('card', 'request');
      final read = _turn('read', 'work_read', {'ok': true, 'content': 'body'});
      final patch = _turn('fix', 'work_patch', {
        'ok': false,
        'error': 'hash changed',
      });
      (read.first['tool_calls'] as List).addAll(
        patch.first['tool_calls'] as List,
      );
      state['history'] = [...read, patch.last];
      state['recovery'] = '重开后重新试玩';
      state['feedback'] = [
        {'ok': false, 'tool': 'work_patch'},
      ];
      state['verification'] = {'ok': false, 'cover': 'raw-cover'};
      final review = {'request_id': 'r', 'hash': 'v1', 'status': 'done'};
      state['visual_review'] = {...review, 'advice': 'raw-review'};
      final messages = _request(state);
      expect(messages.map((m) => m['role']), [
        'system',
        'user',
        'assistant',
        'tool',
        'tool',
      ]);
      expect(messages[2]['reasoning_content'], read.first['reasoning_content']);
      expect(messages[3], read.last);
      expect(messages.last['tool_call_id'], 'fix');
      final result = _payload(messages.last);
      expect(result['ok'], false);
      expect(result['error'], 'hash changed');
      final current = result['workspace_snapshot'] as Map;
      expect(current['recovery'], state['recovery']);
      expect(current['last_feedback'], state['feedback']);
      expect(current['verification'], {'ok': false});
      expect(current['visual_review'], review);
      expect(jsonEncode(messages), isNot(contains('raw-')));
    },
  );

  test(
    'compaction respects pending tools and retains a fresh standalone snapshot',
    () {
      final state = CreativeWorkspace.create('card', 'request');
      state['history'] = [
        for (var i = 0; i < 10; i++) ..._turn('t$i', 'work_read', {'ok': true}),
      ];
      state['files'] = {'style.css': 'body{}'};
      state['feedback'] = [
        {'ok': true, 'tool': 'work_read'},
      ];
      state['pending'] = [
        {'id': 't10', 'name': 'work_read', 'arguments': '{}'},
      ];
      CreativeWorkspace.compact(state);
      expect(state['history'], hasLength(20));
      state['pending'] = [];
      CreativeWorkspace.compact(state);
      final messages = _request(state);
      expect(messages.map((m) => m['role']), ['system', 'user', 'user']);
      expect(_payload(messages.last)['last_feedback'], state['feedback']);
      expect(
        _payload(messages.last)['files'],
        CreativeWorkspace.manifest(state),
      );
    },
  );
}
