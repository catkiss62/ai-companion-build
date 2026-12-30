import '../database/app_database.dart';
import '../database/turn_context_source.dart';
import '../models/personality_learning.dart';
import '../models/relationship_event.dart';
import 'relationship_context.dart';

class RelationshipBrain {
  RelationshipBrain(this.db);

  final AppDatabase db;

  static bool _eligible(RelationshipEvent event) =>
      !PersonalityLearningBoundaryPolicy.looksLikeBehavioralPreference(event.summary) &&
      !PersonalityLearningBoundaryPolicy.isCapabilityImplementationClaim(event.summary);

  // Read correction evidence BEFORE the 14-day same-summary aggregation.
  // Repeating the revised plan must not undo the earlier change. Source
  // dates come from user messages, never from event insertion times.
  Future<RelationshipContext> _promises({DateTime? before}) async {
    final rows = await (await db.database).rawQuery('''
      SELECT e.*, src.created_at AS source_at FROM relationship_events e
      JOIN messages src ON src.id = e.source_message_id AND src.role = 'user'
      WHERE e.kind = 'promise' AND ${TurnContextSource.relationshipWhere('e')}
        ${before == null ? '' : 'AND src.created_at < ?'}
      ORDER BY e.created_at DESC, e.rowid DESC LIMIT 32
    ''', [if (before != null) before.millisecondsSinceEpoch]);
    final times = <String, DateTime>{};
    final promises = <RelationshipEvent>[];
    for (final row in rows) {
      final event = RelationshipEvent.fromDb(row);
      if (!_eligible(event)) continue;
      promises.add(event);
      times[event.sourceMessageId!] = DateTime.fromMillisecondsSinceEpoch(row['source_at'] as int);
    }
    promises.sort((a, b) => times[b.sourceMessageId]!.compareTo(times[a.sourceMessageId]!));
    return RelationshipContext(events: promises, promiseSourceTimes: times);
  }

  Future<String> priorPromises(DateTime before) async =>
      (await _promises(before: before)).formatPriorPromises();

  Future<RelationshipContext> buildContext() async {
    final events = (await db.recentRelationshipEvents(limit: 12))
        .where(_eligible).toList(growable: false);
    final evidence = events.any((e) => e.kind == 'promise') ? await _promises() : null;
    return RelationshipContext(
      events: events,
      promiseSourceTimes: evidence?.promiseSourceTimes ?? const {},
      promiseEvidence: evidence?.events,
      activeSession: await db.activeInteractionSession(),
    );
  }
}
