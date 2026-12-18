/// Owner typing conventions only. Never run spoken text or message bodies
/// through the search projection below.
const islandNameQuotes = {
  '“': '”',
  '「': '」',
  '『': '』',
  '‘': '’',
  '"': '"',
  '＂': '＂',
  "'": "'",
};

/// Compare an entire nickname, retaining punctuation and internal quotes.
/// For example, “青”和“白” is not a single quoted name.
String islandNickname(String value) {
  final name = value.trim();
  if (name.length < 2) return name;
  final end = islandNameQuotes[name[0]];
  if (end == null || name.indexOf(end, 1) != name.length - 1) return name;
  final inner = name.substring(1, name.length - 1).trim();
  return inner.isEmpty ? name : inner;
}

final _islandMentions = RegExp(
  islandNameQuotes.entries
      .map((e) {
        final open = RegExp.escape(e.key);
        final close = RegExp.escape(e.value);
        final pair = '$open[^$open$close\\r\\n]{1,64}$close';
        return e.key == "'" ? '(?<![a-zA-Z0-9])$pair(?![a-zA-Z0-9])' : pair;
      })
      .join('|'),
);

/// Read-only search keys (memory and album). Keep the original source text
/// for display and for transfer to the selected recipient.
String islandNameMentions(String value) =>
    value.replaceAllMapped(_islandMentions, (m) => islandNickname(m[0]!));

Iterable<String> quotedIslandNames(String text) =>
    _islandMentions.allMatches(text).map((m) => m[0]!);
