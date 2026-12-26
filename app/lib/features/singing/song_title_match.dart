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

  // Only split an unquoted "王菲红豆" or "王菲的红豆" against an actual
  // artist/title pair. Never drop an unknown prefix or a version suffix.
  static bool catalog(
    String input,
    Iterable<String> titles, {
    required String artist,
    required String original,
    String requestedArtist = '',
  }) {
    if (titles.any((title) => exact(input, title))) return true;
    if (requestedArtist.isNotEmpty) return false;
    final key = normalize(input);
    for (final credit in {artist, original, ...artist.split(' / ')}) {
      final prefix = normalize(credit);
      if (prefix.isEmpty || !key.startsWith(prefix)) continue;
      final rest = key.substring(prefix.length);
      if (titles.any((title) => exact(rest, title) ||
          rest.startsWith('的') && exact(rest.substring(1), title))) {
        return true;
      }
    }
    return false;
  }

  static bool near(String input, String candidate) =>
      !_version.hasMatch(candidate) &&
      _oneEdit(normalize(input), base(candidate));

  // Compare with the ordinals on this page. Do not normalize away a sign
  // (+1/-1 in group chat), or a pitch marker in a copied menu line.
  static int? menuIndex(String text, int count) {
    final token = RegExp(
      r'^(?:就选|选|就)?第?\s*(\d{1,3}|[一二两三四五六七八九十百零]{1,5})\s*(?:首|个|号|项|版)?(?:吧)?[！!。]*$',
    ).firstMatch(text.trim())?[1];
    if (token == null) return null;
    final number = int.tryParse(token);
    if (number != null) return number - 1;
    const digits = '零一二三四五六七八九';
    for (var n = 1; n <= count && n < 1000; n++) {
      final name = StringBuffer();
      if (n >= 100) {
        name.write(digits[n ~/ 100]);
        name.write('百');
        if (n % 100 > 0 && n % 100 < 10) name.write('零');
      }
      if (n % 100 >= 10) {
        if (n >= 20) name.write(digits[n ~/ 10 % 10]);
        name.write('十');
      }
      if (n % 10 != 0) name.write(digits[n % 10]);
      if (token.replaceAll('两', '二') == name.toString()) return n - 1;
    }
    return -1;
  }

  static bool menuLabel(String text, String label) {
    final line = text.trim();
    return line == label || line == label.replaceFirst(RegExp(r'^\d+\. '), '');
  }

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
