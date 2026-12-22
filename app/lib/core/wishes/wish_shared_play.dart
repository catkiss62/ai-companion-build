import 'dart:convert';

import '../mcp/cedar_toy_activity.dart';
import 'companion_wish.dart';
import 'wish_game_verdict.dart';

/// Only server-reported actions count. Invitations, turn hints and submitted
/// local parameters have no authority over what another player actually did.
class WishSharedPlay {
  static List<WishEvidence> collect(CedarGameSession session, DateTime now) {
    if (!session.mode.supportsSharedParticipation) return [];
    final sides = <String,Map<String,({String event, DateTime at, String action, bool solved})>>{};
    final rounds = <String,({DateTime at, Map<String, bool> verdict})>{};
    for (final e in session.events.where((e) => e.kind == 'outcome')) {
      if (e.createdAt.isAfter(now)) continue;
      final text = e.summary.split('[MCP_STRUCTURED_CONTENT]').last.trim();
      Object? value;
      try { value = jsonDecode(text); } on FormatException { continue; }
      if (value is! Map) continue;
      final data = value['result'] is Map ? value['result'] as Map : value;
      final room = data['room'] is Map ? data['room'] as Map : data;
      final roomId = (room['room_id'] ?? data['room_id'] ?? room['id'])?.toString();
      if (roomId == null || roomId.isEmpty) continue;
      // Do not copy the latest room result to a different historical round.
      final currentRound = room['round_id'] ?? room['puzzle_id'] ?? room['match_id'] ??
          data['round_id'] ?? data['puzzle_id'] ?? data['match_id'];
      final members = room['participants'] ?? data['participants'] ?? room['players'];
      final aliases = <String,String>{};
      if (members is List) {
        if (members.length != 2) continue;
        for (final member in members.whereType<Map>()) {
          final side = _side(member['participant_kind'] ?? member['role']);
          if (side == null) continue;
          for (final key in ['player_id','participant_id','id','name','display_name','seat']) {
            final alias = member[key]?.toString();
            if (alias != null && alias.isNotEmpty) {
              aliases.update(alias,(old) => old == side ? side : '',ifAbsent:() => side);
            }
          }
        }
      }
      if (currentRound != null && currentRound.toString().trim().isNotEmpty) {
        final scope = jsonEncode([roomId,currentRound.toString()]);
        final verdict = WishGameVerdict.fields(room);
        final old = rounds[scope];
        if (verdict.isNotEmpty && (old == null || !old.at.isAfter(e.createdAt))) {
          rounds[scope] = (at:e.createdAt, verdict:verdict);
        }
      }
      for (final key in ['moves','answers','submissions','events','history']) {
        final records = room[key] ?? data[key];
        if (records is! List) continue;
        for (final row in records.whereType<Map>()) {
          if (row['accepted'] == false || row['success'] == false ||
              const {'pending','queued','rejected','failed','invited'}.contains(row['status']) ||
              row['room_id'] != null && row['room_id'].toString() != roomId) continue;
          final role = _side(row['participant_kind'] ?? row['role']);
          final alias = (row['player_id'] ?? row['participant_id'] ?? row['name'] ?? row['seat'])?.toString();
          final memberSide = aliases[alias];
          if (members is List && (alias != null && memberSide == null ||
              role != null && memberSide != null && role != memberSide)) continue;
          final side = memberSide ?? role;
          if (side != 'user' && side != 'companion') continue;
          final type = (row['type'] ?? row['kind'] ?? '').toString();
          final action = row['answer'] ?? row['move'] ?? row['guess'] ?? row['submission'] ??
              (const {'move','answer','submitted','guess'}.contains(type) ? row['value'] ?? row['content'] : null);
          if (action == null || action is bool || action is Map && action.isEmpty || action is List && action.isEmpty || action.toString().trim().isEmpty || action.toString().length > 600) continue;
          final at = _time(row['created_at'] ?? row['timestamp'] ?? row['at'] ?? row['time']);
          if (at == null || at.isAfter(now) || at.isAfter(e.createdAt.add(const Duration(seconds:1)))) continue;
          final round = row['round_id'] ?? row['puzzle_id'] ?? row['match_id'] ??
              currentRound;
          if (round == null || round.toString().trim().isEmpty) continue;
          final scope = jsonEncode([roomId,round.toString()]);
          final pair = sides.putIfAbsent(scope,() => {});
          final prior = pair[side];
          if (prior == null || at.isAfter(prior.at)) {
            final description = row['puzzle'] ?? row['title'] ?? room['title'] ?? '';
            final result = WishGameVerdict.fields(row);
            final solved = result['failed'] != true && (result['solved'] == true ||
                result['correct'] == true || result['is_correct'] == true);
            pair[side!] = (event:e.id,at:at,solved:solved,action:'$description ${action is String ? action : jsonEncode(action)}'.trim());
          }
        }
      }
    }
    final result = <WishEvidence>[];
    for (final entry in sides.entries) {
      final user = entry.value['user'], ai = entry.value['companion'];
      if (user == null || ai == null) continue;
      final first = user.at.isBefore(ai.at) ? user.at : ai.at;
      final last = user.at.isAfter(ai.at) ? user.at : ai.at;
      final round = rounds[entry.key];
      final observed = round != null && !round.at.isBefore(last) ? round : null;
      final verdict = <String,bool>{
        if (user.solved || ai.solved) 'solved': true,
        if (observed != null) ...observed.verdict,
      };
      final text = '${session.displayName} 同局 ${entry.key}\n用户操作：${user.action}\n小鲸鱼操作：${ai.action}';
      result.add(WishEvidence(id:'shared:${session.gameId}:${entry.key}:${user.event}:${ai.event}',
          kind:'shared_play',gameId:session.gameId,text:text,at:last,sharedStart:first,
          sharedOutcomeAt: observed?.at, gameOutcome:verdict.isEmpty ? null : jsonEncode(verdict)));
    }
    return result;
  }

  static String? _side(Object? value) => switch (value?.toString().toLowerCase()) {
    'user' || 'human' || 'remote_user' => 'user',
    'companion' || 'assistant' || 'bound_machine' || 'ai' => 'companion',
    _ => null,
  };

  static DateTime? _time(Object? value) {
    final n = value is int ? value : int.tryParse(value?.toString() ?? '');
    if (n != null) {
      if (n < 1000000000 || n >= 10000000000000) return null;
      return DateTime.fromMillisecondsSinceEpoch(n < 100000000000 ? n * 1000 : n);
    }
    return value is String ? DateTime.tryParse(value) : null;
  }
}
