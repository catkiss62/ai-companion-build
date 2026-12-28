import '../memory/memory_retrieval_policy.dart';
import '../models/chat_message.dart';
import '../models/thought.dart';
import '../reference/world_book_history_policy.dart';

/// An old idea can surface again without becoming the suggested subject of
/// every reply. Only an actual submission on a still-visible turn counts.
abstract final class ConversationThoughtSpacing {
  static const _window = Duration(hours: 3);

  static Future<List<CompanionThought>> forTurn({
    required List<CompanionThought> thoughts,
    required List<ChatMessage> recent,
    required ChatMessage user,
    required Future<List<dynamic>> Function() readTraces,
  }) async {
    final now = user.createdAt;
    final resurfaced = <String, int>{};
    for (final thought in thoughts) {
      final at = thought.lastResurfacedAt;
      if (at == null || at.isAfter(now) ||
          thought.provenance != ThoughtProvenance.realUserMessage ||
          !thought.canDriveIntentAt(now) ||
          !(thought.lastFedAt ?? thought.bornAt).isBefore(at)) continue;
      resurfaced[thought.id] = at.millisecondsSinceEpoch;
    }
    if (resurfaced.isEmpty) return thoughts;

    final visible = <String, int>{};
    for (final reply in recent.reversed) {
      if (!reply.isAssistant || reply.isProactive ||
          !reply.createdAt.isBefore(now) ||
          now.difference(reply.createdAt) > _window ||
          WorldBookHistoryPolicy.isRoleplayAssistant(reply)) continue;
      visible[reply.id] = reply.sourceRevision;
      if (visible.length == 3) break;
    }
    if (visible.isEmpty) return thoughts;

    final repeated = <String>{};
    try {
      final cutoff = now.subtract(_window).millisecondsSinceEpoch;
      for (final trace in (await readTraces()).whereType<Map>().take(5)) {
        final at = trace['committed_at_ms'];
        final turn = trace['turn'];
        final sections = trace['request_sections'];
        if (at is! int || at < cutoff || at > now.millisecondsSinceEpoch ||
            turn is! String || turn.isEmpty || turn == user.id ||
            trace['revision'] is! int ||
            trace['revision'] != visible[trace['reply']] ||
            sections is! List) continue;
        for (final entry in sections.whereType<Map>()) {
          final id = entry['thought_id'];
          if (entry['kind'] != 'selected_thought' || entry['status'] != null ||
              id is! String || !resurfaced.containsKey(id)) continue;
          if (at >= resurfaced[id]!) repeated.add(id);
        }
      }
    } catch (_) {
      // An unavailable legacy trace must not block a reply.
      return thoughts;
    }
    if (repeated.isEmpty) return thoughts;
    return [
      for (final thought in thoughts)
        if (!repeated.contains(thought.id) ||
            MemoryRetrievalPolicy.hasDirectTextEvidence(user.content, thought.text))
          thought,
    ];
  }
}
