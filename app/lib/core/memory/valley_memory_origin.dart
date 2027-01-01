import 'dart:convert';
import 'package:crypto/crypto.dart';

import '../models/memory_item.dart';
import '../models/world_book_turn_context.dart';

/// Chat memories keep their original source and revision links. The game
/// marker scopes individual experiences, never the entire conversation.
class ValleyMemoryOrigin {
  static const tag = '拉拉米山谷';
  static const key = 'valley_experience_v1';
  static const checkpointKey = '_local_valley_proposals_v1';
  static const none = ValleyMemoryOrigin._([], '');
  const ValleyMemoryOrigin._(this._evidence, this.hint);
  final List<String> _evidence;
  final String hint;

  static final _name = RegExp(r'拉拉米山谷|小鲸鱼山谷|LLM\s*Valley', caseSensitive: false);
  static final _game = RegExp(r'山谷(?:游戏|里?的?存档|联动|的?游戏日|里?的?居民)|(?:游戏|存档|单机)[里中]?的?山谷');
  static final _other = RegExp(r'游戏厅|街机厅|鱼缸岛|鲸鱼岛|现实中|现实里|群聊|星露谷');
  static final _decline = RegExp(r'别提|不想聊|别再说|不想听|不要提|不用查|别查|不聊|不许查|不用回忆');
  static final _project = RegExp(r'分工|定位|三个项目|三个游戏|三款游戏|接入|联动方案|负责.{0,8}经营|是.{0,8}(?:经营|养成|单机|游戏)');
  static final _cast = RegExp(
      r'钓(?:到|上|出|起|获|了|过)|[一这那空上]竿|收竿|鱼获|渔获|跑鱼|空军|咬钩|鱼跑了|'
      r'(?:厘米|公分|cm).{0,8}鱼|鱼.{0,10}(?:厘米|公分|cm|背包|入包)');
  static final _event = RegExp(
      r'游戏第.{1,5}天|(?:春|夏|秋|冬)季?第.{1,5}天|'
      r'种下|种了|收获|浇过|浇了|买了|送了|捡到|挖到|做了|完成了|遇到|认识了|升到|'
      r'参加了|赢了|养了|去过|下矿|搬进|约好|冒险过|获得了|收进|放进');
  static final _unconfirmed = RegExp(
      r'没查到|查不到|未查到|未核实|不确定|不知道|未授权|没找到|如果|假如|打算|计划|想要|是否|什么鱼|钓到了?什么|吗$|呢$');
  static final _parts = RegExp(r'[。！？!?\n；;]+');

  static bool topic(String text) => !_decline.hasMatch(text) &&
      (_name.hasMatch(text) || _game.hasMatch(text));

  static bool castDetail(String text) => _cast.hasMatch(text);

  // The runner supplies a validated species only for a successful isolated
  // read. Keep a fingerprint of the reply clause, not the result or fish name.
  static final _answerParts = RegExp(r'[，,。！？!?\n；;]+');
  static String _digest(String s) => sha256.convert(utf8.encode(s.trim())).toString();

  // Mark only portions of a generated answer traceable to the verified
  // projection. A sibling sentence about real life stays independent.
  static List<String> factClauses(String answer, List<String> details, {String? pictureDescription}) {
    if (details.isEmpty) return const [];
    final result = <String>{};
    for (final part in answer.split(_answerParts)) {
      if (part.trim().isEmpty || _other.hasMatch(part) || _project.hasMatch(part)) continue;
      if (details.any((line) => _same(part, line))) result.add(_digest(part));
      if (result.length == 16) break;
    }
    // An attached picture supplies visual context only for its own narrated
    // episode. Keep the original facts first and store no recognition text.
    if (pictureDescription != null && result.length < 16) {
      result.addAll(visualClauses(answer, [pictureDescription]));
    }
    return result.take(16).toList(growable:false);
  }

  static bool factDetail(String text, List<String> facts) => facts.isNotEmpty &&
      text.split(_answerParts).any((part) => part.trim().isNotEmpty && facts.contains(_digest(part)));

  // Visual descriptions are fallible. Scope the reply to its game source,
  // without treating the whole message (or the observer's prose) as a fact.
  // A shared short word alone is too weak to claim an unrelated long clause.
  static List<String> visualClauses(String answer, Iterable<String> observations) {
    if (observations.isEmpty) return const [];
    String details(String s) => s.replaceAll(_event, ' ').replaceAll(_number, ' ')
        .replaceAll(_remove, ' ').trim();
    final sources = observations.map(details).where((s) => s.isNotEmpty).toList();
    if (sources.isEmpty) return const [];
    final words = RegExp(r'\p{L}+', unicode:true);
    bool matches(String part) {
      final text = details(part);
      if (text.runes.length == 2 && words.firstMatch(text)?[0] == text) {
        return sources.any((s) => s.contains(text));
      }
      for (final word in words.allMatches(text)) {
        final letters = word[0]!.runes.toList();
        for (var i = 0; i + 3 <= letters.length; i++) {
          final phrase = String.fromCharCodes(letters, i, i + 3);
          if (sources.any((s) => s.contains(phrase))) return true;
        }
      }
      return false;
    }
    final result = <String>{};
    for (final part in answer.split(_answerParts)) {
      if (_other.hasMatch(part) || _project.hasMatch(part) ||
          _unconfirmed.hasMatch(part.trim()) || !matches(part)) continue;
      result.add(_digest(part));
      if (result.length == 16) break;
    }
    return result.toList(growable:false);
  }

