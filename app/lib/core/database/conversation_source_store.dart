import 'derived_source_store.dart';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../models/world_book_turn_context.dart';
import '../models/chat_message.dart';
import '../models/message_attachment.dart';

/// Local, read-only validation using the caller's transaction. Never performs
/// network work or opens another database connection.
typedef LocalSourceGuard = Future<bool> Function(DatabaseExecutor txn);

class ConversationSourceMaterial {
  const ConversationSourceMaterial({required this.message, required this.source,
      this.personalExcerpt=false});
  // An excerpt has the same edit/withdrawal guard as its complete source,
  // but must never reuse an embedding of the unfiltered original.
  final bool personalExcerpt;
  final ChatMessage message;
  final QualifiedConversationSource source;
}

/// A local capability for one complete message, independent of whether the
/// surrounding turn is eligible for background factual learning.
class ConversationSourceStamp {
  const ConversationSourceStamp({
    required this.id,
    required this.role,
    required this.contentHash,
    required this.observedAt,
    this.revision = 0,
    this.ingestSeq = 0,
  });

  final String id, role, contentHash;
  final DateTime observedAt;
  final int revision, ingestSeq;

  Future<bool> matches(DatabaseExecutor db) async {
    final live = await ConversationSourceStore.captureMessage(db, id);
    return live != null && live.role == role && live.revision == revision &&
        live.contentHash == contentHash;
  }

  /// Background material must still be the captured ingestion version. Bare
  /// matches deliberately preserves G2 user authorization across pair changes.
  Future<bool> matchesCapturedVersion(DatabaseExecutor db) async {
    if (ingestSeq <= 0) return false;
    final live = await ConversationSourceStore.captureMessage(db, id);
    return live != null && live.role == role && live.revision == revision &&
        live.contentHash == contentHash && live.ingestSeq == ingestSeq;
  }

  Map<String, Object?> toJson() => {
    'contract': 1, 'id': id, 'role': role, 'revision': revision,
    'content_hash': contentHash,
    'observed_at': observedAt.millisecondsSinceEpoch, 'ingest_seq': ingestSeq,
  };

  static ConversationSourceStamp? fromJson(Object? raw) {
    if (raw is! Map || raw['contract'] != 1 || raw['id'] is! String ||
        (raw['id'] as String).isEmpty ||
        !const {'user', 'assistant'}.contains(raw['role']) ||
        raw['content_hash'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(raw['content_hash'] as String) ||
        raw['observed_at'] is! int || raw['revision'] is! int ||
        (raw['revision'] as int) < 0 ||
        (raw.containsKey('ingest_seq') &&
          (raw['ingest_seq'] is! int || (raw['ingest_seq'] as int) < 0))) return null;
    return ConversationSourceStamp(id: raw['id'] as String,
      role: raw['role'] as String, contentHash: raw['content_hash'] as String,
      observedAt: DateTime.fromMillisecondsSinceEpoch(raw['observed_at'] as int),
      revision: raw['revision'] as int,
      ingestSeq: raw['ingest_seq'] as int? ?? 0);
  }
}

enum ConversationSourceEligibility { ordinary, roleplay, unresolved }

class QualifiedConversationSource {
  const QualifiedConversationSource({required this.stamp,
    required this.eligibility, required this.eligibilityToken,
    required this.reason, this.userMessageId, this.assistantMessageId});

  final ConversationSourceStamp stamp;
  final ConversationSourceEligibility eligibility;
  final String eligibilityToken, reason;
  final String? userMessageId, assistantMessageId;
  bool get isOrdinary => eligibility == ConversationSourceEligibility.ordinary;
  bool get mayGrow => isOrdinary && reason!='qq_reference_assistant';

  Future<bool> matches(DatabaseExecutor db) async {
    if (!await stamp.matchesCapturedVersion(db)) return false;
    final live = await ConversationSourceStore.qualifyMessage(db, stamp.id);
    return live != null && live.eligibilityToken == eligibilityToken &&
        live.stamp.contentHash == stamp.contentHash &&
        live.stamp.revision == stamp.revision;
  }

  Map<String, Object?> toJson() => {'stamp': stamp.toJson(),
    'eligibility': eligibility.name, 'token': eligibilityToken, 'reason': reason,
    'user_id': userMessageId, 'assistant_id': assistantMessageId};

