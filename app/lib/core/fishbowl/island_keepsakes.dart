import 'package:sqflite/sqflite.dart';

/// A bookmark in a private, portable island notebook. The message is the
/// canonical text. No second copy, no general memory/vector index, no outbox.
abstract final class IslandKeepsakes {
  // Additive to schema 67. Pre-604 archives may omit this table.
  static const table = 'island_keepsakes';
  static const facts = 'island_keepsake_facts';
  static const migrated = 'island_notebook_migrated_v1';
  static const _legacy = "source GLOB 'fishbowl:*:*' AND kind='event' "
      "AND status='active' AND pinned=0 AND subject_key GLOB 'island_*'";

  static Future<void> ensure(DatabaseExecutor tx) async {
    final tables = (await tx.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table'"))
        .map((r) => r['name']).toSet();
    if (!tables.contains('messages')) return;
    await tx.execute('''CREATE TABLE IF NOT EXISTS island_keepsakes(
      message_id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
      fish TEXT NOT NULL CHECK(length(fish)>0 AND instr(fish,':')=0),
      experienced_at INTEGER NOT NULL CHECK(experienced_at>0),
      CHECK (substr(message_id,1,length(fish)+10)='fishbowl:'||fish||':')
    )''');
    await tx.execute('CREATE INDEX IF NOT EXISTS island_keepsakes_by_date '
        'ON island_keepsakes(fish,experienced_at DESC)');
    // Keep the optional receipt separate. Old snapshots have just the
    // bookmark. Never backfill a missing receipt from the assistant's prose.
    await tx.execute('''CREATE TABLE IF NOT EXISTS island_keepsake_facts(
      message_id TEXT PRIMARY KEY REFERENCES island_keepsakes(message_id) ON DELETE CASCADE,
      detail TEXT NOT NULL CHECK(length(detail) BETWEEN 1 AND 400)
    )''');
    // Also cover offline readers that open SQLite without foreign keys.
    await tx.execute('''CREATE TRIGGER IF NOT EXISTS island_note_forget_fact
      AFTER DELETE ON island_keepsakes
      BEGIN DELETE FROM island_keepsake_facts WHERE message_id=OLD.message_id; END''');
    await tx.execute('''CREATE TRIGGER IF NOT EXISTS island_note_edit
      AFTER UPDATE OF content,role ON messages
      WHEN OLD.id GLOB 'fishbowl:*' AND (NEW.content<>OLD.content OR NEW.role<>OLD.role)
      BEGIN DELETE FROM island_keepsakes WHERE message_id=OLD.id; END''');
    await tx.execute('''CREATE TRIGGER IF NOT EXISTS island_note_delete
      AFTER DELETE ON messages WHEN OLD.id GLOB 'fishbowl:*'
      BEGIN DELETE FROM island_keepsakes WHERE message_id=OLD.id; END''');
    if (!tables.containsAll(['settings','memory_items','memory_evidence',
        'derived_source_links','conversation_summaries','conversation_summary_sources'])) return;
    if ((await tx.query('settings', columns:['key'], where:'key=?',
        whereArgs:[migrated],limit:1)).isEmpty) {
      await upgrade(tx);
    }
  }

  // Historical migration only. A photo receipt, a common greeting or an
  // appointment is never sufficient by itself. Never create a missing message.
  static final _personal = RegExp(
    '没想到|意外|原来|好笑|好玩|舍不得|好喜欢|好开心|感动|忍不住|还记得|'
    '才发现|差点|巧的是|吓我|难忘|笑死|笑坏|回味|我最喜欢|我特别喜欢|你也来一块');
  static Future<void> upgrade(DatabaseExecutor tx, {bool importing = false}) async {
    final old = await tx.rawQuery("SELECT source,first_observed_at AS source_observed_at "
        "FROM memory_items WHERE $_legacy");
    // Never regenerate an explicitly empty notebook on re-import.
    final oldFormat = !importing || (await tx.query('settings', columns:['key'],
        where:'key=?',whereArgs:[migrated],limit:1)).isEmpty;
    if (oldFormat && old.isNotEmpty) {
      final messages = await tx.rawQuery("SELECT id,created_at,content FROM messages "
          "WHERE role='assistant' AND is_proactive=1 AND id GLOB 'fishbowl:*:*'");
      final facts = {for (final row in old) row['source']: row};
      for (final m in messages) {
        final id = m['id'] as String;
        final fact = facts[id];
        if (fact == null || !_personal.hasMatch(m['content'] as String)) continue;
        final at = fact['source_observed_at'] as int? ?? 0;
        final fish = id.split(':')[1];
        if (fish.isNotEmpty) await add(tx, fish, id, at > 0 ? at : m['created_at'] as int);
      }
    }
    if (old.isNotEmpty) {
      const ids = 'SELECT id FROM memory_items WHERE $_legacy';
      await tx.execute("DELETE FROM derived_source_links WHERE owner_kind='memory' "
          "AND owner_id IN ($ids)");
      await tx.execute("DELETE FROM memory_evidence WHERE memory_id IN ($ids)");
      await tx.execute('DELETE FROM memory_items WHERE $_legacy');
    }
    // Only invalidate batches that actually quoted an island notification.
    // Non-island members re-enter the normal bounded summary queue.
    if (oldFormat) {
      final batches = await tx.rawQuery("SELECT id,source_batch_hash FROM "
          "conversation_summaries WHERE source_valid=1 AND id IN "
          "(SELECT owner_id FROM derived_source_links WHERE owner_kind='summary' "
          "AND source_id GLOB 'fishbowl:*')");
      for (final b in batches) {
        await tx.update('conversation_summary_sources',
            {'state':'pending','covered_batch_hash':''},
            where:"covered_batch_hash=? AND covered_batch_hash<>''",
            whereArgs:[b['source_batch_hash']]);
        await tx.delete('derived_source_links',where:"owner_kind='summary' AND owner_id=?",
            whereArgs:[b['id']]);
        await tx.delete('conversation_summaries',where:'id=?',whereArgs:[b['id']]);
      }
      await tx.delete('conversation_summary_sources',where:"message_id GLOB 'fishbowl:*'");
      if (batches.isNotEmpty) {
        await tx.insert('settings',{'key':'conversation_summary_offpeak_pending','value':'1'},
            conflictAlgorithm:ConflictAlgorithm.replace);
      }
    }
    await tx.insert('settings',{'key':migrated,'value':'1'},
        conflictAlgorithm:ConflictAlgorithm.replace);
  }

  static Future<void> add(DatabaseExecutor tx,String fish,String id,int at,
      {String? fact}) async {
    if (at<=0 || fish.isEmpty || fish.contains(':') || !id.startsWith('fishbowl:$fish:')) return;
    // A present but malformed receipt cannot authorize a new bookmark.
    if (fact != null && (fact.trim().isEmpty || fact.length>400 || fact.contains('\u0000'))) return;
    await tx.rawInsert('''INSERT OR IGNORE INTO island_keepsakes(message_id,fish,experienced_at)
        SELECT id,?,? FROM messages WHERE id=? AND role='assistant' AND is_proactive=1''',
        [fish,at,id]);
    if (fact != null) {
      await tx.rawInsert('''INSERT OR IGNORE INTO island_keepsake_facts(message_id,detail)
          SELECT message_id,? FROM island_keepsakes
          WHERE message_id=? AND fish=? AND experienced_at=?''',[fact,id,fish,at]);
    }
  }

  static Future<void> forget(DatabaseExecutor tx,String fish) async {
    await tx.delete(table,where:'fish=?',whereArgs:[fish]);
  }
}
