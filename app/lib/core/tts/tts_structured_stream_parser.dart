import 'tts_text_processor.dart';

/// Incrementally separates immersive narration from quoted dialogue without
/// waiting for the complete model response. Only closed sentences/lines are
/// emitted during streaming; [finish] is reserved for a verified terminal
/// response, so an interrupted tail is never spoken accidentally.
class TtsStructuredStreamParser {
  final StringBuffer _buffer = StringBuffer();
  TtsSpeechRole? _role;
  static const _quotes = {'「': '」', '“': '”', '"': '"', '『': '』'};
  final _closing = <String>[];

  List<TtsPreparedUnit> add(String delta) {
    if (delta.isEmpty) return const <TtsPreparedUnit>[];
    final ready = <TtsPreparedUnit>[];
    for (final rune in delta.runes) {
      final character = String.fromCharCode(rune);
      if (character == '\r') continue;
      if (_role == null) {
        if (character.trim().isEmpty) continue;
        final end = _quotes[character];
        if (end != null) {
          _role = TtsSpeechRole.dialogue;
          _closing.add(end);
          continue;
        }
        _role = TtsSpeechRole.narration;
        if (_isNarrationOpen(character)) continue;
      }

      if (character == '\n') {
        _emit(ready);
        continue;
      }
      if (_role == TtsSpeechRole.dialogue) {
        // Preserve inner quotes across chunks and sentence breaks.
        if (_closing.last == character) {
          _closing.removeLast();
          if (_closing.isEmpty) {
            _emit(ready);
            continue;
          }
        } else {
          final end = _quotes[character];
          if (end != null) _closing.add(end);
        }
      } else if (_isNarrationClose(character)) {
        _emit(ready);
        continue;
      }
      _buffer.write(character);
      if (_isSentenceBoundary(character)) _emit(ready, keepRole: true);
    }
    return ready;
  }

  List<TtsPreparedUnit> finish() {
    final ready = <TtsPreparedUnit>[];
    _emit(ready);
    return ready;
  }

  void reset() {
    _buffer.clear();
    _closing.clear();
    _role = null;
  }

  void _emit(List<TtsPreparedUnit> target, {bool keepRole = false}) {
    final text = _buffer.toString().trim();
    final role = _role;
    _buffer.clear();
    if (text.isNotEmpty && role != null) {
      target.add(TtsPreparedUnit(text: text, role: role));
    }
    if (!keepRole) {
      _role = null;
      _closing.clear();
    }
  }

  static bool _isSentenceBoundary(String value) =>
      const <String>{'。', '！', '？', '!', '?', '；', ';'}.contains(value);

  static bool _isNarrationOpen(String value) =>
      const <String>{'（', '('}.contains(value);

  static bool _isNarrationClose(String value) =>
      const <String>{'）', ')'}.contains(value);
}
