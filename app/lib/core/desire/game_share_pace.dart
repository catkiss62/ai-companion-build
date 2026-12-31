import 'package:sqflite/sqflite.dart';

import '../models/proactive_frequency.dart';

/// Shared interruption limits for unsolicited game stories. Read the existing
/// delivery evidence at nomination, then again inside the chat transaction.
/// A draft, a declined invitation and a notification retry cost nothing.
abstract final class GameSharePace {
  static Future<String?> blocked(DatabaseExecutor sql, DateTime now) async {
    final rows = await sql.rawQuery('''
      WITH requested(id) AS (
        SELECT message_id FROM proactive_history
        WHERE decision='sent' AND message_id IS NOT NULL AND
          (trigger_reason GLOB 'game_share:immediate:requested:*'
           OR trigger_reason GLOB 'game_share:requested:*')
      ), deliveries(id, at_ms) AS (
        SELECT message_id, created_at FROM proactive_history
        WHERE decision='sent' AND trigger_reason GLOB 'game_share:*'
          AND created_at BETWEEN ? AND ?
        UNION ALL
        SELECT id, created_at FROM messages
        WHERE is_proactive=1 AND role='assistant'
          AND (id GLOB 'fishbowl:*' OR id GLOB 'valley-share:*')
          AND created_at BETWEEN ? AND ?
      ), usage AS (
        SELECT COUNT(DISTINCT id) AS used, MAX(at_ms) AS last_at
        FROM deliveries WHERE id<>'' AND id NOT IN (SELECT id FROM requested)
      ), recent AS (
        SELECT id, role, is_proactive, created_at, rowid AS seq FROM messages
        WHERE created_at >= COALESCE((SELECT CAST(value AS INTEGER)
          FROM settings WHERE key='conversation_context_reset_at'), 0)
        ORDER BY created_at DESC, rowid DESC LIMIT 8
      )
      SELECT usage.*, (SELECT value FROM settings WHERE key=?) AS mode,
        recent.role, recent.is_proactive,
        recent.id IN (SELECT id FROM requested) AS requested_result
      FROM usage LEFT JOIN recent ON 1
      ORDER BY recent.created_at DESC, recent.seq DESC
    ''', [
      for (var i = 0; i < 2; i++) ...[
        now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
        now.millisecondsSinceEpoch,
      ],
      ProactiveFrequencyPolicy.settingKey,
    ]);
    final usage = rows.first;
    final last = usage['last_at'] as int?;
    final mode = ProactiveFrequencyMode.fromSetting(usage['mode'] as String?);
    if (last != null &&
        !mode.allowsGap(Duration(milliseconds: now.millisecondsSinceEpoch - last))) {
      return 'game_share_gap';
    }
    if ((usage['used'] as int) >= 3) return 'game_share_window';

    // Match the existing island rule, using headers only. A reply lifts
    // this pause without erasing recent sends or resetting their interval.
    var unanswered = 0;
    for (final row in rows) {
      if (row['role'] == 'user') break;
      if (row['is_proactive'] == 1 && row['requested_result'] != 1) {
        if (++unanswered >= 2) return 'game_share_unanswered';
      }
    }
    return null;
  }
}
