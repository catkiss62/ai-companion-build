import '../database/conversation_source_store.dart';
import '../database/brain_work_fence.dart';
import 'dart:convert';
import '../database/app_database.dart';
import '../memory/memory_retrieval_policy.dart';
import '../memory/valley_memory_origin.dart';
import '../models/memory_item.dart';
import '../reflection/deep_reflection_store.dart';
import 'dream_contract.dart';
import 'dream_store.dart';

class DreamMaterial {
  DreamMaterial({
    required this.sources,
    required this.cursor,
    required this.background,
    required this.stamp,
    this.backgroundGuard,
    required this.hasBacklog,
    required this.bootstrap,
  });
  final List<DreamSource> sources;
  final Map<String, Object?> cursor;
  final List<Map<String, Object?>> background;
  final String stamp;
  final LocalSourceGuard? backgroundGuard;
  final bool hasBacklog, bootstrap;
  bool get hasNew => sources.any((s) => s.fresh);

  static Future<bool> hasUnread(AppDatabase db, Map cursor, DateTime now) async {
    final handle = await db.database;
    if ((await handle.query('messages', columns: ['id'], where: 'source_ingest_seq > ?',
        whereArgs: [DreamContract.number(cursor['chat_seq'])], limit: 1)).isNotEmpty) return true;
    final at = DreamContract.number(cursor['web_at']);
    return (await handle.query('public_web_candidates', columns: ['id'],
        where: "read_state = 'verified' AND semantic_state = 'valid' AND lifecycle_state NOT IN ('discarded','declined','user_deleted') AND (read_at > ? OR (read_at = ? AND id > ?)) AND read_at <= ?",
        whereArgs: [at, at, DreamContract.string(cursor['web_id']), now.millisecondsSinceEpoch], limit: 1)).isNotEmpty;
  }

