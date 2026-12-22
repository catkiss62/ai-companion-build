import 'package:sqflite/sqflite.dart';

import '../models/chat_message.dart';
import 'derived_source_store.dart';

/// Evidence for the current wording of a thread, event or thought. Unlike
/// memory votes these are mutable projections: replacing their text replaces
/// its supporting links in the same transaction.
class TurnContextSource {
  const TurnContextSource(this.user, this.assistant);

  final ChatMessage user;
  final ChatMessage? assistant;

  /// A reply rewrite must leave an independently stated user plan intact.
  /// Require a literal quote in the already speaker-filtered user input.
  TurnContextSource forProposal(Map<String, dynamic> item, String personalText) {
    final quote = item['user_evidence_quote'];
    if (quote is String && quote.trim().runes.length >= 4 &&
        personalText.contains(quote.trim())) {
      return TurnContextSource(user, null);
    }
    return this;
  }

  Future<bool> current(DatabaseExecutor tx) async {
    for (final message in [user, if (assistant != null) assistant!]) {
      if ((await tx.query('messages', columns: ['id'],
          where: 'id=? AND role=? AND source_revision=?',
          whereArgs: [message.id, message.role, message.sourceRevision],
          limit: 1)).isEmpty) return false;
    }
    return true;
  }

  Future<void> bind(DatabaseExecutor tx, String kind, String id) async {
    await tx.delete('derived_source_links',
        where: 'owner_kind=? AND owner_id=?', whereArgs: [kind, id]);
    for (final message in [user, if (assistant != null) assistant!]) {
      await DerivedSourceStore.link(tx, kind: kind, ownerId: id,
          sourceId: message.id, revision: message.sourceRevision,
          role: message.isUser ? 'user_basis' : 'assistant_basis');
    }
  }

  /// The new thought describes that exact event or deferred question, even
  /// if the event itself is later merged or the thread text is changed.
  static Future<void> inherit(DatabaseExecutor tx, String kind, String id,
      String thoughtId) async {
    await tx.rawInsert("""
      INSERT INTO derived_source_links
        (owner_kind,owner_id,source_id,source_revision,dependency_role,source_hash,valid)
      SELECT 'thought',?,source_id,source_revision,dependency_role,source_hash,valid
      FROM derived_source_links WHERE owner_kind=? AND owner_id=?
    """, [thoughtId, kind, id]);
  }

  static String _supported(String kind, String table) => """
    NOT EXISTS (SELECT 1 FROM derived_source_links l
      WHERE l.owner_kind='$kind' AND l.owner_id=$table.id AND
        (l.valid=0 OR NOT EXISTS (SELECT 1 FROM messages m
          WHERE m.id=l.source_id AND m.source_revision=l.source_revision)))""";

  // A legacy row without links can also come from outside ordinary chat.
  // Require explicit withdrawal evidence before hiding it.
  static String _notStopped(String table) => """
    ($table.source_message_id IS NULL OR $table.source_message_id='' OR
      EXISTS (SELECT 1 FROM messages m WHERE m.id=$table.source_message_id) OR
      $table.source_message_id NOT IN (
        SELECT source_message_id FROM interrupted_turn_displays
          WHERE surface='ordinary' AND source_message_id<>''
        UNION SELECT user_message_id FROM generation_jobs
          WHERE status IN ('cancelled_by_user','interrupted') AND user_message_id<>''
      ))""";

  static final relationship = relationshipWhere('relationship_events');
  static String relationshipWhere(String alias) =>
      _supported('relationship_event', alias) + ' AND ' + _notStopped(alias);
  static final thread = threadWhere('unfinished_threads');
  static String threadWhere(String alias) =>
      _supported('thread', alias) + ' AND ' + _notStopped(alias);

  // Legacy assistant thoughts have no revision. The revision setting is
  // also written on insertion, so it only proves a withdrawal if the reply
  // is gone. A revised reply can support a thought fed after that rewrite.
  static final _liveFollowup = """(thoughts.source <> 'deferred_followup' OR EXISTS (
      SELECT 1 FROM unfinished_threads t WHERE t.status='active'
        AND t.topic_key=thoughts.topic_key AND t.followup_due_at IS NOT NULL
        AND t.followup_seeded_at IS NOT NULL AND t.followup_run_token='thought:' || thoughts.id
        AND ${threadWhere('t')}))""";
  static final thought = "$_thoughtSource AND $_liveFollowup";
  static final thoughtForReply = "$_thoughtSource AND ($_liveFollowup OR thoughts.action_count > 0)";
  static final _thoughtSource = _supported('thought', 'thoughts') + """
    AND (thoughts.source NOT GLOB 'conversation_turn:*' OR
      EXISTS (SELECT 1 FROM derived_source_links l
        WHERE l.owner_kind='thought' AND l.owner_id=thoughts.id) OR
      EXISTS (SELECT 1 FROM messages m
        WHERE m.id=substr(thoughts.source,length('conversation_turn:')+1)
          AND (m.source_revision=0 OR m.created_at<=COALESCE(thoughts.last_fed_at,thoughts.born_at))) OR
      NOT EXISTS (SELECT 1 FROM settings s
        WHERE s.key='message_source_revision_v1:' ||
          substr(thoughts.source,length('conversation_turn:')+1)))""";
}
