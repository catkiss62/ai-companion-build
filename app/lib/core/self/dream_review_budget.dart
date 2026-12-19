import 'dart:convert';

import 'dream_contract.dart';

/// Reduce only historical context. Fresh sources consume a cursor and may
/// never be shortened here. Keep a separate receipt for each contiguous
/// passage, so quotation checks cannot bridge two disjoint excerpts.
abstract final class DreamReviewBudget {
  static String _window(String text, int start, int end) {
    if (start > 0 && (text.codeUnitAt(start) & 0xfc00) == 0xdc00) start--;
    if (end < text.length && (text.codeUnitAt(end) & 0xfc00) == 0xdc00) end++;
    return text.substring(start, end);
  }

  static List<String> _passages(String text, Set<String> quotes, int width) {
    if (text.length <= width) return [text];
    final windows = <String>{};
    for (final quote in quotes) {
      final at = text.indexOf(quote);
      if (at < 0 || quote.isEmpty) continue;
      final length = width < quote.length ? quote.length : width;
      final start = (at - (length - quote.length) ~/ 3)
          .clamp(0, text.length - length).toInt();
      windows.add(_window(text, start, start + length));
    }
    if (windows.isEmpty) return [_window(text, 0, width)];
    if (windows.fold<int>(0, (sum, w) => sum + w.length + 3) >= text.length) {
      return [text];
    }
    return windows.toList();
  }

  static Map<String,List<String>> compact({
    required Map<String,Object?> input,
    required List<DreamSource> sources,
    required Iterable<Map<String,dynamic>> insights,
    required int budget,
  }) {
    final quotes = <String,Set<String>>{};
    for (final insight in insights) {
      for (final ref in DreamContract.records(insight['evidence'])) {
        final id = DreamContract.string(ref['id']);
        (quotes[id] ??= <String>{}).add(DreamContract.string(ref['quote']));
      }
    }
    final sent = <String,List<String>>{};
    for (final width in [480, 180, 64]) {
      final rows = <Map<String,Object?>>[];
      for (final source in sources) {
        final parts = source.fresh ? [source.text] :
            _passages(source.text, quotes[source.id] ?? const <String>{}, width);
        sent[source.id] = parts;
        rows.add({...source.toJson(), 'text': parts.join('\n…\n')});
      }
      input['sources'] = rows;
      if (jsonEncode(input).length <= budget) return sent;
    }
    // Leave the historical integration candidates intact. The rest of the
    // background is optional and cannot be used as evidence in any phase.
    input['recent_revisions'] = <Object?>[];
    input['background'] = DreamContract.records(input['background'])
        .where((r) => r['kind'] == 'private_historical_candidates').toList();
    return sent;
  }

  static bool permits(Map<String,List<String>> sent, Map<String,dynamic>? payload) =>
      DreamContract.records(payload?['changes']).every((change) =>
          DreamContract.records(change['evidence']).every((ref) =>
              sent[ref['id']]?.any((part) =>
                  part.contains(DreamContract.string(ref['quote']))) == true));
}
