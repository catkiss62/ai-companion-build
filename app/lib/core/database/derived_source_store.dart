import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../memory/personality_learning_lifecycle.dart';
import '../memory/memory_lifecycle_policy.dart';
import '../memory/memory_revision.dart';
import '../models/memory_item.dart';
import 'interaction_session_undo.dart';
import 'thread_undo.dart';
import '../wishes/wish_store.dart';

/// Links derived records to the exact expression used to produce them.
/// User facts and external effects remain independent of a rewritten reply.
abstract final class DerivedSourceStore {
  static Future<void> ensureSchema(DatabaseExecutor db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS derived_source_links (
      owner_kind TEXT NOT NULL, owner_id TEXT NOT NULL, source_id TEXT NOT NULL,
      source_revision INTEGER NOT NULL, dependency_role TEXT NOT NULL,
      source_hash TEXT NOT NULL DEFAULT '', valid INTEGER NOT NULL DEFAULT 1,
      PRIMARY KEY(owner_kind,owner_id,source_id,source_revision,dependency_role))''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_derived_source ON derived_source_links(source_id,source_revision,valid)');
  }

  static Future<void> link(DatabaseExecutor txn, {required String kind,
    required String ownerId, required String sourceId, required int revision,
    required String role, String hash = ''}) async {
    await txn.insert('derived_source_links', {'owner_kind': kind, 'owner_id': ownerId,
      'source_id': sourceId, 'source_revision': revision, 'dependency_role': role,
      'source_hash': hash}, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  // A correction records an outgoing edge on the old item, not a vote
  // supporting it. Manual snapshots likewise describe the *previous* text.
  static const _positive = """
      e.relation NOT GLOB 'correction_to:*'
      AND e.relation NOT GLOB 'change_to:*'
      AND e.relation <> 'manual_edit_previous'""";

  // Read-only compatibility for withdrawals predating source invalidation.
  // Start with explicit cancellation receipts (not all messages or memories).
  // Ordinary history retention and resetting context are not withdrawals.
  static const _withdrawn = """
    WITH stopped AS (
      SELECT user_message_id AS id FROM generation_jobs
        WHERE status IN ('cancelled_by_user','interrupted')
      UNION
      SELECT source_message_id FROM interrupted_turn_displays
        WHERE surface='ordinary' AND source_message_id <> ''
    )
    SELECT l.owner_id FROM stopped s CROSS JOIN derived_source_links l
    WHERE l.source_id=s.id AND l.owner_kind='memory_evidence'
      AND l.dependency_role='user_basis' AND l.valid=1
      AND NOT EXISTS (SELECT 1 FROM derived_source_links x
        WHERE x.owner_kind=l.owner_kind AND x.owner_id=l.owner_id
          AND x.dependency_role='external_outcome' AND x.valid=1)
      AND NOT EXISTS (SELECT 1 FROM messages m
        WHERE m.id=l.source_id AND m.source_revision=l.source_revision)""";

  static const readableMemory = """
    (pinned = 1 OR evidence_count > 0) AND
    source_valid = 1 AND (pinned = 1 OR id NOT IN (
      WITH withdrawn AS ($_withdrawn)
      SELECT bad.memory_id FROM withdrawn w CROSS JOIN memory_evidence bad
      WHERE bad.id=w.owner_id AND bad.source_valid=1
        AND NOT EXISTS (SELECT 1 FROM memory_evidence e
          WHERE e.memory_id=bad.memory_id AND e.source_valid=1 AND $_positive
            AND e.id NOT IN (SELECT owner_id FROM withdrawn))
    ))""";

  // In a restored database a batch may still say "valid" even though one
  // of its exact inputs is missing. Legacy range-only rows have no links.
  static const readableSummary = """
    source_valid = 1 AND NOT EXISTS (
      SELECT 1 FROM derived_source_links l
      WHERE l.owner_kind='summary' AND l.owner_id=conversation_summaries.id
        AND (l.valid=0 OR NOT EXISTS (SELECT 1 FROM messages m
          WHERE m.id=l.source_id AND m.source_revision=l.source_revision))
    )""";

  // Only a sole user dependency has a vote identity independent of the
  // generated reply. A joint interpretation or external outcome must retain
  // its own evidence ID. Keep ID and revision separate (IDs can contain @r).
  static const _onlyUser = """
    LEFT JOIN derived_source_links u
      ON u.owner_kind='memory_evidence' AND u.owner_id=e.id
      AND u.dependency_role='user_basis' AND u.valid=1
      AND NOT EXISTS (SELECT 1 FROM derived_source_links x
        WHERE x.owner_kind='memory_evidence' AND x.owner_id=e.id
          AND (x.dependency_role<>'user_basis' OR x.source_id<>u.source_id
               OR x.source_revision<>u.source_revision))""";

  static const _voteGroup = """
    GROUP BY e.memory_id,u.source_id,u.source_revision,
      CASE WHEN u.owner_id IS NULL THEN e.id END""";

  // The editor keeps the full audit trail. A stored source_valid bit alone
  // misses pre-invalidation stops and old rerolls sharing one user vote.
  static Future<List<Map<String, Object?>>> evidenceDetails(
      DatabaseExecutor db, String id, int limit) => db.rawQuery("""
    WITH withdrawn AS ($_withdrawn),
    votes AS (
      SELECT MIN(e.rowid) AS vote FROM memory_evidence e $_onlyUser
      WHERE e.memory_id=? AND e.source_valid=1 AND $_positive
        AND e.id NOT IN (SELECT owner_id FROM withdrawn)
      $_voteGroup
    )
    SELECT e.*, CASE
      WHEN e.relation='manual_edit_previous' THEN 'previous'
      WHEN e.relation='manual_edit' AND (m.source_valid=0 OR e.source_valid=0) THEN 'history'
      WHEN e.source_valid=0 OR e.id IN (SELECT owner_id FROM withdrawn) THEN 'withdrawn'
      WHEN NOT ($_positive) THEN 'revision'
      WHEN m.source_valid=0 THEN 'withdrawn'
      WHEN e.rowid NOT IN (SELECT vote FROM votes) THEN 'repeat'
      WHEN e.relation='manual_edit' THEN 'manual'
      WHEN e.source GLOB 'manual_confirm:*' THEN 'confirmed'
      ELSE 'valid' END AS evidence_state
    FROM memory_evidence e JOIN memory_items m ON m.id=e.memory_id
    WHERE e.memory_id=? ORDER BY e.observed_at DESC, e.rowid DESC LIMIT ?
  """, [id, id, limit]);

  static Future<bool> alreadySupportedByUser(
      DatabaseExecutor txn, String memoryId, String userId) async {
    if (userId.isEmpty) return false;
    final rows = await txn.rawQuery("""
      SELECT 1 FROM memory_evidence e $_onlyUser
      JOIN messages m ON m.id=u.source_id AND m.source_revision=u.source_revision
      WHERE e.memory_id=? AND e.source_valid=1 AND $_positive
        AND u.source_id=? LIMIT 1""", [memoryId, userId]);
    return rows.isNotEmpty;
  }

  // Bounded, read-only overlay. AI callers have already applied readableMemory.
  // Human browsing also shows withdrawn rows, including a sole historical vote
  // that was cancelled before older versions could mark it invalid.
  static Future<List<Map<String,Object?>>> countedRows(
      DatabaseExecutor db, List<Map<String,Object?>> rows, {bool browsing = false}) async {
    final ids = [for (final r in rows)
      if (browsing || r['pinned'] == 1 || (r['evidence_count'] as int? ?? 1) > 1) r['id']];
    if (ids.isEmpty) return rows;
    final counts = <Object?,int>{};
    for (var i = 0; i < ids.length; i += 400) {
      final batch = ids.skip(i).take(400).toList();
      final totals = await db.rawQuery("""
        SELECT memory_id, SUM(live) AS n
        FROM (SELECT e.memory_id, COUNT(*) AS copies,
          MAX(CASE WHEN e.id IN ($_withdrawn) THEN 0 ELSE 1 END) AS live
          FROM memory_evidence e $_onlyUser
          WHERE e.memory_id IN (${List.filled(batch.length,'?').join(',')})
            AND e.source_valid=1 AND $_positive
          $_voteGroup)
        GROUP BY memory_id HAVING SUM(copies)>SUM(live)""", batch);
      for (final r in totals) {
        counts[r['memory_id']] = r['n'] as int;
      }
    }
    // Early versions could add a vote to an already withdrawn item or
    // leave an unpinned zero-vote record visible after unlocking it.
    if (browsing) {
      for (final row in rows) {
        if (row['source_valid'] == 0 || row['evidence_count'] == 0) {
          counts[row['id']] = 0;
        }
      }
    }
    if (counts.isEmpty) return rows;
    return [for (final r in rows)
      if (counts.containsKey(r['id'])) {
        ...r, 'evidence_count': counts[r['id']],
        if (browsing && counts[r['id']] == 0 && r['pinned'] != 1) 'source_valid': 0,
      } else r];
  }

  // Historical records did not preserve the model's per-vote salience or
  // inferred status. Capture only local, normalized values on new evidence.
  // Do not copy the message or a recursive history of previous snapshots.
  static String reinforcementContext(String raw, MemoryItem previous,
      double importance, MemoryLifecycleProfile? lifecycle, {
      Map<String, Object?> lookup = const {},
  }) => jsonEncode({
    ...MemorySourceContext.decode(raw),
    'vote_v1': {
      'importance': importance.clamp(0.0, 1.0),
      if (previous.evidenceCount == 1) ...{
        'base_importance': previous.importance,
        'base_state': previous.factState,
      },
      if (lifecycle != null) 'state': lifecycle.factState,
      if (lookup.isNotEmpty) 'lookup_v1': lookup,
    }
  });

  // Only the application can choose a SQL column or its empty value.
  static const _emptyLookup = {
    'subject_key': '', 'topic_key': '', 'actor_key': 'unknown',
    'relation_key': '', 'object_key': '', 'owner_key': 'unknown',
    'temporal_scope': 'unknown',
  };

  static Map<String, String> lookupAdditions(
      MemoryItem previous, Map<String, String> supplied) {
    final current = _lookupValues(previous);
    return {for (final entry in supplied.entries)
      if (_emptyLookup.containsKey(entry.key) && current[entry.key] == _emptyLookup[entry.key])
        entry.key: entry.value};
  }

  static Map<String, String> _lookupValues(MemoryItem item) => {
    'subject_key': item.subjectKey, 'topic_key': item.topicKey,
    'actor_key': item.actorKey, 'relation_key': item.relationKey,
    'object_key': item.objectKey, 'owner_key': item.ownerKey,
    'temporal_scope': item.temporalScope,
  };

  // Remove only values known to have been added by a withdrawn vote.
  // Untracked original/legacy values and independently supported values stay.
  static Map<String, Object?> _withdrawLookup(MemoryItem item,
      List<Map<String, Object?>> evidence) {
    final current = _lookupValues(item);
    final removedTags = <String>{}, liveTags = <String>{};
    final removedKeys = <String>{}, liveKeys = <String>{};
    for (final e in evidence) {
      if (e['relation'] != 'reinforced') continue;
      final vote = MemorySourceContext.decode(e['source_context_json'] as String? ?? '')['vote_v1'];
      if (vote is! Map || vote['lookup_v1'] is! Map) continue;
      final lookup = vote['lookup_v1'] as Map;
      final live = e['live'] == 1;
      final tags = lookup[live ? 'tags' : 'added_tags'];
      if (tags is List) (live ? liveTags : removedTags).addAll(tags.whereType<String>());
      final fields = lookup['fields'];
      if (fields is! Map) continue;
      final added = lookup['added_keys'];
      for (final key in _emptyLookup.keys) {
        if (fields[key] != current[key]) continue;
        if (live) {
          liveKeys.add(key);
        } else if (added is List && added.contains(key)) {
          removedKeys.add(key);
        }
      }
    }
    removedTags.removeAll(liveTags);
    return {
      if (item.tags.any(removedTags.contains))
        'tags': item.tags.where((tag) => !removedTags.contains(tag)).join('|'),
      for (final key in removedKeys.difference(liveKeys)) key: _emptyLookup[key],
    };
  }

  // Recompute only automatic, still-active facts with surviving support.
  // Manual edits, pins, non-evidence lifecycle changes and old untraceable
  // importance values must not be silently overwritten by withdrawal.
  static Future<void> _repairPartial(DatabaseExecutor db, String id) async {
    final items = await db.query('memory_items',
        where: "id=? AND status='active' AND pinned=0", whereArgs: [id]);
    if (items.isEmpty) return;
    final item = MemoryItem.fromDb(items.single);
    final evidence = await db.rawQuery("""
      SELECT e.relation,e.confidence,e.observed_at,e.source_context_json,
        e.rowid IN (SELECT MIN(e.rowid) FROM memory_evidence e $_onlyUser
          WHERE e.memory_id=? AND e.source_valid=1 AND $_positive
            AND e.id NOT IN ($_withdrawn) $_voteGroup) AS live
      FROM memory_evidence e WHERE e.memory_id=? AND $_positive
      ORDER BY e.observed_at,e.rowid""", [id,id]);
    if (evidence.isEmpty || evidence.last['observed_at'] != item.updatedAt.millisecondsSinceEpoch) return;
    final manual = evidence.lastIndexWhere((e) => e['relation'] == 'manual_edit');
    if (manual >= 0) {
      // A manual text edit owns its baseline. A later automatic tag is
      // still retractable without recalculating the user's confidence.
      final lookup = _withdrawLookup(item, evidence.sublist(manual + 1));
      if (lookup.isNotEmpty) await db.update('memory_items', lookup, where: 'id=?', whereArgs: [id]);
      return;
    }
    final surviving = evidence.where((e) => e['live']==1).toList();
    if (surviving.isEmpty) return;
    Map vote(Map<String,Object?> e) {
      final data = MemorySourceContext.decode(e['source_context_json'] as String? ?? '');
      return data['vote_v1'] is Map ? data['vote_v1'] as Map : const {};
    }
    final firstStep = evidence.where((e) => e['relation']=='reinforced').firstOrNull;
    final base = firstStep == null ? const {} : vote(firstStep);
    final original = surviving.first['relation'] != 'reinforced';
    final initial = original ? base['base_importance'] : vote(surviving.first)['importance'];
    double? importance = initial is num ? initial.toDouble() : null;
    double confidence = (surviving.first['confidence'] as num).toDouble();
    String? state;
    Object? stateAt;
    for (final e in surviving) {
      final effect = vote(e);
      final fact = e['relation']=='reinforced' ? effect['state'] : base['base_state'];
      if (fact is String && MemoryLifecyclePolicy.factStates.contains(fact)) {
        state = fact;
        stateAt = e['observed_at'];
      }
      if (identical(e, surviving.first)) continue;
      final weight = effect['importance'];
      importance = importance != null && weight is num
          ? (importance * .82 + weight * .26).clamp(0.0,1.0).toDouble() : null;
      confidence += (1.0-confidence) * (.12 + (e['confidence'] as num).toDouble() * .16);
    }
    final changes = <String,Object?>{
      ..._withdrawLookup(item, evidence),
      'confidence': confidence.clamp(0.0,1.0),
      if (importance != null) 'importance': importance.clamp(0.0,1.0),
    };
    // Only roll back a state whose author is no longer valid. Never recreate
    // a previously open follow-up without a live thread.
    final at = item.lifecycleUpdatedAt?.millisecondsSinceEpoch;
    final writers = evidence.where((e) => e['observed_at'] == at &&
        (e['relation'] == 'reinforced' || item.lifecycleSource != 'conversation_evidence_v49') &&
        (vote(e)['state'] == null || vote(e)['state'] == item.factState));
    if (const {'conversation_evidence_v49', 'remaining_evidence', 'local_v49_write'}
            .contains(item.lifecycleSource) &&
        writers.isNotEmpty && writers.every((e) => e['live'] == 0)) {
      changes.addAll({
        'fact_state': state ?? 'unknown',
        'attention_state': state == 'ongoing' ? 'snoozed' : 'closed',
        'recall_policy': 'contextual',
        'spontaneous_salience': 0.0,
        'lifecycle_source': 'remaining_evidence',
        'lifecycle_updated_at': stateAt ?? surviving.last['observed_at'],
      });
    }
    await db.update('memory_items', changes, where: 'id=?', whereArgs: [id]);
  }

  static Future<void> _refreshSupport(DatabaseExecutor txn, String id) async {
    final totals = (await txn.rawQuery("""
      SELECT COUNT(*) AS n, MIN(first_at) AS first_at, MAX(last_at) AS last_at
      FROM (SELECT MIN(e.source_observed_at) AS first_at,
                   MAX(e.source_observed_at) AS last_at
        FROM memory_evidence e $_onlyUser
        WHERE e.memory_id=? AND e.source_valid=1 AND $_positive
          AND e.id NOT IN ($_withdrawn)
        $_voteGroup)""", [id])).single;
    // Locking an item preserves its text even if the last source goes away.
    // It does not manufacture a fresh observation or a confirmation time.
    await txn.rawUpdate("""
      UPDATE memory_items SET evidence_count=?, first_observed_at=?,
        last_evidence_at=?, evidence_time_known=?,
        source_valid=CASE WHEN ?=0 AND pinned=0 THEN 0 ELSE source_valid END
      WHERE id=?""", [totals['n'], totals['first_at'], totals['last_at'],
      totals['last_at'] == null ? 0 : 1, totals['n'], id]);
    if ((totals['n'] as int) > 0) await _repairPartial(txn, id);
  }

  // Stored on the outgoing change edge, never in the visible fact. Keep
  // only the fields overwritten by retirement, plus a digest of the prior
  // version. This is not a second copy of the original conversation.
  static String changeContext(String raw, MemoryItem prior) => jsonEncode({
    ...MemorySourceContext.decode(raw),
    'change_before_v1': {
      'token': MemoryRevisionSnapshot.capture(prior).token,
      'updated_at': prior.updatedAt.millisecondsSinceEpoch,
      'attention_state': prior.attentionState,
      'recall_policy': prior.recallPolicy,
      'spontaneous_salience': prior.spontaneousSalience,
      'lifecycle_source': prior.lifecycleSource,
      'lifecycle_updated_at': prior.lifecycleUpdatedAt?.millisecondsSinceEpoch,
    },
  });

  /// Undo a single reciprocal change whose two edges were withdrawn together.
  /// A correction explicitly rejected the older claim. It is never safe to
  /// infer that such a claim became true just because its replacement vanished.
  static Future<void> _undoChange(DatabaseExecutor tx, String id,
      String fromEdge, Set<String> withdrawnEdges) async {
    final rows = await tx.rawQuery("""
      SELECT old.*, edge.id AS edge_id,
             edge.source_context_json AS edge_context
      FROM memory_evidence incoming
      JOIN memory_items next ON next.id=incoming.memory_id
      JOIN memory_items old ON old.id=next.revision_of
      JOIN memory_evidence edge ON edge.memory_id=old.id
      WHERE incoming.id=? AND next.id=? AND incoming.source_valid=0
        AND incoming.relation='change_from:' || old.id
        AND edge.relation='change_to:' || next.id AND edge.source_valid=0
        AND edge.source=incoming.source AND edge.observed_at=incoming.observed_at
        AND edge.observed_at=next.created_at AND edge.observed_at=old.updated_at
        AND next.status='active' AND next.pinned=0 AND next.source_valid=0
        AND next.evidence_count=0 AND next.superseded_by IS NULL
        AND next.updated_at=next.created_at AND next.lifecycle_updated_at=next.created_at
        AND old.superseded_by=next.id AND old.status='superseded'
        AND old.pinned=0 AND old.source_valid=1 AND old.evidence_count>0
        AND old.supersession_reason IN ('change','confirmation')
        AND old.lifecycle_source='memory_revision'
        AND old.lifecycle_updated_at=edge.observed_at
        AND old.kind=next.kind AND old.subject_key=next.subject_key
        AND next.fact_version=old.fact_version+1
      LIMIT 2""", [fromEdge,id]);
    if (rows.length != 1 || !withdrawnEdges.contains(rows.single['edge_id'])) return;
    final row = rows.single;
    final prior = MemoryItem.fromDb(row);
    if (prior.subjectKey.isNotEmpty && (await tx.query('memory_items',
        columns: ['id'], where: "kind=? AND subject_key=? AND status='active' "
          "AND semantic_type='current_fact' AND $readableMemory",
        whereArgs: [prior.kind, prior.subjectKey], limit: 1)).isNotEmpty) return;

    final context = MemorySourceContext.decode(row['edge_context'] as String? ?? '');
    final before = context['change_before_v1'];
    final restore = <String,Object?>{
      'status':'active', 'superseded_by':null, 'supersession_reason':'unknown',
    };
    if (before is Map) {
      if (before['updated_at'] is! int || before['spontaneous_salience'] is! num ||
          before['lifecycle_source'] is! String ||
          (before['lifecycle_updated_at'] != null && before['lifecycle_updated_at'] is! int) ||
          !MemoryLifecyclePolicy.attentionStates.contains(before['attention_state']) ||
          !MemoryLifecyclePolicy.recallPolicies.contains(before['recall_policy'])) return;
      for (final key in ['updated_at','attention_state','recall_policy',
          'spontaneous_salience','lifecycle_source','lifecycle_updated_at']) {
        restore[key] = before[key];
      }
      final reconstructed = MemoryItem.fromDb({...row,...restore});
      if (MemoryRevisionSnapshot.capture(reconstructed).token != before['token']) return;
    } else {
      // A pre-610 change retained the old text, but not its old attention
      // settings. Restore only the fact, without reactivating any reminder.
      if (context.containsKey('change_before_v1')) return;
      restore['lifecycle_source'] = 'remaining_evidence';
    }
    restore['updated_at'] = DateTime.now().millisecondsSinceEpoch;
    await tx.update('memory_items',restore,where:'id=?',whereArgs:[prior.id]);
  }

  static Future<void> recomputePersonalityCandidate(
      DatabaseExecutor txn, String candidateId, int nowMs) async {
    final rows = await txn.query('personality_learning_evidence',
        where: 'candidate_id = ?', whereArgs: [candidateId],
        orderBy: 'observed_at DESC');
    final aggregate = rows.isEmpty
        ? const <String, Object?>{'status': 'retired'}
        : PersonalityLearningLifecycle.reduce(rows);
    await txn.update('personality_learning_candidates', {
      ...aggregate, 'updated_at': nowMs,
    }, where: 'id = ?', whereArgs: [candidateId]);
  }

  static Future<Set<String>> revoke(DatabaseExecutor txn, String sourceId, int revision, {bool keepUserBasis = true}) async {
    final tables = (await txn.rawQuery("SELECT name FROM sqlite_master WHERE type='table'")).map((r) => r['name']).toSet();
    if (!tables.contains('derived_source_links')) return const <String>{};
    if (tables.contains('settings')) {
      await WishStore.reconcile(txn, revoked: sourceId, revision: revision);
    }
    if (tables.containsAll(['unfinished_threads','settings'])) {
      await ThreadUndo.revoke(txn, sourceId, revision, keepUserBasis: keepUserBasis);
    }
    if (!keepUserBasis && tables.containsAll(['interaction_sessions', 'settings'])) {
      await InteractionSessionUndo.revoke(txn, sourceId, revision);
    }
    final withdrawnEdges = <String>{}, changedVersions = <String,String>{};
    final links = await txn.query('derived_source_links',
      where: 'source_id = ? AND source_revision = ? AND valid = 1', whereArgs: [sourceId, revision]);
    final memories = <String>{}, candidates = <String>{};
    for (final link in links) {
      if (keepUserBasis && link['dependency_role'] == 'user_basis' || link['dependency_role'] == 'external_outcome') continue;
      final kind = link['owner_kind'], id = link['owner_id'];
      if (kind == 'memory_evidence') {
        final rows = await txn.query('memory_evidence', columns: ['memory_id','relation'],
          where: "id = ? AND source_valid=1 AND NOT EXISTS (SELECT 1 FROM derived_source_links x "
            "WHERE x.owner_kind='memory_evidence' AND x.owner_id=memory_evidence.id "
            "AND x.dependency_role='external_outcome' AND x.valid=1)", whereArgs: [id]);
        if (rows.isEmpty) continue;
        final memoryId = rows.single['memory_id'] as String;
        memories.add(memoryId);
        final relation = rows.single['relation'] as String? ?? '';
        if (relation.startsWith('change_from:')) changedVersions[memoryId] = id as String;
        if (relation.startsWith('change_to:')) withdrawnEdges.add(id as String);
        await txn.update('memory_evidence', {'source_valid': 0}, where: 'id = ?', whereArgs: [id]);
      } else if (kind == 'summary') {
        await txn.update('conversation_summaries', {'source_valid': 0}, where: 'id = ?', whereArgs: [id]);
        if (tables.contains('conversation_summary_sources')) {
          await txn.rawUpdate("UPDATE conversation_summary_sources SET state = 'pending', covered_batch_hash = '' "
            "WHERE covered_batch_hash IN (SELECT source_batch_hash FROM conversation_summaries WHERE id = ? AND source_batch_hash <> '') "
            "AND message_id <> ? AND EXISTS (SELECT 1 FROM messages m WHERE m.id=conversation_summary_sources.message_id)", [id, sourceId]);
        }
      } else if (kind == 'personality_evidence') {
        final rows = await txn.query('personality_learning_evidence', columns: ['candidate_id'], where: 'id = ?', whereArgs: [id]);
        candidates.addAll(rows.map((r) => r['candidate_id'] as String));
        await txn.update('personality_learning_evidence', {'source_valid': 0}, where: 'id = ?', whereArgs: [id]);
      }
    }
    await txn.update('derived_source_links', {'valid': 0},
      where: keepUserBasis ? 'source_id = ? AND source_revision = ? AND dependency_role NOT IN (?, ?)' : 'source_id = ? AND source_revision = ? AND dependency_role != ?',
      whereArgs: [sourceId, revision, if (keepUserBasis) 'user_basis', 'external_outcome']);
    if (!keepUserBasis && tables.contains('personality_learning_evidence')) {
      // Before user stamps had their own links only interpretation context
      // was linked. Verify the archived user stamp, never match by wording.
      final rows = await txn.query('personality_learning_evidence',
        columns: ['id','candidate_id','source_stamp_json'],
        where: 'source_message_id=? AND source_valid=1', whereArgs: [sourceId]);
      for (final row in rows) {
        final raw = row['source_stamp_json'] as String? ?? '';
        final stamp = PersonalityLearningLifecycle.metadata(raw);
        if (raw.isEmpty ? revision != 0 :
            stamp['id'] != sourceId || stamp['revision'] != revision) continue;
        await txn.update('personality_learning_evidence', {'source_valid': 0},
          where: 'id=?', whereArgs: [row['id']]);
        candidates.add(row['candidate_id'] as String);
      }
    }
    // Legacy rows have no per-source links. Match only the exact ID and
    // revision. IDs may contain SQL wildcard characters or share a prefix.
    if (tables.containsAll(['memory_evidence', 'memory_items']) &&
        (keepUserBasis || revision == 0)) {
      final keys = ['conversation_turn:$sourceId@r$revision',
        if (revision==0) 'conversation_turn:$sourceId'];
      final match = keepUserBasis
          ? List.filled(keys.length, '(e.source=? OR (e.source>=? AND e.source<?))').join(' OR ')
          : "m.source_user_message_id=? AND m.source=e.source AND e.source GLOB 'conversation_turn:*'";
      final legacy = await txn.rawQuery("""
        SELECT e.id,e.memory_id,e.source_context_json,m.kind,m.source_user_message_id
        FROM memory_evidence e JOIN memory_items m ON m.id=e.memory_id
        WHERE e.source_valid=1 AND ($match)
        AND NOT EXISTS (SELECT 1 FROM derived_source_links l
          WHERE l.owner_kind='memory_evidence' AND l.owner_id=e.id)""",
        keepUserBasis ? [for (final k in keys) ...[k,'$k|','$k}']] : [sourceId]);
      for (final row in legacy) {
        Map data = const {};
        try { final raw = jsonDecode(row['source_context_json'] as String? ?? ''); if (raw is Map) data = raw; } catch (_) {}
        if (data['dependency']=='external_outcome' || (keepUserBasis &&
            (data['dependency']=='user_basis' ||
            (const {'user_profile','preference'}.contains(row['kind']) &&
             (row['source_user_message_id'] as String? ?? '').isNotEmpty)))) continue;
        await txn.update('memory_evidence', {'source_valid': 0}, where: 'id = ?', whereArgs: [row['id']]);
        memories.add(row['memory_id'] as String);
      }
    }
    for (final id in memories) {
      await _refreshSupport(txn, id);
    }
    for (final change in changedVersions.entries) {
      await _undoChange(txn,change.key,change.value,withdrawnEdges);
    }
    for (final id in candidates) {
      await recomputePersonalityCandidate(txn, id, DateTime.now().millisecondsSinceEpoch);
    }
    // Legacy summaries are range-only: withdraw affected material without
    // manufacturing a precise source manifest retroactively.
    final source = await txn.query('messages', columns: ['created_at'], where: 'id = ?', whereArgs: [sourceId]);
    if (source.isNotEmpty && tables.contains('conversation_summaries')) await txn.rawUpdate('UPDATE conversation_summaries SET source_valid = 0 '
      "WHERE source_manifest_json = '' AND from_at <= ? AND to_at >= ?", [source.single['created_at'], source.single['created_at']]);
    return candidates;
  }
}