  static String answerClause(String answer, String species) {
    if (species.isEmpty) return '';
    for (final part in answer.split(_answerParts)) {
      if (part.contains(species) && !_other.hasMatch(part)) return _digest(part);
    }
    return '';
  }

  // Old saves have only the single-game receipt. Recover the game's own
  // escaped-result format, without guessing the species from everyday speech.
  static final _escaped = RegExp(r'^「[^」]{1,36}」跑掉了$');
  static bool verifiedDetail(String text, String clause) =>
      castDetail(text) || text.split(_answerParts).any((part) {
        final s = part.trim();
        return s.isNotEmpty && !_other.hasMatch(s) &&
            (clause.isNotEmpty ? _digest(s) == clause : _escaped.hasMatch(s));
      });

  // A mixed answer can support two independent observations. Use the
  // actual quoted clause for dream evidence, keeping ambiguous overlaps scoped.
  static bool verifiedQuote(String text, String clause, String quote,
      {bool cast = true, List<String> facts = const []}) {
    bool scoped(String part) => cast && verifiedDetail(part, clause) || factDetail(part, facts);
    if (quote.isEmpty || scoped(quote)) return true;
    final parts = text.split(_answerParts);
    var matched = false;
    for (final fragment in quote.split(_answerParts)) {
      final piece = fragment.trim();
      if (piece.isEmpty) continue;
      for (final part in parts.where((p) => p.contains(piece))) {
        if (scoped(part)) return true;
        matched = true;
      }
    }
    return !matched;
  }

  static bool experience(String text) {
    if (!_name.hasMatch(text) && !_game.hasMatch(text)) return false;
    return text.split(_parts).any((part) =>
        (_name.hasMatch(part) || _game.hasMatch(part)) &&
        (castDetail(part) || _event.hasMatch(part) && !_project.hasMatch(part)));
  }

  static bool scoped(MemoryItem item) {
    final raw = item.sourceContextJson;
    if (raw.contains(key)) {
      try {
        final data = jsonDecode(raw);
        if (data is Map && data[key] == true) return true;
      } on FormatException {
        // A damaged context cannot turn a model tag into a source.
      }
    }
    return experience(item.content);
  }

  // An adjacent follow-up may inherit an already established topic. A model
  // rewrite of a search term, a binding or a generic fishing question cannot.
  static bool admits(String owner, String query, String mode) =>
      (mode == 'userTurn' || mode == 'explicitRecall' ||
          mode == 'explicitRecallExpanded' || mode == 'extraction') &&
      !_decline.hasMatch(owner) && (topic(owner) ||
          mode == 'userTurn' && !_other.hasMatch(owner) &&
          RegExp(r'那次|那件事|那一竿|那条鱼|接着说|后来呢|然后呢').hasMatch(owner) &&
          topic(query));

  static bool original(String content, String context) {
    if (experience(content)) return true;
    if (!context.contains('valley_cast_v1') && !context.contains('valley_facts_v1')) return false;
    final provenance = WorldBookTurnContext.decode(context);
    return !provenance.hasRoleplay &&
        (provenance.valleyCast && verifiedDetail(content, provenance.valleyClause) ||
         factDetail(content, provenance.valleyFacts));
  }

  static const historyLabel = '原消息含拉拉米山谷游戏经历，游戏收获不代表现实经历';

  // Filter before scoring or clipping a dated excerpt: clipping may remove
  // the game name. Keep complete independent sentences and mark any gap.
  static String ordinaryExcerpt(String text, String context,
      {required bool Function(String) matchesTopic}) {
    if (!original(text, context)) return text;
    final source = WorldBookTurnContext.decode(context);
    final kept = StringBuffer();
    var from = 0, omitted = false;
    void keep(String part) {
      if (part.trim().isEmpty) return;
      if (omitted) kept.write('…');
      kept.write(part);
      omitted = false;
    }
    void append(int end) {
      final part = text.substring(from, end);
      from = end;
      if (original(part, context) || (omitted && _event.hasMatch(part))) {
        // A follow-up action may belong to the omitted game result. Keep
        // independently matched topics even if they use a common action verb.
        for (final clause in part.split(RegExp(r'(?<=[，,])'))) {
          if (matchesTopic(clause) && !castDetail(clause) &&
              !(source.valleyCast && verifiedDetail(clause, source.valleyClause)) &&
              !factDetail(clause, source.valleyFacts) &&
              !_name.hasMatch(clause) && !_game.hasMatch(clause)) {
            keep(clause);
          } else {
            omitted = true;
          }
        }
      } else {
        keep(part);
      }
    }
    for (final separator in _parts.allMatches(text)) {
      append(separator.end);
    }
    if (from < text.length) append(text.length);
    if (omitted && kept.isNotEmpty) kept.write('…');
    return kept.toString();
  }

