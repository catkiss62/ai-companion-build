import 'dart:convert';

import 'package:ai_companion_localfirst/core/mcp/cedar_execution_repair.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_game_protocol.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_solo_choice.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 12, 22, 15);
  CedarGameEvent event(String command, String summary,
      {String kind = 'outcome', String action = 'cmd'}) =>
      CedarGameEvent(
        id: command, action: action, kind: kind, createdAt: now,
        inputJson: jsonEncode({'command': command}), summary: summary,
        readOnly: false,
      );
  CedarGameSession session(List<CedarGameEvent> history) => CedarGameSession(
    id: 'solo', gameId: 'arcade', mode: CedarParticipationMode.solo,
    phase: CedarActivityPhase.active, updatedAt: now, guideComplete: true,
    guide: 'cmd chips winnings help', lastOutcome: history.last.summary,
    events: history,
  );
  bool canLeave(CedarGameSession game) => CedarSoloChoice.atBreak(
      CedarToyActivityState(activeGameId: game.gameId, updatedAt: now,
          sessions: {game.gameId: game}));
  final unknown = event('winnings',
      jsonEncode({'text': "不认识「winnings」。试试 cmd('help')。"}), kind: 'failure');
  final chips = event('chips', '筹码 700 ｜ winnings 80');
  final changed = event('', '新指南', kind: 'guide', action: 'guide_changed');

  test('only protocol feedback triggers a bounded recheck and evidence expires', () {
    expect(CedarActionFeedback.unknownCommand('我不认识「小王」。'), isFalse);
    expect(CedarActionFeedback.unknownCommand('不认识「阿福」。试试打个招呼。'), isFalse);
    expect(CedarActionFeedback.unknownCommand('unknown command: old'), isTrue);
    final current = session([unknown]);
    expect(CedarExecutionRepair.needsGuideCheck(current, now), isTrue);
    for (final blocked in [
      current.copyWith(nextActor: 'wait'),
      current.copyWith(continuationAction: 'poll'),
      current.copyWith(continuationWaitScope: 'write_reconcile_once'),
      session([unknown, changed]), session([unknown, unknown]),
    ]) {
      expect(CedarExecutionRepair.needsGuideCheck(blocked, now), isFalse);
    }
    final known = session([unknown, chips]);
    expect(CedarExecutionRepair.prompt(known, now: now), contains('chips 已实际返回'));
    expect(CedarExecutionRepair.prompt(current, now: now), isNot(contains('chips 已实际返回')));
    expect(CedarExecutionRepair.prompt(known, now: now.add(const Duration(hours: 1))),
        isNot(contains('recent_command_feedback')));
    final revised = session([unknown, chips, changed]);
    expect(CedarExecutionRepair.latestQuery(revised), isNull);
    expect(CedarExecutionRepair.prompt(revised, now: now), isNot(contains('recent_command_feedback')));
    expect(CedarExecutionRepair.parameterFailures(known), hasLength(1));
    expect(CedarExecutionRepair.parameterFailures(revised), isEmpty);
    expect(CedarExecutionRepair.issue(session([unknown, unknown]), 'cmd',
        {'command': 'chips'}), isEmpty);
  });

  test('do not repeat long prize pages in repair context', () {
    String prizeResult(List<CedarGameEvent> events) {
      final prompt = CedarExecutionRepair.prompt(session(events), now: now);
      final payload = jsonDecode(prompt.substring(prompt.indexOf('{'), prompt.indexOf('\n'))) as Map;
      final rows = payload['last_verified_queries'] as List;
      final prize = rows.singleWhere((row) => row['input'] == '{"command":"prize browse"}');
      return prize['result'] as String;
    }
    final page = event('prize browse', '奖柜${'物品' * 1300}尾部额度');
    expect(prizeResult([page]), '见本局 last_outcome');
    final earlier = prizeResult([page, chips]);
    expect(earlier, startsWith('奖柜'));
    expect(earlier, endsWith('尾部额度'));
    expect(earlier.length, lessThanOrEqualTo(600));
  });

  test('a stall can offer a local break only after a confirmed settlement', () {
    final settled = event('bj stand', '第3手结算完成');
    final denied = event('prize buy sample', '奖品已经拿过了。', kind: 'failure');
    final errors = [unknown, chips, denied, denied];
    final stalled = session([settled, ...errors]);
    expect(canLeave(stalled), isTrue);
    expect(canLeave(stalled.copyWith(continuationAction: 'poll')), isFalse);
    expect(canLeave(stalled.copyWith(mode: CedarParticipationMode.multiplayer)), isFalse);
    expect(canLeave(stalled.copyWith(pendingRoomMessage: '消息')), isFalse);
    expect(canLeave(session(errors)), isFalse);
    expect(canLeave(session([settled, unknown, denied])), isFalse);
    expect(canLeave(session([settled, changed, ...errors])), isFalse);
    expect(canLeave(session([settled, event('bj deal', '待结算'), ...errors])), isFalse);
    expect(canLeave(session([settled, unknown, denied,
        event('prize buy sample', '连接中断', kind: 'failure')])), isFalse);
  });
}