  static QualifiedConversationSource? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final stamp = ConversationSourceStamp.fromJson(raw['stamp']);
    final eligibility = ConversationSourceEligibility.values.where((v) => v.name == raw['eligibility']).firstOrNull;
    if (stamp == null || eligibility == null || raw['reason'] is! String ||
        raw['token'] is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(raw['token'] as String) ||
        (raw['user_id'] != null && raw['user_id'] is! String) ||
        (raw['assistant_id'] != null && raw['assistant_id'] is! String)) return null;
    return QualifiedConversationSource(stamp: stamp, eligibility: eligibility,
      eligibilityToken: raw['token'] as String, reason: raw['reason'] as String,
      userMessageId: raw['user_id'] as String?, assistantMessageId: raw['assistant_id'] as String?);
  }
}

class QualifiedConversationBatch {
  const QualifiedConversationBatch({required this.sources,
    required this.lastScannedSeq});
  final List<QualifiedConversationSource> sources;
  final int lastScannedSeq;
}

/// Call capture/qualify and their final matches with the caller's transaction
/// when an atomic snapshot or write decision is required. No model-supplied
/// hash, inferred form, or clipped text is used as authority here.
class ConversationSourceStore {
  static const sequenceKey = 'message_source_seq_v1';
  static const legacySummaryCoveredKey = 'conversation_summary_legacy_covered_seq_v1';
  // Durable reply revisions are added by G5; until then legacy/current stamps
  // carry revision 0 and still verify the complete local semantic hash.
  static const messageColumns = ['id', 'role', 'content', 'created_at',
    'is_proactive', 'expects_reply', 'worldbook_context_json',
    'form_context_json', 'source_ingest_seq', 'source_revision'];

