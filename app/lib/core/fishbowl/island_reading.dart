import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import 'island_client.dart';

/// A reading window lives for one decision. Only the model's view is shortened.
/// Validation, billing and contacts keep the unmodified town data.
class IslandReading {
  static const _preview = 1500;
  static const _total = 4500;
  static const _maxMarks = 8;
  static final _book = RegExp(
    r'小说|读书|看书|书名|书籍|书摘|章节|书页|读物|连载|文摘|长文|阅读|'
    r'第[一二三四五六七八九十百千万零〇0-9]+[章回卷]|'
    r'^(?:book|novel|chapter|article|excerpt|literature)(?:s|_id|_title|_text|_body)?$',
    caseSensitive: false,
  );
  static final _body = RegExp(
    r'^(?:正文|全文|内容|片段|选段|段落|原文|文本|文稿|节选|书中内容|'
    r'text|body|content|full_text|paragraphs?|passage|excerpt|prose)$',
    caseSensitive: false,
  );
  static final _preserve = RegExp(
    r'私信|小手机|消息|动态|聊天|对话|规则|回执|价格|费用|报名|'
    r'约定|约你|来信|招呼|好友|鲸遇|社交|邀请|选项|注意事项|'
    r'^(?:rules?|prices?|messages?|phone|social|actions?|options?|reply|hint|'
    r'contacts?|friends?|inbox|dialogue|instructions?|offers?|records?)$',
    caseSensitive: false,
  );

  final _fetched = <String, Map<String, dynamic>>{};
  final _localKeys = <String, String>{};
  final _presented = <String>{};
  final _passages = <_Passage>[];
  final _prior = <String, int>{};
  final _pending = <String, int>{};
  int _remaining = _total;

  bool get changed => _pending.isNotEmpty;

  // Use the same canonical request as the transport, ignoring model-only
  // fields. The local reader has no transport, permissions or purchase path.
  Future<Map<String, dynamic>> lookup(
    Map request,
    Future<Map<String, dynamic>> Function() fetch,
  ) async {
    if (request['topic'] == '续读') return {};
    final key = jsonEncode(IslandClient.canonicalLook(request));
    _localKeys[_wireKey(request)] = key;
    final previous = _fetched[key];
    if (previous != null) return previous;
    final data = await fetch();
    // Retain only validation fields. Never feed the same offers back to
    // withLookups or keep a second copy of a potentially large response.
    _fetched[key] = {
      for (final field in ['ok', 'fish_id', '_staleRead'])
        if (data.containsKey(field)) field: data[field],
    };
    return data;
  }

  // Local lookups already have a transport key. The official runner instead
  // sends the actual wire read with its response. Preserve new filters, topics
  // and page numbers without reapplying the local outgoing allowlist.
  static String _wireKey(Map request) {
    final keys = request.keys.whereType<String>().toList()..sort();
    final page = int.tryParse('${request['page']}') ?? request['page'];
    return jsonEncode({
      'topic': request['topic'],
      if (page != null && page != 1) 'page': page,
      for (final k in keys)
        if (k != 'topic' && k != 'page' && !(k == 'do' && request[k] == 'look'))
          k: request[k],
    });
  }

  String page(Map data, Map request, {bool owner = false}) {
    final topic = request['topic'];
    if (topic == '续读') {
      final id = int.tryParse('${request['part']}') ?? 0;
      if (id < 1 || id > _passages.length) return '没有这个本轮片段。';
      return _next(_passages[id - 1], id);
    }
    final wire = owner ? '' : _wireKey(request);
    final key = _localKeys[wire] ?? wire;
    if (!owner && !_presented.add(key)) return '本轮已查过这一页。请用原结果或按片段提示续读。';
    final limit = owner && topic == '怎么做' ? 8000 : 5000;
    if (const {'怎么做', '我的', '镇规', '价', '订单', '我的店'}.contains(topic)) {
      return islandReadText(data, limit: limit);
    }
    final raw = data['text'];
    final items = data['items'];
    Object? modified;
    if (raw is String && raw.trim().isNotEmpty) {
      final book =
          _book.hasMatch('$topic') || _book.hasMatch(islandText(raw, 320));
      if (book || (!owner && topic == '店') || raw.trimLeft().startsWith('{')) {
        modified = _message(
          raw,
          key,
          allowPlain: true,
          book: book,
          owner: owner,
        );
      }
      if (modified is String && raw != modified) {
        return islandReadText({...data, 'text': modified}, limit: limit);
      }
    } else if (items is Map || items is List) {
      modified = _project(items, key, owner: owner);
      if (!identical(items, modified)) {
        return islandReadText({...data, 'items': modified}, limit: limit);
      }
    }
    return islandReadText(data, limit: limit);
  }