  static Future<DreamMaterial> collect(
    AppDatabase db,
    Map<String, dynamic> state,
    DateTime now, {
    required bool weekly,
    int batchLimit = 240,
    int characterLimit = 64000,
    Map<String, Object?>? upperCursor,
  }) async {
    final handle = await db.database;
    final stamp = await DreamStore.messageStamp(handle);
    final cursor = state['cursor'] is Map
        ? Map<String, Object?>.from(state['cursor'] as Map)
        : <String, Object?>{};
    final bootstrap = cursor.isEmpty;
    final reset =
        (await db.conversationContextResetAt())?.millisecondsSinceEpoch ?? 0;
    final recentFloor = now
        .subtract(const Duration(days: 14))
        .millisecondsSinceEpoch;
    var chatAt = DreamContract.number(cursor['chat_at']);
    var chatId = DreamContract.string(cursor['chat_id']);
    if (bootstrap || reset > chatAt) {
      chatAt = reset > recentFloor ? reset : recentFloor;
      chatId = '';
    }
    var chatSeq = DreamContract.number(cursor['chat_seq']);
    if (!bootstrap && !cursor.containsKey('chat_seq')) {
      // Bridge an existing cursor through its actual last-consumed row. This
      // preserves source order even when later insertions have earlier times.
      final anchor = await handle.query('messages', columns: ['source_ingest_seq'],
        where: 'id = ?', whereArgs: [chatId], limit: 1);
      if (anchor.isNotEmpty) chatSeq = DreamContract.number(anchor.single['source_ingest_seq']);
      else {
        // A deleted legacy anchor cannot prove ingestion order. Keep the old
        // coverage boundary conservatively; do not reabsorb all old history.
        final next = await handle.rawQuery('SELECT MIN(source_ingest_seq) AS seq FROM messages '
          'WHERE created_at > ? OR (created_at = ? AND id > ?)', [chatAt,chatAt,chatId]);
        final first = DreamContract.number(next.single['seq']);
        if (first > 0) chatSeq = first - 1;
        else {
          final high = await handle.rawQuery('SELECT MAX(source_ingest_seq) AS seq FROM messages');
          chatSeq = DreamContract.number(high.single['seq']);
        }
      }
    }
    final rows = await handle.query('messages', columns: DreamStore.chatColumns,
      where: bootstrap ? 'created_at >= ? AND created_at <= ?' : 'source_ingest_seq > ?${upperCursor == null ? '' : ' AND source_ingest_seq <= ?'}',
      whereArgs: bootstrap ? [chatAt, now.millisecondsSinceEpoch] : [chatSeq, if (upperCursor != null) upperCursor['chat_seq']],
      orderBy: bootstrap ? 'source_ingest_seq DESC' : 'source_ingest_seq ASC',
      limit: bootstrap ? batchLimit.clamp(1,120).toInt() : batchLimit.clamp(1,240).toInt());
    if (bootstrap && rows.isEmpty) {
      final high = await handle.rawQuery('SELECT MAX(source_ingest_seq) AS seq FROM messages');
      chatSeq = DreamContract.number(high.single['seq']);
    }
    final ordered = bootstrap ? rows.reversed.toList() : rows;
    final excluded = await DreamStore.roleplayUsers(handle, ordered);
    final usedEvidence = DreamContract.records(state['insights'])
      .expand((i) => DreamContract.records(i['evidence'])).toList();
    final sources = <DreamSource>[];
    var chars = 0;
    var consumed = 0;
    for (final row in ordered) {
      var source = excluded.contains(row['id']) ||
          DreamContract.number(row['created_at']) < reset
          ? null : await DreamStore.eligibleChat(handle, row, fresh: true);
      final candidate = source;
      if (candidate != null && usedEvidence.any((e) => e['id'] == candidate.id && e['fingerprint'] == candidate.fingerprint)) {
        source = DreamStore.chatSource(row); // unchanged representative evidence is not a new vote
      }
      if (source != null && chars + jsonEncode(source.toJson()).length > characterLimit && consumed > 0) break;
      if (source != null) { sources.add(source); chars += jsonEncode(source.toJson()).length; }
      chatSeq = DreamContract.number(row['source_ingest_seq']);
      chatAt = DreamContract.number(row['created_at']);
      chatId = DreamContract.string(row['id']);
      consumed++;
    }
    var webAt = DreamContract.number(cursor['web_at']);
    var webId = DreamContract.string(cursor['web_id']);
    if (bootstrap) webAt = recentFloor;
    final pages = await handle.query(
      'public_web_candidates',
      columns: DreamStore.webColumns,
      where:
          "read_state = 'verified' AND semantic_state = 'valid' AND lifecycle_state NOT IN ('discarded','declined','user_deleted') AND (read_at > ? OR (read_at = ? AND id > ?)) AND read_at <= ?${upperCursor == null ? '' : ' AND (read_at < ? OR (read_at = ? AND id <= ?))'}",
      whereArgs: [webAt, webAt, webId, now.millisecondsSinceEpoch,
        if (upperCursor != null) ...[upperCursor['web_at'],upperCursor['web_at'],upperCursor['web_id']]],
      orderBy: 'read_at ASC, id ASC',
      limit: batchLimit < 240 ? 4 : 12,
    );
    // Web originals share the fresh-source budget. Do not advance the web
    // cursor over the first page deferred for the next batch. Always allow
    // one (already clipped) item so busy chat cannot starve the web lane.
    var pagesRead = 0;
    for (final row in pages) {
      final source = DreamStore.webSource(row, fresh: true);
      if (source != null) {
        final cost = jsonEncode(source.toJson()).length;
        if (chars + cost > characterLimit && pagesRead > 0) break;
        sources.add(source);
        chars += cost;
      }
      pagesRead++;
      webAt = DreamContract.number(row['read_at']);
      webId = DreamContract.string(row['id']);
    }
    final knownIds = sources.map((s) => s.id).toSet();
    // Old representative evidence is fetched from originals. It never becomes
    // fresh just because tonight's model looks at it again.
    final refs = DreamContract.records(state['insights'])
        .expand((i) => DreamContract.records(i['evidence']))
        .map((r) => DreamContract.string(r['id']))
        .toSet();
    for (final old in (await DreamStore.originals(handle, refs)).values) {
      if (knownIds.add(old.id)) sources.add(old);
    }
    // Give the first upgraded review nearby eligible originals when an old
    // bookmark no longer qualifies. Never feed its ineligible excerpt back.
    if (upperCursor == null && state['insights'] is List) {
      final priorIds = DreamContract.records(state['insights'])
          .expand((i) => DreamContract.records(i['evidence']));
      final live = {for (final source in sources) source.id: source};
      final anchors = priorIds.where((ref) => DreamContract.string(ref['id']).startsWith('chat:') &&
          live[ref['id']]?.fingerprint != ref['fingerprint']).map((ref) => DreamContract.number(ref['at']))
          .where((at) => at >= reset && at <= now.millisecondsSinceEpoch).toSet();
      for (final anchor in anchors) {
        var added = 0, offset = 0;
        while (added < 3) {
          final nearby = await handle.rawQuery(
            'SELECT ${DreamStore.chatColumns.join(',')} FROM messages WHERE role = ? AND created_at BETWEEN ? AND ? AND source_ingest_seq <= ? ORDER BY abs(created_at - ?), id LIMIT 24 OFFSET ?',
            ['user', (anchor - const Duration(minutes: 30).inMilliseconds).clamp(reset, anchor),
              (anchor + const Duration(minutes: 30).inMilliseconds).clamp(anchor, now.millisecondsSinceEpoch),
              chatSeq, anchor, offset]);
          final excludedNearby = await DreamStore.roleplayUsers(handle, nearby);
          for (final row in nearby) {
            if (knownIds.contains('chat:${row['id']}') || excludedNearby.contains(row['id'])) continue;
            final source = await DreamStore.eligibleChat(handle, row);
            if (source != null && knownIds.add(source.id)) {
              sources.add(source);
              if (++added >= 3) break;
            }
          }
          if (nearby.length < 24) break;
          offset += nearby.length;
        }
      }
    }
    final query = sources.where((s) => s.fresh).map((s) => s.text).join('\n');
    if (weekly || query.isNotEmpty) {
      final recent = await handle.query(
        'messages',
        columns: DreamStore.chatColumns,
        where: 'created_at >= ? AND created_at <= ?',
        whereArgs: [
          reset > recentFloor ? reset : recentFloor,
          now.millisecondsSinceEpoch,
        ],
        orderBy: 'created_at DESC, id DESC',
        limit: 100,
      );
      var relatedCount = 0;
      final excludedRecent = await DreamStore.roleplayUsers(handle, recent);
      for (final row in recent) {
        if (excludedRecent.contains(row['id'])) continue;
        if (knownIds.contains('chat:${row['id']}')) continue;
        // Never put not-yet-processed backlog in the old/context bucket.
        if (DreamContract.number(row['source_ingest_seq']) > chatSeq) continue;
        final pending = state['catchup'];
        if (pending is Map && pending['cursor'] is Map && pending['boundary'] is Map &&
            DreamContract.number(row['source_ingest_seq']) > DreamContract.number((pending['cursor'] as Map)['chat_seq']) &&
            DreamContract.number(row['source_ingest_seq']) <= DreamContract.number((pending['boundary'] as Map)['chat_seq'])) continue;
        final source = await DreamStore.eligibleChat(handle, row);
        if (source == null) continue;
        if (!weekly &&
            !MemoryRetrievalPolicy.hasDirectTextEvidence(query, source.text))
          continue;
        sources.add(source);
        knownIds.add(source.id);
        if (++relatedCount >= (weekly ? 24 : 12)) break;
      }
    }
    final background = <Map<String, Object?>>[];
    final valleyTopic = sources.any((s) => s.fresh &&
        (s.valley || (s.kind == 'user_text' && ValleyMemoryOrigin.topic(s.text))));
    for (final row in await handle.query(
      'memory_items',
      columns: [
        'id',
        'kind',
        'content',
        'importance',
        'tags',
        'source_context_json',
        'first_observed_at',
        'evidence_time_known',
        'created_at',
        'semantic_type',
      ],
      where:
          "status = 'active' AND source_valid = 1 AND COALESCE(source,'') NOT GLOB 'fishbowl:*' AND kind IN ('ai_self','shared_experience','preference')",
      orderBy: 'updated_at DESC',
      limit: 100,
    )) {
      final text = row['content'] as String? ?? '';
      if (row['kind'] != 'ai_self' &&
          !MemoryRetrievalPolicy.hasDirectTextEvidence(query, text))
        continue;
      final valley = ValleyMemoryOrigin.scoped(MemoryItem.fromDb(row));
      if (valley && !valleyTopic) continue;
      background.add({
        'kind': 'prior_memory_interpretation',
        if (valley) 'game_source': ValleyMemoryOrigin.tag,
        'memory_kind': row['kind'],
        'text': DreamStore.clip(text, 400),
        'original_record_at': row['evidence_time_known'] == 1 ? row['first_observed_at'] : null,
        'source_time_known': row['evidence_time_known'] == 1,
        'evidence_allowed': false,
      });
      if (background.length >= 16) break;
    }
    final rawDiscussion = await db.getSetting(DeepReflectionStore.stateKey) ?? '';
    final discussion = DeepReflectionStore.decode(rawDiscussion)['topic'];
    LocalSourceGuard? backgroundGuard;
    if (discussion is Map && discussion['phase'] == 'settled') {
      final LocalSourceGuard valid=(tx) async =>
          await BrainWorkFence.value(tx,DeepReflectionStore.enabledKey)!='0' &&
          await BrainWorkFence.value(tx,DeepReflectionStore.resetKey)==(discussion['reset']??'') &&
          await BrainWorkFence.value(tx,DeepReflectionStore.stateKey)==rawDiscussion &&
          await DeepReflectionStore.topicAvailable(tx,discussion);
      if(await valid(handle)) backgroundGuard=valid;
    }
    if(backgroundGuard!=null && discussion is Map) {
      background.add({
        'kind': 'previous_discussed_view',
        'text': DreamStore.clip('${discussion['view']}'),
        'evidence_allowed': false,
      });
    }
    return DreamMaterial(
      sources: sources,
      cursor: {
        'chat_at': chatAt,
        'chat_id': chatId,
        'chat_seq': chatSeq,
        'web_at': webAt,
        'web_id': webId,
      },
      background: background,
      stamp: stamp,
      backgroundGuard:backgroundGuard,
      bootstrap: bootstrap,
      hasBacklog:
          consumed < ordered.length ||
          (!bootstrap && rows.length == batchLimit.clamp(1,240)) ||
          pagesRead < pages.length || pages.length == (batchLimit < 240 ? 4 : 12),
    );
  }
}
