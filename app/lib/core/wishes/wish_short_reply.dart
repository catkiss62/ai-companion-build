import 'companion_wish.dart';
import 'wish_evidence_window.dart';

/// The reviewer supplies the meaning. Verify the source and distinguish a
/// contribution from a brief response to a proposal.
class WishShortReply {
  static const _acceptances = {'好', '行', '好呀', '好啊', '可以', '愿意', '要', '玩', '来', '同意', '嗯'};
  static const _declines = {'不', '算了', '不玩', '不要', '不了', '不行'};
  static final _punctuation = RegExp(r'[\s\p{P}~～]', unicode: true);

  static bool brief(String quote) => quote.replaceAll(_punctuation, '').runes.length < 3;

  // Count content only when deciding whether to require the entire message.
  // The actual evidence must still match verbatim, including punctuation.
  static bool matchesContribution(String text, Object? quote, {bool truncated = false}) {
    if (quote is! String) return false;
    final words = quote.trim();
    final content = words.replaceAll(_punctuation, '');
    if (content.isEmpty || _acceptances.contains(content) || _declines.contains(content)) return false;
    if (content.runes.length < 4) return !truncated && text.trim() == words;
    return text.contains(words);
  }

  static bool verifiedDraft(String text, Map verdict) =>
      verdict['delivered'] == true && matchesContribution(text, verdict['quote']);

  // WishPolicy still verifies timing, observations and any change of target.
  static bool delivered(CompanionWish wish, WishEvidence reply, Set<String> candidates,
      Map change, String quote) =>
      wish.route == 'user' && wish.completionKind == 'user_text' &&
      !wish.conversationExchange && wish.containsClause(change['wish_quote']) &&
      reply.kind == 'user_text' && !reply.ownSpeechOnly && !reply.truncated &&
      candidates.contains(reply.id) && matchesContribution(reply.text, quote);

  static String body(String text) =>
      text.trim().replaceFirst(RegExp(r'[。.!！…~～]+$'), '').trim();

  static WishEvidence? question({
    required CompanionWish wish,
    required List<CompanionWish> wishes,
    required WishEvidence reply,
    required Map<String, WishEvidence> sources,
    required Set<String> candidates,
    required Map change,
    required String quote,
  }) {
    final words = body(quote);
    if (words.isEmpty || !wish.active || reply.kind != 'user_text' ||
        reply.truncated || reply.ownSpeechOnly || !reply.timeKnown ||
        reply.proposalIds.length != 1 || !candidates.contains(reply.id) ||
        words != body(reply.text) || change['same_target'] != true ||
        change['self_decision'] == true) return null;
    final ask = sources[reply.proposalIds.single];
    if (ask == null || ask.kind != 'assistant_text' || ask.truncated ||
        ask.ownSpeechOnly || !ask.timeKnown || !candidates.contains(ask.id) ||
        !ask.at.isAfter(wish.createdAt) || ask.at.isAfter(reply.at) ||
        !RegExp(r'[?？]|吗|要不要|好不好|行不行|可以不|愿不愿').hasMatch(ask.text)) {
      return null;
    }
    final pausing = const {'paused', 'abandoned'}.contains(change['state']);
    if (pausing) {
      if (_acceptances.contains(words)) return null;
    } else if (change['state'] != 'active' || wish.route != 'user' ||
        _declines.contains(words)) {
      return null;
    }
    final subject = ask.text.replaceAll(
        RegExp(r'要不要|我们|一起|陪我|和你|想和|想要|今天|现在|一下|一次|游戏|愿望|可以|好不好|来玩|玩个|想玩|起玩'), ' ');
    bool matches(CompanionWish item) =>
        (ask.proactive && item.expressedAt == ask.at) ||
        WishEvidenceWindow.searchTerms(item).any(subject.contains);
    if (!matches(wish) || wishes.any((other) =>
        other.id != wish.id && other.active && matches(other))) return null;
    return ask;
  }
}
