import 'dart:convert';

import '../autonomy/web_page_evidence.dart';

typedef WebAnswerReceipt = ({String prompt, List<WebPageSource> pages});

/// Replace only the previews of tool receipts already present in this attempt.
/// No new read, reauthorization, history lookup or replay is involved.
class WebAnswerEvidence {
  WebAnswerEvidence(this.receipts);
  final List<WebAnswerReceipt> receipts;
  List<Map<String, Object?>>? submitted;
  Map<String, Object?>? diagnostic;

  // These are conservative local input+output envelopes, not advertised
  // capacity. Custom gateways do not guarantee the upstream model's window.
  static int _window(
    String model, {
    required bool plan,
    required bool official,
  }) {
    final name = model.trim().toLowerCase();
    if (official && name.startsWith('deepseek-v4-')) return 98304;
    if (plan && name.startsWith('deepseek-')) return 65536;
    if (name.contains('gemini-3') || name.startsWith('glm-5')) return 49152;
    return 32768;
  }

  // Reserve generously for CJK, punctuation, tool syntax and chat framing.
  // Do not use the text of an old relay request as the next model's budget.
  static int _estimate(Object value) {
    final raw = jsonEncode(value);
    var units = 0;
    for (final code in raw.codeUnits) {
      units += code < 128 ? 1 : 2;
    }
    return (units + 1) ~/ 2;
  }

  List<Map<String, Object?>> prepare(
    List<Map<String, Object?>> messages, {
    required String model,
    required List<Map<String, Object?>> tools,
    required int outputTokens,
    bool plan = false,
    bool official = false,
  }) {
    final active = <WebPageSource>[];
    // Chat uses native tool results, the initial tool section and the
    // JSON-encoded agent_request outcome list. Preserve protocol pairing,
    // URL, time, errors and all other outcomes, even under context pressure.
    List<Map<String, Object?>> project(String Function(WebPageSource) render) {
      final result = <Map<String, Object?>>[];
      for (final message in messages) {
        // Keep the tool protocol but never deliver a former planner's or
        // writer's reasoning to the model now answering from the sources.
        if (message['role'] == 'assistant' &&
            message.containsKey('reasoning_content')) {
          result.add({...message, 'reasoning_content': ''});
          continue;
        }
        final raw = message['content'];
        final tool = message['role'] == 'tool';
        final section =
            message['role'] == 'system' &&
            raw is String &&
            raw.startsWith('【本轮真实工具结果 / AGENT_TOOL_RESULT】');
        if ((!tool && !section) || raw is! String) {
          result.add(message);
          continue;
        }
        var content = raw;
        for (final receipt in receipts) {
          final nested =
              tool &&
              raw.startsWith('{"request_valid":') &&
              raw.contains(jsonEncode(receipt.prompt));
          if (!nested &&
              !(section && raw.contains(receipt.prompt)) &&
              !(tool && raw == receipt.prompt)) {
            continue;
          }
          var start = 0;
          final replacement = StringBuffer();
          for (final source in receipt.pages) {
            final pos = receipt.prompt.indexOf(source.preview, start);
            if (pos < 0) continue;
            replacement.write(receipt.prompt.substring(start, pos));
            replacement.write(render(source));
            start = pos + source.preview.length;
          }
          if (start == 0) continue;
          replacement.write(receipt.prompt.substring(start));
          content = nested
              ? content.replaceFirst(
                  jsonEncode(receipt.prompt),
                  jsonEncode(replacement.toString()),
                )
              : content.replaceFirst(receipt.prompt, replacement.toString());
        }
        result.add({...message, 'content': content});
      }
      return result;
    }

    final base = project((source) {
      active.add(source);
      return '';
    });
    if (active.isEmpty) {
      diagnostic = null;
      return submitted = messages;
    }
    final input =
        _window(model, plan: plan, official: official) -
        outputTokens -
        _estimate(tools) -
        1536 -
        messages.length * 8;
    final fixed = _estimate(base);
    var free = (input - fixed).clamp(0, 98304);
    // Give every source a share first. Redistribute the spare capacity on
    // short pages before selecting passages in longer ones.
    final shorterFirst = [...active]
      ..sort(
        (a, b) => (a.part == null ? a.body.length : a.preview.length).compareTo(
          b.part == null ? b.body.length : b.preview.length,
        ),
      );
    final views = <WebPageSource, WebPageView>{};
    List<Map<String, Object?>> fit(int available) {
      for (var i = 0; i < active.length; i++) {
        final source = shorterFirst[i];
        final view = source.view(maxChars: available ~/ (active.length - i));
        views[source] = view;
        available = (available - view.text.length).clamp(0, available);
      }
      return project((source) => views[source]!.text);
    }

    var request = fit(free);
    // Measure the actual nested JSON as well. Escaping quotes/newlines can
    // consume considerably more room than a raw page of ordinary prose.
    final measured = _estimate(request);
    if (measured > input && free > 0) {
      free = (free * free ~/ (measured - fixed)) * 9 ~/ 10;
      request = fit(free);
      if (_estimate(request) > input) {
        free = 0;
        request = fit(0);
      }
    }
    diagnostic = {
      'pageCount': active.length,
      'wholePages': active.where((s) => views[s]!.whole).length,
      'estimatedRoom': free,
      'coverage': [
        for (final page in active)
          {'parts': views[page]!.parts, 'excerpts': views[page]!.excerpts},
      ],
    };
    return submitted = request;
  }
}