  static Object? _canonical(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return {for (final key in keys) key: _canonical(value[key])};
    }
    if (value is List) return value.map(_canonical).toList();
    return value;
  }

  static Object? _json(Object? value) {
    if (value is! String || value.isEmpty) return '';
    try { return _canonical(jsonDecode(value)); } catch (_) { return value; }
  }

  static String _hash(Object? value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();

  static Object _messageSemantics(Map<String, Object?> row) => [
    row['id'], row['role'], row['content'] ?? '', row['created_at'],
    row['is_proactive'] ?? 0, row['expects_reply'] ?? 1,
    _json(row['worldbook_context_json']), _json(row['form_context_json']),
  ];

  static Object _attachmentSemantics(Map<String, Object?> a) => [
    a['id'], a['kind'], a['blob_id'] ?? '', a['mime_type'],
    a['byte_size'], a['width'], a['height'], a['source'],
    a['vision_status'], a['vision_summary'] ?? '',
  ];

  /// Compare the complete object handed to a consumer with a same-transaction
  /// source capability. A matching clipped prompt is insufficient authority.
  static String messageHash(ChatMessage message) {
    final attachments = message.attachments.toList()..sort((a,b) => a.id.compareTo(b.id));
    return _hash([1, _messageSemantics(message.toDb()),
      attachments.map((a) => _attachmentSemantics(a.toDb())).toList()]);
  }

  static Future<ConversationSourceStamp?> captureMessage(
      DatabaseExecutor db, String id) async {
    final rows = await db.query('messages', columns: messageColumns, where: 'id = ?',
      whereArgs: [id], limit: 1);
    if (rows.isEmpty || !const {'user', 'assistant'}.contains(rows.first['role'])) return null;
    final row = rows.single;
    final attachments = await db.query('message_attachments',
      where: 'message_id = ?', whereArgs: [id], orderBy: 'id ASC');
    return _stamp(row, attachments);
  }

  static ConversationSourceStamp _stamp(Map<String, Object?> row,
      List<Map<String, Object?>> attachments) {
    // Paths, retry counters and analysis timestamps are not semantic identity.
    // Legacy blobs without a stored content id remain unknown, never guessed.
    // Existing stored stamps use ID-canonical hashing. Keep that contract
    // without sorting the presentation list passed to recall and extraction.
    final canonical = attachments.length < 2 ? attachments :
        (attachments.toList()..sort((a, b) =>
            (a['id'] as String).compareTo(b['id'] as String)));
    final material = canonical.map(_attachmentSemantics).toList();
    return ConversationSourceStamp(id: row['id'] as String, role: row['role'] as String,
      contentHash: _hash([1, _messageSemantics(row), material]),
      observedAt: DateTime.fromMillisecondsSinceEpoch((row['created_at'] as num).toInt()),
      revision: (row['source_revision'] as num?)?.toInt() ?? 0,
      ingestSeq: (row['source_ingest_seq'] as num?)?.toInt() ?? 0);
  }

  static Future<ConversationSourceMaterial?> captureMaterial(
      DatabaseExecutor txn, String id) async {
    return (await materialsById(txn, [id])).firstOrNull;
  }

  static Future<List<ConversationSourceMaterial>> recentMaterials(
      DatabaseExecutor txn, {int limit = 64, DateTime? notBefore, DateTime? notAfter}) async {
    final rows = await txn.query('messages',
      where: "role IN ('user','assistant')"
        "${notBefore == null ? '' : ' AND created_at >= ?'}"
        "${notAfter == null ? '' : ' AND created_at <= ?'}",
      whereArgs: [if (notBefore != null) notBefore.millisecondsSinceEpoch,
        if (notAfter != null) notAfter.millisecondsSinceEpoch],
      orderBy: 'created_at DESC, id DESC', limit: limit.clamp(1, 256).toInt());
    return _materials(txn, rows.reversed.toList());
  }

  static Future<List<ConversationSourceMaterial>> materialsById(
      DatabaseExecutor txn, Iterable<String> ids, {bool transcriptOnly = false}) async {
    final keys = ids.toSet().toList();
    final result = <ConversationSourceMaterial>[];
    for (var start = 0; start < keys.length; start += 256) {
      final chunk = keys.skip(start).take(256).toList();
      final rows = await txn.query('messages',
        columns: transcriptOnly ? messageColumns : null,
        where: "role IN ('user','assistant') AND id IN (${_slots(chunk.length)})",
        whereArgs: chunk);
      final byId = {for (final row in rows) row['id']: row};
      result.addAll(await _materials(txn, [
        for (final id in chunk) if (byId[id] case final row?) row,
      ]));
    }
    return result;
  }

  static String _slots(int count) => List.filled(count, '?').join(',');

  static Future<Map<String, List<Map<String, Object?>>>> _attachments(
      DatabaseExecutor txn, List<String> ids) async {
    final rows = await txn.query('message_attachments',
      where: 'message_id IN (${_slots(ids.length)})', whereArgs: ids, orderBy: 'created_at ASC, id ASC');
    final byMessage = <String,List<Map<String,Object?>>>{};
    for (final row in rows) {
      (byMessage[row['message_id'] as String] ??= []).add(row);
    }
    return byMessage;
  }

  static Future<List<ConversationSourceMaterial>> _materials(
      DatabaseExecutor txn, List<Map<String, Object?>> rows) async {
    if (rows.isEmpty) return [];
    final ids = [for (final row in rows) row['id'] as String];
    final attachments = await _attachments(txn, ids);
    final relations = await _relations(txn, ids);
    return [
      for (final row in rows)
        if (relations[row['id']] case final relation?)
          ConversationSourceMaterial(message: ChatMessage.fromDb(row,
              attachments: (attachments[row['id']] ?? const []).map(MessageAttachment.fromDb).toList()),
            source: _qualified(row, attachments[row['id']] ?? const [], relation,
              includeSequenceInToken: true)),
    ];
  }

  static bool _roleplay(Map<String, Object?> row) =>
      WorldBookTurnContext.decode(row['worldbook_context_json'] as String? ?? '').hasRoleplay;

  // Resolve peers against the whole history even when only a bounded set of
  // messages is requested. Durable jobs win over legacy adjacency. For legacy
  // turns an opposite role in the same millisecond makes ordering unknowable.
  static Future<Map<String,Map<String,Object?>>> _relations(
      DatabaseExecutor db, List<String> ids) async {
    final hasQq = (await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='qq_receipts' LIMIT 1")).isNotEmpty;
    final qq = hasQq ? '''EXISTS (SELECT 1 FROM qq_receipts q
      WHERE q.message_id=m.id AND q.message_revision=coalesce(m.source_revision,0))''' : '0';
    String adjacent(String sign, String order) => '''(SELECT n.id FROM messages n
      WHERE n.is_proactive=0 AND n.role IN ('user','assistant')
        AND n.created_at $sign= m.created_at
        AND (n.created_at $sign m.created_at OR n.id $sign m.id)
      ORDER BY n.created_at $order,n.id $order LIMIT 1)''';
    final rows = await db.rawQuery('''
      SELECT m.id, COALESCE(u.id,a.id) AS job_id, COALESCE(u.status,a.status) AS job_status,
        p.id AS peer_id,p.role,p.is_proactive,p.worldbook_context_json,p.source_revision,p.source_ingest_seq,
        EXISTS (SELECT 1 FROM messages n WHERE n.created_at=m.created_at AND n.is_proactive=0
          AND n.role=CASE m.role WHEN 'user' THEN 'assistant' ELSE 'user' END) AS ambiguous,
        $qq AS qq_used
      FROM messages m
      LEFT JOIN generation_jobs u ON m.role='user' AND u.user_message_id=m.id
      LEFT JOIN generation_jobs a ON m.role='assistant' AND a.assistant_message_id=m.id
      LEFT JOIN messages p ON p.id=CASE
        WHEN m.is_proactive=1 THEN NULL
        WHEN u.id IS NOT NULL THEN u.assistant_message_id
        WHEN a.id IS NOT NULL THEN a.user_message_id
        WHEN m.role='user' THEN ${adjacent('>', 'ASC')}
        ELSE ${adjacent('<', 'DESC')} END
      WHERE m.id IN (${_slots(ids.length)})
    ''', ids);
    return {for (final row in rows) row['id'] as String: row};
  }

  static Future<QualifiedConversationSource?> qualifyMessage(
      DatabaseExecutor db, String id, {bool includeSequenceInToken = true}) async {
    final rows = await db.query('messages', columns: messageColumns, where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty || !const {'user','assistant'}.contains(rows.single['role'])) return null;
    final attachments = await _attachments(db, [id]);
    final relation = (await _relations(db, [id]))[id];
    if (relation == null) return null;
    return _qualified(rows.single, attachments[id] ?? const [], relation,
      includeSequenceInToken: includeSequenceInToken);
  }

  static QualifiedConversationSource _qualified(Map<String,Object?> row,
      List<Map<String,Object?>> attachments, Map<String,Object?> relation,
      {required bool includeSequenceInToken}) {
    final stamp = _stamp(row, attachments);
    final fromUser = stamp.role == 'user';
    Map<String, Object?>? user = fromUser ? row : null;
    Map<String, Object?>? assistant = fromUser ? null : row;
    String? jobId, jobStatus;
    var reason = 'legacy_unmarked';
    var eligibility = ConversationSourceEligibility.ordinary;
    if (_roleplay(row)) {
      eligibility = ConversationSourceEligibility.roleplay;
      reason = 'own_roleplay';
    } else if (row['is_proactive'] == 1) {
      reason = 'standalone_proactive';
    } else {
      jobId = relation['job_id'] as String?;
      jobStatus = relation['job_status'] as String?;
      final peer = relation['peer_id'] == null ? null : {...relation,'id':relation['peer_id']};
      if (jobId != null) {
        if (fromUser) { assistant = peer; } else { user = peer; }
        if (peer != null && _roleplay(peer)) {
          eligibility = ConversationSourceEligibility.roleplay;
          reason = 'paired_roleplay';
        } else if (jobStatus != 'completed' || user?['role'] != 'user' ||
            assistant?['role'] != 'assistant' || assistant?['is_proactive'] == 1) {
          eligibility = ConversationSourceEligibility.unresolved;
          reason = 'incomplete_durable_turn';
        } else { reason = 'durable_pair'; }
      } else if (relation['ambiguous'] == 1) {
        eligibility = ConversationSourceEligibility.unresolved;
        reason = 'legacy_pair_order_unknown';
      } else if (peer != null && peer['role'] == (fromUser ? 'assistant' : 'user')) {
        if (fromUser) { assistant = peer; } else { user = peer; }
        if (_roleplay(peer)) {
          eligibility = ConversationSourceEligibility.roleplay;
          reason = 'legacy_paired_roleplay';
        } else { reason = 'legacy_pair'; }
      }
    }
    if (eligibility == ConversationSourceEligibility.ordinary && fromUser &&
        attachments.any((a) => const {'pending','analyzing'}.contains(a['vision_status']))) {
      eligibility = ConversationSourceEligibility.unresolved;
      reason = 'vision_pending';
    }
    if (eligibility == ConversationSourceEligibility.ordinary && !fromUser && relation['qq_used'] == 1) {
      reason = 'qq_reference_assistant';
    }
    Object? provenance(Map<String, Object?>? m) => m == null ? null : [
      m['id'], m['role'], m['is_proactive'], _json(m['worldbook_context_json']),
      m['source_revision'] ?? 0,
      if (includeSequenceInToken) m['source_ingest_seq'] ?? 0,
    ];
    return QualifiedConversationSource(stamp: stamp, eligibility: eligibility,
      reason: reason, userMessageId: user?['id'] as String?,
      assistantMessageId: assistant?['id'] as String?,
      eligibilityToken: _hash([1, eligibility.name, reason,
        jobId, jobStatus, provenance(user), provenance(assistant)]));
  }

  /// One-time notebook migration only. Older commits requeued the unchanged
  /// assistant immediately preceding a new durable turn. Reconstruct both old
  /// qualifications, including the original job, roles, QQ usage, hashes,
  /// revisions and attachment material. Never relax matches() for live work.
  static Future<({QualifiedConversationSource user, QualifiedConversationSource assistant})?>
      recoverNotebookPair(DatabaseExecutor db, QualifiedConversationSource u,
          QualifiedConversationSource a) async {
    final uid = u.stamp.id, aid = a.stamp.id;
    if (!u.isOrdinary || !a.isOrdinary || u.reason != 'durable_pair' ||
        u.stamp.role != 'user' || a.stamp.role != 'assistant' ||
        u.stamp.ingestSeq <= 0 || a.stamp.ingestSeq <= 0) return null;
    final rows = await db.query('messages', columns: messageColumns,
      where: 'id IN (?, ?)', whereArgs: [uid,aid]);
    if (rows.length != 2) return null;
    final user = rows.singleWhere((m) => m['id'] == uid);
    final assistant = rows.singleWhere((m) => m['id'] == aid);
    final seq = assistant['source_ingest_seq'] as int;
    if (seq <= a.stamp.ingestSeq) return null;
    final relations = await _relations(db, [uid,aid]);
    final ur = relations[uid], ar = relations[aid];
    if (ur == null || ar == null || ur['peer_id'] != aid || ar['peer_id'] != uid ||
        ur['job_id'] == null || ur['job_id'] != ar['job_id'] || ur['job_status'] != 'completed') {
      return null;
    }
    final files = await _attachments(db, [uid,aid]);
    QualifiedConversationSource asUser(Map<String,Object?> relation) =>
        _qualified(user, files[uid] ?? const [], relation, includeSequenceInToken:true);
    QualifiedConversationSource asAssistant(Map<String,Object?> row) =>
        _qualified(row, files[aid] ?? const [], ar, includeSequenceInToken:true);
    final oldUser = asUser({...ur, 'source_ingest_seq':a.stamp.ingestSeq});
    final oldAssistant = asAssistant({...assistant, 'source_ingest_seq':a.stamp.ingestSeq});
    if (_hash(oldUser.toJson()) != _hash(u.toJson()) ||
        _hash(oldAssistant.toJson()) != _hash(a.toJson())) return null;

    // Require the specific earlier requeue signature. The next ordinary
    // message must be a completed turn's user, and the relative order of
    // the three consecutive sequence numbers must match _requeue's ID sort.
    final next = await db.rawQuery('''
      SELECT m.id,m.source_ingest_seq,j.assistant_message_id,j.status
      FROM messages m LEFT JOIN generation_jobs j ON j.user_message_id=m.id
      WHERE m.is_proactive=0 AND m.role IN ('user','assistant') AND m.created_at>?
      ORDER BY m.created_at,m.id LIMIT 1
    ''', [assistant['created_at']]);
    if (next.isEmpty || next.single['status']!='completed') return null;
    final nextUser = next.single['id'] as String;
    final nextReply = next.single['assistant_message_id'];
    if (nextReply is! String || nextReply == aid) return null;
    final order = [aid,nextUser,nextReply]..sort();
    if (seq - (next.single['source_ingest_seq'] as int) !=
        order.indexOf(aid) - order.indexOf(nextUser)) return null;
    return (user:asUser(ur), assistant:asAssistant(assistant));
  }

  static Future<QualifiedConversationBatch> scanAfter(DatabaseExecutor db,
      {required int afterSeq, int limit = 64}) async {
    final rows = await db.query('messages', columns: ['id', 'source_ingest_seq'],
      where: 'source_ingest_seq > ?', whereArgs: [afterSeq],
      orderBy: 'source_ingest_seq ASC', limit: limit.clamp(1, 256).toInt());
    final sources = <QualifiedConversationSource>[];
    for (final row in rows) {
      final source = await qualifyMessage(db, row['id'] as String);
      if (source != null) sources.add(source);
    }
    return QualifiedConversationBatch(sources: sources,
      lastScannedSeq: rows.isEmpty ? afterSeq : (rows.last['source_ingest_seq'] as num).toInt());
  }

  static Future<int> _nextSequence(DatabaseExecutor db) async {
    final raw = await db.query('settings', columns: ['value'],
      where: 'key = ?', whereArgs: [sequenceKey], limit: 1);
    final saved = raw.isEmpty ? 0 : int.tryParse(raw.single['value'] as String? ?? '') ?? 0;
    final maximum = Sqflite.firstIntValue(await db.rawQuery(
      'SELECT MAX(source_ingest_seq) FROM messages WHERE source_ingest_seq > 0')) ?? 0;
    final consumed = await _consumedSequenceCeiling(db);
    final current = saved > maximum ? saved : maximum;
    final next = (consumed > current ? consumed : current) + 1;
    await db.insert('settings', {'key': sequenceKey, 'value': '$next'},
      conflictAlgorithm: ConflictAlgorithm.replace);
    return next;
  }

  static Future<int> _consumedSequenceCeiling(DatabaseExecutor db) async {
    final rows = await db.query('settings', columns: ['key', 'value'],
      where: 'key IN (?, ?, ?, ?, ?)', whereArgs: [legacySummaryCoveredKey,
        'conversation_summary_scan_state_v1', 'moe_shadow_scan_v1', 'nightly_dream_state_v1', 'creative_inspiration_v1']);
    var maximum = 0;
    void include(Object? value) { if (value is int && value > maximum) maximum = value; }
    for (final row in rows) {
      final raw = row['value'] as String? ?? '';
      if (row['key'] == legacySummaryCoveredKey) { include(int.tryParse(raw)); continue; }
      try {
        final value = jsonDecode(raw);
        if (value is! Map) continue;
        if ((row['key'] == 'nightly_dream_state_v1' || row['key'] == 'creative_inspiration_v1') && value['cursor'] is Map) include(value['cursor']['chat_seq']);
        if (row['key'] == 'conversation_summary_scan_state_v1') include(value['scan_seq']);
        if (row['key'] == 'moe_shadow_scan_v1' && value['schema'] == 1) {
          include(value['after_seq']); include(value['legacy_ceiling']);
        }
      } catch (_) { /* invalid cursors are unknown, not fabricated sequence ids */ }
    }
    return maximum;
  }

  /// Must share the caller's transaction with the message and any attachments.
  static Future<int> insertMessage(DatabaseExecutor db, Map<String, Object?> row,
      {ConflictAlgorithm conflictAlgorithm = ConflictAlgorithm.abort}) async {
    final old = await db.query('messages', columns: messageColumns,
      where: 'id = ?', whereArgs: [row['id']], limit: 1);
    if (old.isNotEmpty && conflictAlgorithm == ConflictAlgorithm.ignore) return 0;
    final unchanged = old.isNotEmpty && conflictAlgorithm == ConflictAlgorithm.replace &&
        _hash(_messageSemantics(old.single)) == _hash(_messageSemantics(row));
    final affected = unchanged ? <String>{} : await _affectedSources(db, row);
    if (!unchanged && old.isNotEmpty) affected.addAll(await _affectedSources(db, old.single));
    final before = await _qualificationTokens(db, affected);
    final seq = unchanged && (old.single['source_ingest_seq'] as num? ?? 0) > 0
        ? (old.single['source_ingest_seq'] as num).toInt() : await _nextSequence(db);
    final revisionRows = await db.query('settings', columns: ['value'], where: 'key = ?', whereArgs: ['message_source_revision_v1:${row['id']}']);
    final tombstone = revisionRows.isEmpty ? -1 : int.tryParse(revisionRows.single['value'] as String? ?? '') ?? -1;
    final previousRevision = old.isEmpty ? 0 : (old.single['source_revision'] as num?)?.toInt() ?? 0;
    final requestedRevision = (row['source_revision'] as num?)?.toInt() ?? 0;
    final nextRevision = old.isEmpty ? (requestedRevision > tombstone ? requestedRevision : tombstone + 1) :
        unchanged ? previousRevision : previousRevision + 1;
    if (!unchanged && old.isNotEmpty) await DerivedSourceStore.revoke(db, row['id'] as String, previousRevision, keepUserBasis: old.single['role'] != 'user');
    await db.insert('settings', {'key': 'message_source_revision_v1:${row['id']}', 'value': nextRevision.toString()}, conflictAlgorithm: ConflictAlgorithm.replace);
    final result = await db.insert('messages', {...row, 'source_ingest_seq': seq, 'source_revision': nextRevision},
      conflictAlgorithm: conflictAlgorithm);
    affected.remove(row['id']);
    final after = await _qualificationTokens(db, affected);
    await _requeue(db, affected.where((id) => before[id] != after[id]).toSet());
    return result;
  }

  /// A semantic attachment/qualification change makes an existing id visible
  /// to forward scanners again. Maintenance paths alone must not call this.
  static Future<void> sourceChanged(DatabaseExecutor db, String messageId,
      {bool qualificationChanged = false}) async {
    final rows = await db.query('messages', columns: messageColumns, where: 'id = ?',
      whereArgs: [messageId], limit: 1);
    if (rows.isEmpty) return;
    final affected = {messageId};
    if (qualificationChanged) {
      // Commit/restart changes the qualification of this durable pair. Its
      // previous neighbour has not changed. Inserts/deletes handle actual
      // adjacency changes separately (including legacy conversations).
      final pair = await db.query('generation_jobs',
        columns: ['user_message_id','assistant_message_id'],
        where: 'user_message_id=? OR assistant_message_id=?',
        whereArgs: [messageId, messageId]);
      if (pair.isEmpty) {
        affected.addAll(await _affectedSources(db, rows.single));
      } else {
        for (final job in pair) {
          affected.addAll(job.values.whereType<String>());
        }
      }
    }
    await _requeue(db, affected);
  }

  static Future<Map<String, String?>> _qualificationTokens(DatabaseExecutor db, Set<String> ids) async => {
    for (final id in ids) id: (await qualifyMessage(db, id, includeSequenceInToken: false))?.eligibilityToken,
  };

  /// Call before deletion so surviving legacy/durable peers are discoverable.
  static Future<void> sourceWillBeDeleted(DatabaseExecutor db, String id) async {
    final rows = await db.query('messages', columns: messageColumns,
      where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return;
    if (rows.single['role'] == 'user') {
      await DerivedSourceStore.revoke(db, id,
        (rows.single['source_revision'] as num?)?.toInt() ?? 0, keepUserBasis: false);
    }
    // The message is being removed, not offered for summary generation.
    if ((await db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' "
        "AND name='conversation_summary_sources'")).isNotEmpty) {
      await db.delete('conversation_summary_sources', where: 'message_id=?', whereArgs: [id]);
    }
    await db.insert('settings', {'key': 'message_source_revision_v1:$id', 'value': ((rows.single['source_revision'] as num?)?.toInt() ?? 0).toString()}, conflictAlgorithm: ConflictAlgorithm.replace);
    final affected = (await _affectedSources(db, rows.single))..remove(id);
    await _requeue(db, affected);
  }

  static Future<Set<String>> _affectedSources(DatabaseExecutor db, Map<String, Object?> row) async {
    final ids = <String>{};
    final jobs = await db.query('generation_jobs', columns: ['user_message_id', 'assistant_message_id'],
      where: 'user_message_id = ? OR assistant_message_id = ?', whereArgs: [row['id'], row['id']]);
    for (final job in jobs) {
      for (final key in const ['user_message_id', 'assistant_message_id']) {
        if (job[key] is String) ids.add(job[key] as String);
      }
    }
    if (row['is_proactive'] != 1 && const {'user', 'assistant'}.contains(row['role'])) {
      final bucket = await db.query('messages', columns: ['id'],
        where: "created_at = ? AND is_proactive = 0 AND role IN ('user','assistant')", whereArgs: [row['created_at']]);
      ids.addAll(bucket.map((r) => r['id'] as String));
      for (final before in const [true, false]) {
        final peer = await db.rawQuery('SELECT id FROM messages WHERE is_proactive = 0 '
          'AND role IN (\'user\',\'assistant\') AND created_at ${before ? '<' : '>'} ? '
          'ORDER BY created_at ${before ? 'DESC' : 'ASC'}, id ${before ? 'DESC' : 'ASC'} LIMIT 1',
          [row['created_at']]);
        ids.addAll(peer.map((r) => r['id'] as String));
      }
    }
    return ids;
  }

  static Future<void> _requeue(DatabaseExecutor db, Set<String> ids) async {
    for (final id in ids.toList()..sort()) {
      if ((await db.query('messages', columns: ['id'], where: 'id = ?', whereArgs: [id], limit: 1)).isEmpty) continue;
      await db.update('messages', {'source_ingest_seq': await _nextSequence(db)},
        where: 'id = ?', whereArgs: [id]);
    }
  }

  static Future<void> ensureSchema(DatabaseExecutor db) async {
    final columns = (await db.rawQuery('PRAGMA table_info(messages)'))
        .map((r) => r['name']).toSet();
    if (!columns.containsAll(['id', 'created_at']) ||
        (await db.rawQuery('PRAGMA table_info(settings)')).isEmpty) return;
    if (!columns.contains('source_revision')) await db.execute('ALTER TABLE messages ADD COLUMN source_revision INTEGER NOT NULL DEFAULT 0');
    if (!columns.contains('source_ingest_seq')) {
      await db.execute('ALTER TABLE messages ADD COLUMN source_ingest_seq INTEGER NOT NULL DEFAULT 0');
    }
    await DerivedSourceStore.ensureSchema(db);
    // Most databases have no gaps. Keep that lookup independent of history
    // size while preserving the deterministic order for legacy rows.
    await db.execute('CREATE INDEX IF NOT EXISTS idx_message_missing_source_seq '
      'ON messages(created_at, id) WHERE source_ingest_seq <= 0');
    await initializeSequences(db);
    await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_message_source_seq '
      'ON messages(source_ingest_seq) WHERE source_ingest_seq > 0');
  }

  /// One-time legacy backfill, or validation after an atomic snapshot import.
  /// Existing positive sequences and the saved high-water mark are retained.
  static Future<void> initializeSequences(DatabaseExecutor db) async {
    final missing = await db.query('messages', columns: ['id'],
      where: 'source_ingest_seq <= 0', orderBy: 'created_at ASC, id ASC');
    final maximum = Sqflite.firstIntValue(await db.rawQuery(
      'SELECT MAX(source_ingest_seq) FROM messages WHERE source_ingest_seq > 0')) ?? 0;
    final old = await db.query('settings', columns: ['value'],
      where: 'key = ?', whereArgs: [sequenceKey], limit: 1);
    final saved = old.isEmpty ? 0 : int.tryParse(old.single['value'] as String? ?? '') ?? 0;
    var highWater = saved > maximum ? saved : maximum;
    final consumed = await _consumedSequenceCeiling(db);
    if (consumed > highWater) highWater = consumed;
    if (missing.isNotEmpty) {
      final backfill = db.batch();
      for (final row in missing) {
        backfill.update('messages', {'source_ingest_seq': ++highWater},
          where: 'id = ?', whereArgs: [row['id']]);
      }
      await backfill.commit(noResult: true);
    }
    if (old.isEmpty || old.single['value'] != '$highWater') {
      await db.insert('settings', {'key': sequenceKey,
        'value': '$highWater'}, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    if ((await db.query('settings', columns: ['key'], where: 'key = ?',
      whereArgs: [legacySummaryCoveredKey], limit: 1)).isEmpty) {
      final hasSummary = (await db.rawQuery('PRAGMA table_info(conversation_summaries)')).isNotEmpty;
      // Only a wholly legacy deterministic backfill is an event-time prefix.
      // Existing positive seq may be backdated; never derive a new high-water
      // mark from their event timestamps when an imported baseline is missing.
      final covered = !hasSummary || maximum > 0 ? 0 : Sqflite.firstIntValue(await db.rawQuery('''
        SELECT MAX(source_ingest_seq) FROM messages
        WHERE created_at <= (SELECT MAX(to_at) FROM conversation_summaries)''')) ?? 0;
      await db.insert('settings', {'key': legacySummaryCoveredKey, 'value': '$covered'},
        conflictAlgorithm: ConflictAlgorithm.ignore);
      if (maximum > 0 && hasSummary) await db.insert('settings', {
        'key': 'conversation_summary_legacy_baseline_unknown_v1', 'value': '1'},
        conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }
}
