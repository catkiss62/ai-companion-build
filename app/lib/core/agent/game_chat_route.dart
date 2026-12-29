import 'dsh_owner.dart';
import 'game_record_query.dart';
import 'read_instruction.dart';
import 'semantic_tool_route.dart';

/// Keep the classifier's original answer for diagnostics. Only the effective
/// route reaches the planner, writer and the island action session.
class GameChatRoute {
  const GameChatRoute._(this.semantic, this.island, this.allowIslandWrites);
  final SemanticToolRoute semantic;
  final bool island;
  final bool allowIslandWrites;

  static GameChatRoute resolve({
    required SemanticToolRoute hint,
    SemanticToolRoute? ordinaryRead,
    required GameRecordQuery? record,
    required DshOwner owner,
    required List<String> recent,
    required bool islandCandidate,
    required bool photo,
    required bool songOnly,
  }) {
    const none = SemanticToolRoute();
    if (record != null || songOnly) return const GameChatRoute._(none, false, false);
    final suggested = hint.kind == 'island';
    final other = hint.available && !hint.uncertain &&
        !const {'island','none','mixed'}.contains(hint.kind);
    final semantic = suggested || hint.kind == 'game_record' ? none : hint;
    if (ReadInstruction(owner.header).noTools) {
      return const GameChatRoute._(none, false, false);
    }
    if (ordinaryRead != null && owner.messages.isEmpty && owner.addressedBody == null) {
      return GameChatRoute._(ordinaryRead, false, false);
    }
    // A request confined to a different game cannot continue an old outing.
    // Relayed text belongs to its recipient, even when it mentions a game.
    final relay = owner.messages.isNotEmpty || owner.addressedBody != null;
    if (!relay && (GameRecordQuery.cancelledRead(owner.header) ||
        GameRecordQuery.declinedIsland(owner.header) ||
        GameRecordQuery.isSourceCorrection(owner.header))) {
      return GameChatRoute._(semantic, false, false);
    }
    if (!relay && !owner.explicitTopic &&
        GameRecordQuery.sources(owner.header).any((s) => s != GameSource.island)) {
      return GameChatRoute._(semantic, false, false);
    }
    final independent = islandCandidate || photo ||
        owner.direct(recent, false, anotherDomain: other);
    if (independent) return GameChatRoute._(semantic, true, true);
    // An island vote may suggest a read in an existing thread. It must not
    // start a trip, send an attachment, or open an unrelated tool menu.
    final anchored = suggested && owner.direct(recent, true) &&
        (owner.referenceContext(recent).isNotEmpty ||
          RegExp(r'串门|小手机|鱼号|饭票|岛照|岛服|镇民').hasMatch(owner.header));
    return GameChatRoute._(semantic, anchored, false);
  }
}
