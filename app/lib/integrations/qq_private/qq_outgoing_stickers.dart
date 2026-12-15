import 'dart:convert';

import 'package:crypto/crypto.dart';

/// A short-lived fallback for group events where QQ did not identify the bot
/// or preserve the outbound message ID. Only confirmed sticker parts enter it.
/// No original image, URL or message text is retained.
class QqOutgoingStickers {
  static const _window = Duration(seconds: 30);
  final _recent = <String, int>{};

  static String _key(String cid, String identity, String digest, String text) =>
      sha256
          .convert(
            utf8.encode(jsonEncode([cid, identity, digest, text.trim()])),
          )
          .toString();

  void confirmed({
    required String cid,
    required String identity,
    required String digest,
    required String text,
    required int startedAt,
  }) {
    final key = _key(cid, identity, digest, text);
    _recent.remove(key);
    _recent[key] = startedAt;
    if (_recent.length > 64) _recent.remove(_recent.keys.first);
  }

  // Compare the source's original receive time, even for a later quote or
  // save request. A new message referencing an old image has its own sender.
  bool matches({
    required String cid,
    required String identity,
    required String digest,
    required String text,
    required int receivedAt,
  }) {
    if (_recent.isEmpty) return false;
    final start = _recent[_key(cid, identity, digest, text)];
    return start != null &&
        receivedAt >= start &&
        receivedAt - start <= _window.inMilliseconds;
  }

  void clear() => _recent.clear();
}
