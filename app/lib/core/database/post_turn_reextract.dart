import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'automatic_memory_permit.dart';
import 'conversation_source_store.dart';

/// A restored proposal is never re-authorized. Only an explicit retry may
/// replace it with a request for a new extraction of the exact same pair.
abstract final class PostTurnReextract {
  static const expired = 'post_turn_memory_not_applied';
  static const sourcesKey = '_local_memory_time_sources_v1';
  static const requestKey = '_local_reextract_request_v1';

  static Future<bool> currentPair(DatabaseExecutor tx, Object? sources,
      String userId, String assistantId) async {
    if (sources is! Map) return false;
    for (final role in const ['user', 'assistant']) {
      final source = QualifiedConversationSource.fromJson(sources[role]);
      final id = role == 'user' ? userId : assistantId;
      if (source == null || !source.isOrdinary || source.stamp.id != id ||
          !await source.matches(tx)) return false;
      final live = await ConversationSourceStore.qualifyMessage(tx, id);
      if (live == null || live.userMessageId != userId ||
          live.assistantMessageId != assistantId) return false;
    }
    return true;
  }

  static Future<int> request(Transaction tx, int now) async {
    final permit = await AutomaticMemoryPermit.capture(tx, 'auto_memory');
    if (!permit.enabled) return 0;
    final jobs = await tx.query('post_turn_jobs',
        columns: ['id','user_message_id','assistant_message_id','result_json'],
        where: "status='failed' AND last_error=? AND desire_applied_at IS NULL",
        whereArgs: [expired]);
    var total = 0;
    for (final job in jobs) {
      try {
        final old = jsonDecode(job['result_json'] as String);
        if (old is! Map || !await currentPair(tx, old[sourcesKey],
            job['user_message_id'] as String, job['assistant_message_id'] as String)) continue;
        total += await tx.update('post_turn_jobs', {
          'status': 'retry_wait', 'attempts': 0, 'run_token': '',
          'next_retry_at': now, 'updated_at': now, 'last_error': '',
          'model_completed_at': null,
          'result_json': jsonEncode({
            sourcesKey: old[sourcesKey], requestKey: permit.toJson(),
          }),
        }, where: 'id=?', whereArgs: [job['id']]);
      } on FormatException {
        // An unreadable proposal never becomes an unbound extraction.
      }
    }
    return total;
  }
}
