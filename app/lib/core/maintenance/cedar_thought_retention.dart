import 'dart:convert';

import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../mcp/cedar_live_share_policy.dart';
import '../mcp/cedar_toy_activity.dart';

/// Only expendable, per-play thoughts. Never scan or trim the actual games,
/// their journals, message history, terminal reports or task deliveries.
class CedarThoughtRetention {
  static Future<int> prune(AppDatabase db, BrainWorkFence fence, DateTime now) async {
    final cutoff = now.subtract(const Duration(days: 30)).millisecondsSinceEpoch;
    return (await db.database).transaction((tx) async {
      if (!await fence.matches(tx)) return 0;
      final protected = <String>{};
      try {
        final queued = await BrainWorkFence.value(
            tx, CedarToyActivityStore.pendingDirectSharesSettingKey);
        final states = await BrainWorkFence.value(tx, CedarLiveSharePolicy.key);
        final direct = jsonDecode(queued.isEmpty ? '[]' : queued);
        final live = jsonDecode(states.isEmpty ? '{}' : states);
        if (direct is! List || live is! Map) return 0;
        protected.addAll(direct.whereType<String>());
        for (final session in live.values) {
          if (session is! Map) return 0;
          protected.add(session['pending']?.toString() ?? '');
        }
      } on FormatException {
        // A damaged queue is not evidence of a completed delivery.
        return 0;
      }
      if (protected.length > 900) return 0;
      final exclusions = protected.map((_) => '?').join(',');
      final rows = await tx.rawQuery('''
        SELECT t.id FROM thoughts t
        WHERE t.lifecycle_state='dormant' AND t.kind='flit'
          AND t.id GLOB 'cedar-play-*' AND t.source GLOB 'mcp/cedar_game:*:play-*'
          AND t.source NOT LIKE '%:terminal:%' AND t.source NOT LIKE '%:task:%'
          AND t.topic_key GLOB 'cedar_game:*' AND t.strength<0.60
          AND t.born_at>0 AND t.updated_at>0 AND t.updated_at<=?
          AND max(t.born_at,coalesce(t.last_fed_at,0),coalesce(t.last_acted_at,0),
            coalesce(t.last_satisfied_at,0),coalesce(t.last_resurfaced_at,0),
            coalesce(t.last_merged_at,0),coalesce(t.snoozed_until,0))<=?
          AND coalesce(t.last_outbound_message_id,'')=''
          AND NOT EXISTS (SELECT 1 FROM thought_lifecycle_events e
            WHERE e.thought_id=t.id AND e.created_at>?)
          AND NOT EXISTS (SELECT 1 FROM proactive_feedback f
            WHERE f.thought_id=t.id AND f.outcome='pending')
          AND NOT EXISTS (SELECT 1 FROM unfinished_threads u
            WHERE u.topic_key=t.topic_key AND u.status='active')
          ${exclusions.isEmpty ? '' : 'AND t.id NOT IN ($exclusions)'}
        ORDER BY t.updated_at,t.id LIMIT 256
      ''', [cutoff, cutoff, cutoff, ...protected]);
      final ids = rows.map((r) => r['id'] as String).toList();
      if (ids.isEmpty || !await fence.matches(tx)) return 0;
      final slots = ids.map((_) => '?').join(',');
      await tx.delete('thought_lifecycle_events',
          where: 'thought_id IN ($slots)', whereArgs: ids);
      await tx.update('proactive_feedback', {'thought_id': null},
          where: 'thought_id IN ($slots)', whereArgs: ids);
      return tx.delete('thoughts', where: 'id IN ($slots)', whereArgs: ids);
    });
  }
}
