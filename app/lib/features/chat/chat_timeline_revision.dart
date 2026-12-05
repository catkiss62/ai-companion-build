import 'package:sqflite/sqflite.dart';

/// An optional, device-local cache marker. Persistent triggers let writes
/// from another engine invalidate this reader in the SAME transaction.
/// There is no fingerprint of the user's text and no backup dependency.
class ChatTimelineRevision {
  Database? _installedOn;
  static const _table = 'local_chat_timeline_revision_v1';

  Future<(Database, int)?> read(Database db) async {
    try {
      if (!identical(db, _installedOn)) {
        final batch = db.batch()
          ..execute(
            'CREATE TABLE IF NOT EXISTS $_table '
            '(id INTEGER PRIMARY KEY CHECK(id=1), revision INTEGER NOT NULL)',
          )
          ..execute('INSERT OR IGNORE INTO $_table VALUES(1,0)');
        for (final table in const [
          'messages',
          'message_attachments',
          'message_language_variants',
          'interrupted_turn_displays',
          'generation_jobs',
          'agent_tool_outcomes',
        ]) {
          for (final op in const ['INSERT', 'UPDATE', 'DELETE']) {
            // Ordinary token checkpoints are NOT timeline rows. Only
            // interruptions in generation_jobs feed the history list.
            final when = table != 'generation_jobs'
                ? ''
                : 'WHEN ' +
                      [
                        if (op != 'INSERT')
                          "OLD.status IN ('cancelled_by_user','interrupted')",
                        if (op != 'DELETE')
                          "NEW.status IN ('cancelled_by_user','interrupted')",
                      ].join(' OR ');
            batch.execute(
              'CREATE TRIGGER IF NOT EXISTS ${_table}_${table}_$op '
              'AFTER $op ON $table $when BEGIN '
              'UPDATE $_table SET revision = revision + 1 WHERE id=1; END',
            );
          }
        }
        await batch.commit(noResult: true);
        _installedOn = db;
      }
      final result = await db.rawQuery(
        'SELECT revision FROM $_table WHERE id=1',
      );
      final revision = result.firstOrNull?['revision'];
      if (revision is int) return (db, revision);
    } on DatabaseException {
      // If the cache is unavailable, use the normal full reader.
    }
    _installedOn = null;
    return null;
  }
}
