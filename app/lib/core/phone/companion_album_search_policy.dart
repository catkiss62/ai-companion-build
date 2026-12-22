import '../models/companion_album.dart';

class CompanionAlbumSearchMatch {
  const CompanionAlbumSearchMatch({
    required this.item,
    required this.score,
    required this.confidence,
  });

  final CompanionAlbumItem item;
  final double score;
  final String confidence;
}

/// Local-only fuzzy ranking for the companion's saved album.
///
/// This policy never reads image bytes and never mutates album lifecycle. It
/// ranks the already persisted title, vision summary, save reason, tags,
/// source domain and save time. A generic request intentionally returns a few
/// recent candidates with low confidence so the model can ask which one the
/// user means instead of inventing a unique match.
class CompanionAlbumSearchPolicy {
  const CompanionAlbumSearchPolicy._();

  static final _categories = {
    'self_image': RegExp(r'你自己|自己的|自拍|自画像|形象|鲸鱼娘'),
    'memory': RegExp(r'回忆|纪念|我们俩|我们一起'),
    'fishbowl_photo': RegExp(r'鱼缸岛|鲸鱼岛|岛上相册'),
    'anime': RegExp(r'二次元|动漫|动画|漫画'),
    'landscape': RegExp(r'风景|景色|自然|城市景观'),
    'sticker': RegExp(r'表情包|反应图|梗图'),
    'other': RegExp(r'其他|别的类别'),
  };

  // A request such as “随便发一张雪山的自拍” still has two constraints.
  // Only a whole, unrestricted request can use the latest saved image.
  static final _any = RegExp(
    r'任意安全图片|随便|任意|任选|哪张都行|都可以|都行|来一张|发一张|来张|发张',
  );
  static String _subject(String query) => _semanticQuery(
      query.replaceAll(_any, ' ').replaceFirst(RegExp(r'^把'), ' ')
          .replaceAll(RegExp(r'发给我|发我|发来|发送|相册里|相册中'), ' '))
      .replaceAll(RegExp(r'^(?:的|一张|那张|这张)\s*|的$'), '').trim();

  static bool unrestricted(String query) {
    final text = _normalize(query);
    return _any.hasMatch(text) && _subject(text).isEmpty;
  }

  static List<CompanionAlbumSearchMatch> rank({
    required String query,
    required Iterable<CompanionAlbumItem> items,
    int limit = 5,
    bool forSend = false,
  }) {
    final normalized = _normalize(query);
    final categories = _categories.entries
        .where((entry) => entry.value.hasMatch(normalized)).toList();
    final semantic = _semanticQuery(normalized);
    final terms = _terms(semantic);
    // Fuzzy hits are useful to the model during read-only album.search. A
    // send, however, needs support for each requested detail in the actual
    // title/description, not just a tag, save reason or similar domain.
    var subject = forSend ? _subject(normalized) : '';
    for (final category in categories) {
      subject = subject.replaceAll(category.value, ' ');
    }
    final details = subject.split(RegExp(r'[的\s]+')).where((v) => v.isNotEmpty).toList();
    if (forSend && details.isEmpty && categories.isEmpty) return const [];

    final ranked = <CompanionAlbumSearchMatch>[];
    candidates:
    for (final item in items) {
      if (item.nsfw || item.lifecycle != CompanionAlbumItem.saved) continue;
      final evidence = forSend ? _normalize('${item.title} ${item.summary}') : '';
      if (forSend && !details.every(evidence.contains)) continue;

      var score = 0.0;
      for (final category in categories) {
        final key = category.key;
        final tagged = key == 'fishbowl_photo'
            ? item.sourceKind == key : item.tags.contains(key);
        if (tagged) {
          score += key == 'fishbowl_photo' ? 12 : key == 'other' ? 5 : 7;
        } else if (forSend && !category.value.hasMatch(evidence)) {
          continue candidates;
        }
      }

      score += _fieldScore(semantic, terms, item.title, 7.0);
      score += _fieldScore(semantic, terms, item.summary, 5.0);
      score += _fieldScore(semantic, terms, item.reason, 3.5);
      score += _fieldScore(semantic, terms, item.sourceDomain, 1.5);
      score += _fieldScore(semantic, terms, item.tags.join(' '), 1.0);

      if (score > 0) {
        ranked.add(CompanionAlbumSearchMatch(
          item: item,
          score: score,
          confidence: score >= 10 ? 'strong' : 'possible',
        ));
      }
    }

    ranked.sort(_compare);
    final safeLimit = limit.clamp(1, 8).toInt();
    if (ranked.isNotEmpty || forSend) {
      return ranked.take(safeLimit).toList(growable: false);
    }

    // With no usable semantic/category clue (or no match), expose only a few
    // recent safe candidates and label them ambiguous. Recency is never
    // presented as proof that one of them is the image the user meant.
    final recent = items
        .where((item) =>
            !item.nsfw && item.lifecycle == CompanionAlbumItem.saved)
        .toList()
      ..sort((a, b) => _savedAt(b).compareTo(_savedAt(a)));
    if (normalized.isEmpty && categories.isEmpty) return const [];
    return recent
        .take(safeLimit.clamp(1, 3).toInt())
        .map((item) => CompanionAlbumSearchMatch(
              item: item,
              score: 0,
              confidence: 'ambiguous_recent',
            ))
        .toList(growable: false);
  }

  static int _compare(
    CompanionAlbumSearchMatch a,
    CompanionAlbumSearchMatch b,
  ) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    final byTime = _savedAt(b.item).compareTo(_savedAt(a.item));
    return byTime != 0 ? byTime : b.item.id.compareTo(a.item.id);
  }

  static DateTime _savedAt(CompanionAlbumItem item) =>
      item.savedAt ?? item.createdAt;

  static double _fieldScore(
    String semantic,
    Set<String> terms,
    String value,
    double weight,
  ) {
    if (semantic.isEmpty || value.trim().isEmpty) return 0;
    final haystack = _normalize(value);
    if (haystack.contains(semantic)) return weight;
    if (terms.isEmpty) return 0;
    final matched = terms.where(haystack.contains).length;
    if (matched == 0) return 0;
    return weight * matched / terms.length;
  }

  static Set<String> _terms(String value) {
    final result = <String>{};
    for (final match in RegExp(r'[a-z0-9]{2,}|[\u4e00-\u9fff]+')
        .allMatches(value)) {
      final token = match.group(0)!;
      if (RegExp(r'^[a-z0-9]').hasMatch(token)) {
        result.add(token);
        continue;
      }
      if (token.length <= 2) {
        result.add(token);
        continue;
      }
      for (var index = 0; index < token.length - 1; index++) {
        result.add(token.substring(index, index + 2));
      }
    }
    return result;
  }

  static String _semanticQuery(String value) {
    var result = value;
    for (final phrase in const <String>[
      '你记不记得',
      '还记不记得',
      '记不记得',
      '还记得',
      '之前',
      '以前',
      '曾经',
      '你自己',
      '自己的',
      '你保存过的',
      '你存过的',
      '你保存的',
      '你存的',
      '保存过',
      '存过',
      '保存',
      '收藏',
      '相册里面',
      '相册里的',
      '相册',
      '一张',
      '那张',
      '这张',
      '图片',
      '照片',
      '图像',
      '帮我',
      '给我',
      '看看',
      '找找',
      '查查',
      '搜索',
      '检索',
      '一下',
      '什么',
      '哪张',
      '吗',
      '呢',
      '吧',
    ]) {
      result = result.replaceAll(phrase, ' ');
    }
    return result.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _normalize(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fff]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}
