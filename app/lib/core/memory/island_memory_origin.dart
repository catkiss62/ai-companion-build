import '../models/chat_message.dart';
import '../models/memory_item.dart';
import 'memory_retrieval_policy.dart';

/// A hint for the existing extraction pass. A chat memory keeps its chat
/// source, even when it describes an island friend.
class IslandMemoryOrigin {
  const IslandMemoryOrigin._(this._evidence, this.hint);
  static const none = IslandMemoryOrigin._([], '');
  static const checkpointKey = '_local_island_proposals_v1';
  static final _place = RegExp('鱼缸岛|鲸鱼岛');
  final List<String> _evidence;
  final String hint;

  // Two non-overlapping terms can invite review, never prove an identity.
  static bool _related(String text, String other) {
    final terms = MemoryRetrievalPolicy.tokensFor(text.replaceAll(_place, ' '));
    for (final term in terms) {
      if (!other.contains(term)) continue;
      final rest = text.replaceAll(term, ' ');
      final remaining = other.replaceAll(term, ' ');
      return terms.any((t) => t != term && rest.contains(t) && remaining.contains(t));
    }
    return false;
  }

  static IslandMemoryOrigin forTurn({
    required String user,
    required String assistant,
    required Iterable<MemoryItem> candidates,
    ChatMessage? outbound,
    bool verifiedStory = false,
  }) {
    final evidence = [for (final s in [user, assistant]) if (_place.hasMatch(s)) s];
    final story = outbound != null && outbound.isAssistant && outbound.isProactive &&
        (outbound.id.startsWith('fishbowl:') ? verifiedStory : _place.hasMatch(outbound.content)) &&
        _related(user, outbound.content);
    if (story) evidence.add(outbound.content);
    // Previous memories can guide the model, never force a new fact or
    // determine its tags by name alone.
    if (evidence.isEmpty && !candidates.any((m) => m.isActive && !m.isInference &&
        (_place.hasMatch(m.content) || m.tags.contains('鱼缸岛')) && _related(user, m.content))) {
      return none;
    }
    final source = story && verifiedStory ? '上一条主动分享来自鱼缸岛，仅在确实承接时参考。' : '';
    return IslandMemoryOrigin._(evidence,
        '\n${source}仅对有同一件事依据的岛上记忆，正文保留鱼缸岛出处（如「在鱼缸岛认识的朋友」），'
        '标签独立写「鱼缸岛」。沿用明确的完整昵称，不凭同名、简称或现实鱼缸推断，勿扩写关系或给其他条目加标签。');
  }

  bool _literalFriendStatement(String text) {
    final statement = withOrigin(text.trim().replaceFirst(RegExp(r'[。！!]$'), ''));
    for (final source in _evidence) {
      for (final sentence in source.split(RegExp(r'[。！!\n]'))) {
        if (sentence.trim() == statement || sentence.trim() == '我$statement') return true;
      }
    }
    return false;
  }

  /// Persist only positions, never another copy of a share or the roster.
  /// Evaluate before checkpointing so a replay cannot borrow newer context.
  List<int> confirmed(Object? raw) {
    if (raw is! List || _evidence.isEmpty) return const [];
    final items = raw.take(5).whereType<Map>().toList();
    final matches = <int>[];
    for (final (index, item) in items.indexed) {
      final text = item['content'];
      if (text is! String || item['kind'] != 'shared_experience' ||
          (item['semantic'] ?? 'shared_experience') != 'shared_experience') continue;
      if (_place.hasMatch(text)) {
        if (_evidence.any((s) => s.contains(text) || _related(text, s))) matches.add(index);
      } else if (text.startsWith('朋友') && text.length >= 7 &&
          (item['action'] ?? 'append') == 'append' && _literalFriendStatement(text)) {
        // Only restore literally omitted words. Never infer a friendship
        // just because someone appeared in a photo or a nearby exchange.
        matches.add(index);
      }
    }
    return matches;
  }

  static String withOrigin(String text) =>
      !_place.hasMatch(text) && text.startsWith('朋友') ? '在鱼缸岛认识的$text' : text;

  static List<String> canonicalTags(List<String> tags) => <String>{
    '鱼缸岛',
    for (final tag in tags) if (tag != '鱼缸') tag,
  }.take(12).toList(growable: false);
}