  /// A reply hint, speaker identity or price is never a reading sample. Only
  /// inspect user-role literary bodies. Unknown/malformed packets keep the
  /// original packet-size guard instead of passing partial JSON to the model.
  Map packet(Map original) {
    final messages = original['messages'];
    if (messages is! List) return original;
    final book = _book.hasMatch('${original['purpose']}');
    final isle = original['isle'];
    return {
      ...original,
      'messages': [
        for (final m in messages)
          if (m is Map && m['role'] == 'user' && m['content'] is String)
            {
              ...m,
              'content': _message(m['content'], 'inline', allowPlain: book),
            }
          else
            m,
      ],
      if (isle is Map && isle['ask'] is Map)
        'isle': {...isle, 'ask': _project(isle['ask'], 'ask')},
    };
  }

  String _message(
    String text,
    String key, {
    required bool allowPlain,
    bool book = true,
    bool owner = false,
  }) {
    if (text.length <= _preview && _remaining >= _preview) return text;
    final start = text.indexOf('{');
    if (start >= 0 && start < 128) {
      final end = _objectEnd(text, start);
      if (end <= start) return text;
      try {
        final value = jsonDecode(text.substring(start, end + 1));
        final edited = _project(value, key, owner: owner);
        if (identical(edited, value)) return text;
        return text.replaceRange(start, end + 1, jsonEncode(edited));
      } on FormatException {
        return text;
      }
    }
    final intro = islandText(text, 320);
    if ((!allowPlain && !_book.hasMatch(intro)) || _preserve.hasMatch(intro)) {
      return text;
    }
    return _open(text, key, owner: owner, bookmark: book);
  }

  // Only rewrite the first, balanced scene. A question or example JSON may
  // follow it, and a chapter may itself contain braces or escaped quotes.
  static int _objectEnd(String text, int start) {
    var quoted = false, depth = 0;
    for (var i = start; i < text.length; i++) {
      final ch = text.codeUnitAt(i);
      if (quoted && ch == 92) {
        i++;
      } else if (ch == 34) {
        quoted = !quoted;
      } else if (!quoted && ch == 123) {
        depth++;
      } else if (!quoted && ch == 125 && --depth == 0) {
        return i;
      }
    }
    return -1;
  }

  Object? _project(
    Object? node,
    String key, {
    bool literary = false,
    bool owner = false,
    int depth = 0,
  }) {
    if (depth >= 12) return node;
    if (node is List) {
      List? copy;
      for (var i = 0; i < node.length; i++) {
        final edited = _project(
          node[i],
          key,
          literary: literary,
          owner: owner,
          depth: depth + 1,
        );
        if (!identical(node[i], edited)) (copy ??= List.of(node))[i] = edited;
      }
      return copy ?? node;
    }
    if (node is! Map) return node;
    final book =
        literary ||
        _book.hasMatch('${node['kind']}') ||
        _book.hasMatch('${node['type']}') ||
        node.keys.any((k) => _book.hasMatch('$k'));
    Map? copy;
    for (final e in node.entries) {
      final name = e.key.toString();
      final value = e.value;
      if (_preserve.hasMatch(name) ||
          name == '书名' ||
          name.endsWith('_id') ||
          name.endsWith('_title')) {
        continue;
      }
      final section = _book.hasMatch(name);
      final body = section || book && _body.hasMatch(name);
      Object? edited = value;
      if (value is String && body) {
        edited = _open(value, key, owner: owner);
      } else if (body && value is List && value.every((s) => s is String)) {
        final joined = value.join('\n');
        final shown = _open(joined, key, owner: owner);
        if (shown != joined) edited = [shown];
      } else if (value is Map || value is List) {
        edited = _project(
          value,
          key,
          literary: body,
          owner: owner,
          depth: depth + 1,
        );
      }
      if (!identical(value, edited)) (copy ??= Map.of(node))[name] = edited;
    }
    return copy ?? node;
  }

