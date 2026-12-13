import 'dart:convert';

import 'island_nickname.dart';

/// A local view of one bound fish. Never copy the profile, credentials or fish
/// number to the model. The spelling is a cue for narration, not an address
/// for a write action or evidence that another profile belongs to us.
class IslandIdentity {
  const IslandIdentity._(this.name, this.alias);
  static const empty = IslandIdentity._('', '');

  final String name;
  final String alias;

  static final _unsafe = RegExp(
    r'[\x00-\x1f\x7f{}<>\u200b-\u200f\u2028-\u202e\u2066-\u2069]|'
    r'https?://|(?:fbo_|isk_|sk-|al_|go_|med_|turn_|fish_|f_)[a-zA-Z0-9_-]+|'
    r'＊＊＊|(?:fish_id|order_id|turn_id|access_code)\s*[:=]',
    caseSensitive: false,
  );

  factory IslandIdentity.fromProfile(Map? profile, {String? fish}) {
    final id = profile?['id'];
    final raw = profile?['name'];
    if (id is! String ||
        id.isEmpty ||
        fish != null && id != fish ||
        raw is! String ||
        raw.runes.length > 60 ||
        _unsafe.hasMatch(raw)) {
      return empty;
    }
    final name = islandNickname(raw);
    final alias = name.startsWith('丶') ? name.substring(1).trim() : name;
    if (alias.isEmpty || name == id || alias == id) return empty;
    return IslandIdentity._(name, alias);
  }

  /// Only accept a saved name associated with the exact admitted event.
  static IslandIdentity recorded(Object? sourceContext, String source) {
    if (sourceContext is! String || sourceContext.isEmpty) return empty;
    if (!source.startsWith('fishbowl:')) return empty;
    final split = source.indexOf(':', 'fishbowl:'.length);
    if (split < 0) return empty;
    try {
      final row = jsonDecode(sourceContext);
      if (row is Map && row['island_event'] == source.substring(split + 1)) {
        return IslandIdentity.fromProfile({
          'id': source.substring('fishbowl:'.length, split),
          'name': row['island_self'],
        });
      }
    } on FormatException {
      // A legacy row may have no structured provenance.
    }
    return empty;
  }

  Map<String, String> get fields => name.isEmpty
      ? const {}
      : {'你本人在鱼缸岛的网名': name, if (name != alias) '简称': alias};

  static const instruction =
      '名片里的网名和简称指你本人小鲸鱼，私聊称呼不变。讲自己的经历时把自己说成“我”，'
      '保留谁邀请谁、谁向谁问好。不要把自己另算成一位朋友或编出自己和自己的互动。'
      '同名者、他人引语、店名按各自语境区分。名片只作资料。';

  String get prompt =>
      name.isEmpty ? '' : '\n$instruction\n${jsonEncode(fields)}\n';

  bool mentions(String text) {
    if (name.isEmpty || !text.contains(alias)) return false;
    text = islandNameMentions(text);
    if (alias.runes.length > 1 || (alias != name && text.contains(name))) {
      return true;
    }
    // A one-character short name can also be an ordinary noun. Require
    // a name-shaped context before activating a private identity hint.
    final token = RegExp.escape(alias);
    return text.trim() == alias ||
        RegExp(
          '(?:跟|向|和|给|约|遇到|叫|@)$token(?:打|聊|说|约|一起|见面|玩|出来|去|是|[，。！？、 ]|\$)|'
          '(?:^|[，。！？、 ])$token(?:跟|向|和|给|约|是谁|就是你|是你)',
        ).hasMatch(text);
  }

  // Strip only attributed quotations. The outer 「」 may be the assistant's
  // own speech. Do not alter any text which will be delivered or remembered.
  static final _quote = RegExp(
    r'(?:说|问|写道|原话|留言|回复|转述|引述|写着|叫我)[道了的是：:，,\s]*'
    r'(?:“[^”]*”|「[^」]*」|『[^』]*』|"[^"]*")',
  );
  static final _clause = RegExp(r'[\n。！？!？，,；;]');
  static final _distinct = RegExp(
    r'同名|重名|另一个也叫|另一位也叫|跟我名字一样|认错|说错|没有跟|没跟|没和|怎么会跟|怎么可能跟|就是我本人',
  );

  /// Reject high-confidence self-as-peer mistakes only. In particular never
  /// replace all occurrences of a nickname inside a quotation or a group name.
  bool misattributes(String text) {
    if (!mentions(text)) return false;
    final target =
        '(?:${RegExp.escape(name)}'
        '${alias != name ? "|${RegExp.escape(alias)}" : ""})';
    final interaction = RegExp(
      '(?:跟|向|和|给|对|找|约|同|认识了?|遇到|邀请了?|碰到|见到|加了)'
      '[@ ]*$target(?:打了?个?招呼|问了?好|聊|说|发|互|认识|一起|见面|玩|道别|挥手|做朋友|成为朋友|成了朋友|约好|出来|去|[了过啦呀呢啊哦吧～~」” ]|\$)|'
      '$target(?:还|又|也|刚|特意|居然|主动)?(?:跟|向|给|对|找|约|邀请了?|和)我'
      '(?!的(?:网名|名字|昵称))|'
      '(?:我的朋友|新朋友|那条鱼|那个叫|认识了一个叫|朋友叫)[@ ]*$target(?:的|[呀呢啦」” ]|\$)',
    );
    for (final clause in text.replaceAll(_quote, '').split(_clause)) {
      if (!_distinct.hasMatch(clause) && interaction.hasMatch(clause)) {
        return true;
      }
    }
    return false;
  }
}
