// Pre-604 fixture. Manufacture legacy rows to exercise old identity and upgrade
// tests without leaving the retired main-memory writer in the application.
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_identity.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';

class LegacyIslandStories extends IslandStories {
  LegacyIslandStories(super.db,{super.service,super.outbox});
  static String _date(int ms) => DateTime.fromMillisecondsSinceEpoch(
    ms,
    isUtc: true,
  ).add(const Duration(hours: 8)).toIso8601String().substring(0, 10);

  static String _content(Map<String, Object?> row, IslandIdentity self) {
    final detail = row['detail'] as String;
    // Preserve the island's wording, quotes and other names verbatim.
    final owner = self.mentions(detail) ? '（我的岛上网名是「${self.name}」）' : '';
    return '${_date(row['at'] as int)}，我在鱼缸岛的经历$owner：$detail';
  }

  // Every event is independent, including ids differing only by case. The
  // general memory store lowercases subjects and protects pinned facts.
  static String _subject(String source) =>
      'island_${sha256.convert(utf8.encode(source))}';

  static final _checked = Expando<(String, String, String)>();

  Future<void> _repairSubjects(
    BrainWorkFence fence,
    String fish,
    String nonce,
    String epoch,
  ) async {
    final scope = (fish, nonce, epoch);
    if (_checked[db] == scope || fish.isEmpty || fish.contains(':')) return;
    final prefix = 'fishbowl:$fish:';
    final finished = await (await db.database).transaction((txn) async {
      if (!await fence.matches(txn) || !await island.activeBinding(nonce)) {
        return false;
      }
      // Only the original, independently evidenced event can be reclassified.
      // Preserve text, user edits, evidence, pin, salience and all timestamps.
      final originals = await txn.rawQuery(
        "SELECT m.id,m.source,m.source_context_json FROM memory_items m "
        "WHERE m.kind='event' AND m.subject_key='self' AND m.status='active' "
        "AND m.source_valid=1 AND m.semantic_type IN ('inference','current_fact') "
        "AND m.evidence_count=1 AND instr(m.source,?)=1 "
        "AND EXISTS(SELECT 1 FROM memory_evidence e WHERE e.memory_id=m.id "
        "AND e.relation='created' AND e.source=m.source AND e.evidence_text=m.content "
        "AND e.source_context_json=m.source_context_json)",
        [prefix],
      );
      final updates = txn.batch();
      for (final row in originals) {
        final context = row['source_context_json'];
        if (context is! String) continue;
        Object? decoded;
        try {
          decoded = jsonDecode(context);
        } on FormatException {
          continue;
        }
        final event = decoded is Map ? decoded['island_event'] : null;
        if (event is! String ||
            event.isEmpty ||
            '$prefix$event' != row['source']) {
          continue;
        }
        final subject = _subject('$prefix$event');
        updates.rawUpdate(
          "UPDATE memory_items SET subject_key=?,semantic_type='current_fact' "
          "WHERE id=? AND NOT EXISTS (SELECT 1 FROM memory_items "
          "WHERE kind='event' AND subject_key=? AND status='active')",
          [subject, row['id'], subject],
        );
      }
      if (updates.length > 0) await updates.commit(noResult: true);
      return true;
    });
    if (finished) _checked[db] = scope;
  }

  Future<void> remember() async {
    final profile = await island.current();
    if (profile == null || profile['enabled'] != true) return;
    final fish = profile['id'] as String, nonce = profile['binding'] as String;
    final local = await island.store.db;
    final fence = await db.captureBrainWorkFence();
    if (fence == null) return;
    final restoredEpoch = fence.identity['runtime_state_epoch_v1'] ?? '';
    final self = IslandIdentity.fromProfile(profile, fish: fish);
    await _repairSubjects(fence, fish, nonce, restoredEpoch);
    final rows = await local.query(
      'island_stories',
      where:
          "fish=? AND (memory=0 OR (memory=1 AND memory_nonce=? "
          "AND ?!='' AND (memory_restore=? OR memory_fallback=?)))",
      whereArgs: [fish, nonce, restoredEpoch, restoredEpoch, restoredEpoch],
      orderBy: 'memory, at DESC',
      limit: 4,
    );
    if (rows.isEmpty) return;
    for (final row in rows) {
      final source = 'fishbowl:$fish:${row['rid']}';
      final at = DateTime.fromMillisecondsSinceEpoch(row['at'] as int);
      if (!await island.activeBinding(nonce)) return;
      final done = await (await db.database).transaction((txn) async {
        if (!await fence.matches(txn) || !await island.activeBinding(nonce)) {
          return false;
        }
        final existing = await txn.query(
          'memory_items',
          columns: ['id'],
          where: 'source=?',
          whereArgs: [source],
          limit: 1,
        );
        if (existing.isNotEmpty) return true;
        final when = _date(row['at'] as int);
        return db.insertMemory(
          transaction: txn,
          kind: 'event',
          content: _content(row, self),
          importance: .66,
          source: source,
          subjectKey: _subject(source),
          topicKey: '鱼缸岛',
          tags: ['鱼缸岛', when],
          semanticType: 'current_fact',
          actorKey: 'assistant',
          temporalScope: 'past',
          sourceObservedAt: at,
          isolateSourceIdentity: true,
          sourceContextJson: jsonEncode({
            'island_event': row['rid'],
            if (self.mentions(row['detail'] as String))
              'island_self': self.name,
            'date': when,
          }),
        );
      });
      if (done) {
        await local.rawUpdate(
          "UPDATE island_stories SET memory=1,memory_nonce=?,memory_restore='',memory_fallback='',"
          "shared=CASE WHEN memory=1 AND shared=0 THEN -1 ELSE shared END "
          "WHERE fish=? AND rid=? AND memory=? AND memory_restore=? "
          "AND EXISTS (SELECT 1 FROM fish WHERE id=? AND enabled=1 AND epoch=?)",
          [
            nonce,
            fish,
            row['rid'],
            row['memory'],
            row['memory_restore'],
            fish,
            profile['epoch'],
          ],
        );
      }
    }
  }

}