  String _open(
    String raw,
    String key, {
    required bool owner,
    bool bookmark = true,
  }) {
    if (raw.isEmpty) return raw;
    if (raw.length <= _preview && raw.length <= _remaining) {
      _remaining -= raw.runes.length;
      return raw;
    }
    if (_remaining == 0) return '【本轮长文试读额度已用完】';
    final text = raw
        .replaceAll(RegExp(r'(?:fbo_|isk_|sk-)[A-Za-z0-9_-]+'), '＊＊＊')
        .replaceAll(
          RegExp(r'https?://[^\s"<>]+', caseSensitive: false),
          '[岛上链接]',
        );
    final length = text.runes.length;
    if (length <= _preview && length <= _remaining) {
      _remaining -= length;
      return text;
    }
    final digest = sha256.convert(utf8.encode('$key\n$text')).toString();
    final existing = _passages.indexWhere((p) => p.digest == digest);
    if (existing >= 0) return '【同本轮第${existing + 1}段】';
    final cursor = (bookmark ? _prior[digest] ?? 0 : 0).clamp(0, length);
    final part = _Passage(text, digest, cursor, length, bookmark);
    _passages.add(part);
    final id = _passages.length;
    if (cursor > 0) {
      final lead = islandText(text, _remaining.clamp(0, 40));
      _remaining -= lead.runes.length;
      return '$lead…【上次已看到第$cursor字】${_hint(part, id)}';
    }
    return _next(part, id, owner: owner);
  }

  String _next(_Passage part, int id, {bool owner = false}) {
    if (part.cursor >= part.length) return '这一段已经读完。';
    if (_remaining <= 0) return '本轮已读完长文额度，请先做决定。';
    final chars = part.text.runes
        .skip(part.cursor)
        .take(_remaining.clamp(0, _preview));
    final slice = String.fromCharCodes(chars);
    final count = slice.runes.length;
    part.cursor += count;
    _remaining -= count;
    if (part.bookmark && !owner) _pending[part.digest] = part.cursor;
    if (owner) return '$slice…【长文试读，未展示全文】';
    return '$slice${_hint(part, id)}';
  }

  String _hint(_Passage p, int id) {
    if (p.cursor >= p.length) return '【本段读完】';
    if (_remaining == 0) return '【本轮试读到此，下次可续读】';
    return '【仅试读至第${p.cursor}字，想接着看可返回 {"world":{"do":"look","topic":"续读","part":$id}}】';
  }

  // Receiver diagnostics publish an allowlist. This private field contains
  // only fingerprints and offsets, never titles, requests or text.
  Map<String, int> _marks(Map stats, int epoch) {
    final marks = stats['reading'];
    if (marks is! Map || marks['epoch'] != epoch || marks['pages'] is! Map) {
      return {};
    }
    return {
      for (final e in (marks['pages'] as Map).entries)
        if (e.key is String &&
            RegExp(r'^[0-9a-f]{64}$').hasMatch(e.key) &&
            e.value is int &&
            e.value > 0)
          e.key as String: e.value as int,
    };
  }

  Future<void> load(Database db, String fish, int epoch) async {
    try {
      final rows = await db.query(
        'island_receiver_state',
        columns: ['stats'],
        where: 'fish=?',
        whereArgs: [fish],
      );
      if (rows.isNotEmpty) {
        _prior.addAll(_marks(jsonDecode(rows.first['stats'] as String), epoch));
      }
    } catch (_) {
      // A corrupt optional bookmark must not suppress an island interaction.
    }
  }

  Future<void> save(Database db, String fish, int epoch) async {
    if (!changed) return;
    try {
      await db.transaction((txn) async {
        final rows = await txn.rawQuery(
          'SELECT s.stats FROM fish f LEFT JOIN island_receiver_state s ON s.fish=f.id '
          'WHERE f.id=? AND f.enabled=1 AND f.epoch=?',
          [fish, epoch],
        );
        if (rows.isEmpty) return;
        final stats =
            jsonDecode((rows.single['stats'] as String?) ?? '{}') as Map;
        final pages = _marks(stats, epoch);
        for (final entry in _pending.entries) {
          final old = pages.remove(entry.key) ?? 0;
          pages[entry.key] = old > entry.value ? old : entry.value;
        }
        while (pages.length > _maxMarks) {
          pages.remove(pages.keys.first);
        }
        stats['reading'] = {'epoch': epoch, 'pages': pages};
        await txn.insert('island_receiver_state', {
          'fish': fish,
          'stats': jsonEncode(stats),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
      _pending.clear();
    } catch (_) {
      // Saving a reading position is best-effort, just like receiver metrics.
    }
  }
}

class _Passage {
  final String text;
  final String digest;
  int cursor;
  final int length;
  final bool bookmark;

  _Passage(this.text, this.digest, this.cursor, this.length, this.bookmark);
}