  static ValleyMemoryOrigin forTurn(String user, String assistant,
      {required bool verifiedCast, String clause = '', List<String> facts = const []}) {
    final evidence = <String>[];
    // Only the generated answer can inherit a read's provenance. A player
    // talking about their own catch never proves the resident did it.
    // A named game clause must not absorb an adjoining personal clause
    // when a verified projection gives us finer-grained evidence.
    for (final (text, parts) in [(user, _parts), (assistant, facts.isNotEmpty ? _answerParts : _parts)]) {
      for (final part in text.split(parts)) {
        if (experience(part) && !_other.hasMatch(part) &&
            !_unconfirmed.hasMatch(part.trim())) evidence.add(part);
      }
    }
    if (verifiedCast) {
      for (final sentence in assistant.split(_parts)) {
        if (_other.hasMatch(sentence) || _unconfirmed.hasMatch(sentence.trim())) continue;
        if (castDetail(sentence)) {
          evidence.add(sentence);
        } else {
          evidence.addAll(sentence.split(_answerParts).where((s) => verifiedDetail(s, clause)));
        }
      }
    }
    if (facts.isNotEmpty) {
      evidence.addAll(assistant.split(_answerParts).where((s) =>
          factDetail(s, facts) && !_unconfirmed.hasMatch(s.trim()) && !_other.hasMatch(s)));
    }
    if (evidence.isEmpty && !topic(user) && !topic(assistant) && !verifiedCast && facts.isEmpty) return none;
    return ValleyMemoryOrigin._(evidence,
        '\n拉拉米山谷是共同玩的单机游戏。只把值得记住且有依据的游戏经历记为 shared_experience，'
        '正文写明拉拉米山谷、实际行动者及当时发生的事，独立标签写「拉拉米山谷」。'
        '分清谁推进与谁行动，未核实的开局者和动机留空。区分游戏时间、现实发生时间和保存时间，提问、计划、未核实结果不当作已完成，不把角色行动变成现实经历或长期习惯。'
        '项目分工和用户设置可作为日常事实，不把同轮别的游戏或日常内容归入山谷。');
  }

  static final _remove = RegExp(
      r'拉拉米山谷|小鲸鱼山谷|山谷|小鲸鱼|用户|游戏|我们|一起|刚才|之前|那次|第一次|自己|'
      r'钓到了?|一条|[\s\p{P}]', unicode: true);
  static final _number = RegExp(r'\d+(?:\.\d+)?([a-zA-Z]+)?');

  // Require overlap beyond the place name and common verbs. The model may
  // omit the name, but may not confer provenance by emitting a tag or flag.
  static bool _same(String text, String source) {
    // A two-character verb such as 买了 says nothing about the object.
    // Keep short names, but match quantities with units in full (75G ≠ 175G).
    final amounts = _number.allMatches(text)
        .where((m) => m[1] != null).map((m) => m[0]!).toSet();
    if (amounts.isNotEmpty && _number.allMatches(source).any((m) => amounts.contains(m[0]))) {
      return true;
    }
    String details(String s) => s.replaceAll(_event, ' ')
        .replaceAll(_number, ' ').replaceAll(_remove, ' ');
    final a = details(text), b = details(source);
    for (final word in a.split(' ')) {
      for (var i = 0; i + 1 < word.length; i++) {
        if (b.contains(word.substring(i, i + 2))) return true;
      }
    }
    return false;
  }

  List<int> confirmed(Object? raw) {
    if (_evidence.isEmpty || raw is! List) return const [];
    final indices = <int>[];
    for (final (index, item) in raw.take(5).whereType<Map>().indexed) {
      final text = item['content'];
      if (text is! String || item['kind'] != 'shared_experience' ||
          (item['semantic'] ?? 'shared_experience') != 'shared_experience' ||
          (item['action'] ?? 'append') != 'append' || _other.hasMatch(text) ||
          _project.hasMatch(text) || _unconfirmed.hasMatch(text)) continue;
      if (_evidence.any((s) {
        // A terse verified answer can support a matching recollection even
        // when just one side says “这一竿”. Keep distinct everyday clauses out.
        if (!experience(s) && !castDetail(s)) {
          if (castDetail(text)) return _same(text, s);
          final detail = s.replaceAll(_remove, '');
          return detail.isNotEmpty && text.replaceAll(_remove, '') == detail;
        }
        return (castDetail(text) || _event.hasMatch(text)) &&
            castDetail(text) == castDetail(s) && (s.contains(text) || _same(text, s));
      })) indices.add(index);
    }
    return indices;
  }

  static String qualify(String text) => _name.hasMatch(text) ? text : '在拉拉米山谷里，$text';
  static List<String> tags(List<String> input) => <String>{
    tag, '游戏',
    for (final t in input) if (!const {'山谷','小鲸鱼山谷','LLMValley'}.contains(t)) t,
  }.take(12).toList(growable: false);
}
