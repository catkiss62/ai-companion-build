import 'dart:math';

abstract final class SongTitleMatch {
  static bool artistMatches(String requested, String credited, String original) {
    final name = normalize(requested);
    return name.isEmpty || [credited, original, ...credited.split(' / ')]
        .any((artist) => normalize(artist) == name);
  }

  static String normalize(String text) => text
      .toLowerCase()
      .replaceAll('（', '(')
      .replaceAll('）', ')')
      .replaceAll(RegExp(r'''[\s《》「」『』〈〉"'“”‘’·・，,。.！!？?~～：:&＋+、_\-]'''), '');

  static final _bracket = RegExp(r'[（(【\[].*?[）)】\]]');
  static final _version = RegExp(
    r'现场|現場|伴奏|清唱|纯音乐|純音樂|串烧|串燒|合集|改编|改編|钢琴|鋼琴|翻唱|片段|副歌|试听|試聽|变速|變速|加速|慢速|演唱会|演唱會|版|'
    r'\b(?:live|remix|cover|acoustic|karaoke|instrumental|preview|slowed|sped up|version|edit|demo)\b',
    caseSensitive: false,
  );

  static final _live = RegExp(r'\blive\b|现场|現場', caseSensitive: false);

  static String base(String title, {bool allowLive = false}) => normalize(
    title.replaceAllMapped(
      _bracket,
      (m) => _version.hasMatch(m[0]!) && !(allowLive && _live.hasMatch(m[0]!))
          ? m[0]!
          : '',
    ),
  );

  static bool exact(String input, String candidate) =>
      normalize(input).isNotEmpty &&
      (normalize(input) == normalize(candidate) ||
          base(candidate).isNotEmpty && base(candidate) == normalize(input));

  static bool near(String input, String candidate) =>
      !_version.hasMatch(candidate) &&
      _oneEdit(normalize(input), base(candidate));

  // Only one insertion, deletion or substitution. Very short titles give too
  // little evidence to propose an alternative.
  static bool _oneEdit(String a, String b) {
    final left = a.runes.toList(), right = b.runes.toList();
    if (min(left.length, right.length) < 3 ||
        (left.length - right.length).abs() > 1 ||
        a == b) {
      return false;
    }
    var i = 0, j = 0, edits = 0;
    while (i < left.length && j < right.length) {
      if (left[i] == right[j]) {
        i++;
        j++;
      } else {
        if (++edits > 1) return false;
        if (left.length >= right.length) i++;
        if (right.length >= left.length) j++;
      }
    }
    return edits + left.length - i + right.length - j == 1;
  }
}
