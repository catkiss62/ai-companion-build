import 'package:sqflite/sqflite.dart';

import '../fishbowl/island_service.dart';

/// Ambient activity never grants permission to grow a personal memory.
/// This check supplements ordinary chat provenance, including on commit.
abstract final class ExperienceSourcePolicy {
  static bool scoped(String id) =>
      id.startsWith('fishbowl:') || id.startsWith('cedar-share:');

  // _seedThought prefixes terminal:<event> with cedar- before delivery.
  static bool report(String id) => id.startsWith('cedar-share:') &&
      (id.startsWith('cedar-share:cedar-report:') ||
       id.startsWith('cedar-share:cedar-terminal:') ||
       id.startsWith('cedar-share:cedar-task:') ||
       id.contains(':terminal:') || id.contains(':task:'));

  static Future<bool> allows(DatabaseExecutor sql, String id,
      {Future<String?> Function()? activeFish}) async {
    if (!scoped(id)) return true;
    if (report(id)) return false;
    try {
      if (id.startsWith('cedar-share:')) {
        // Only a delivered, personal share. No access to play logs or queued
        // thoughts. Independent conversation survives changes to game settings.
        return (await sql.query('messages', columns: ['id'],
            where: "id=? AND role='assistant' AND is_proactive=1 AND proactive_intent='social_share'",
            whereArgs: [id], limit: 1)).isNotEmpty;
      }
      final rows = await sql.rawQuery(
          'SELECT k.fish FROM island_keepsakes k JOIN messages m ON m.id=k.message_id '
          "WHERE k.message_id=? AND m.role='assistant' AND m.is_proactive=1 LIMIT 1", [id]);
      if (rows.isEmpty) return false;
      final fish = rows.single['fish'] as String;
      if (fish.isEmpty || fish.contains(':') || !id.startsWith('fishbowl:$fish:')) return false;
      final bound = activeFish != null ? await activeFish() :
          await IslandService.instance.recallFish(allowHistory: false);
      return bound == fish;
    } catch (_) {
      // Unavailable binding or an old schema cannot authorize an island source.
      return false;
    }
  }
}
