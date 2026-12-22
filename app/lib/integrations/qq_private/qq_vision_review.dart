import 'dart:collection';
import '../../core/ai/qq_vision_observation.dart';
import '../../core/ai/vision_excerpt.dart';
import '../../core/qq/qq_mention_targets.dart';
import '../../core/qq/qq_message_material.dart';

typedef QqReviewSource = ({Map<String, Object?> row, List<String?> urls});
typedef QqCollectionTarget = ({QqReviewSource source, int ordinal});

/// Temporary attachment locators for questions about recently received images.
/// No image bytes or locators enter archives, diagnostics or model prompts.
class QqVisionReview {
  static const _groupImageLimit = 10;
  static const _privateLifetime = Duration(minutes: 4);
  static const _recentMs = 90 * 1000;
  final _privateSources = <int, QqReviewSource>{};
  final _groupSources = <String, SplayTreeMap<int, QqReviewSource>>{};
  // Bound to the same short-lived locator list, never persisted or sent to a model.
  final _originals = Expando<Map<int, String>>();

  void rememberOriginal(String cid, int seq, int ordinal, String hash) {
    final source = _groupSources[cid]?[seq] ?? _privateSources[seq];
    if (source == null || source.row['conversation_id'] != cid ||
        ordinal >= source.urls.length || source.urls[ordinal] == null) return;
    (_originals[source.urls] ??= {})[ordinal] = hash;
  }

  String? originalHash(QqCollectionTarget target) =>
      _originals[target.source.urls]?[target.ordinal];

  bool hasPictureContext(Map<String, Object?> row, int now, int resetAt) {
    final meta = QqMessageMaterial.fromRow(row);
    if (meta.imageOrigins.isNotEmpty) return true;
    if (meta.kind == 'quote' || (row['reply_to'] as String? ?? '').isNotEmpty) {
      return resolve(row, now, resetAt) != null;
    }
    return (_groupSources[row['conversation_id']] ?? _privateSources).values.any((source) {
      final earlier = source.row;
      return earlier['conversation_id'] == row['conversation_id'] &&
          earlier['accepted_identity'] == row['accepted_identity'] &&
          earlier['accepted_policy'] == row['accepted_policy'] &&
          (earlier['seq'] as int) < (row['seq'] as int) &&
          (earlier['observed_at'] as int) >= resetAt &&
          now - (earlier['received_at'] as int) <= _recentMs;
    });
  }

  /// A wake can consult at most one outer attachment. An explicit reference
  /// is authoritative. Without one, never borrow a bystander's picture.
  QqCollectionTarget? wakePicture(Map<String, Object?> focus, int now, int resetAt) {
    final sources = _groupSources[focus['conversation_id']];
    if (sources == null) return null;
    final meta = QqMessageMaterial.fromRow(focus);
    final seq = focus['seq'] as int;
    final referenced = meta.kind == 'quote' || meta.reference.isNotEmpty ||
        (focus['reply_to'] as String? ?? '').isNotEmpty;
    QqReviewSource? source;
    if (referenced) {
      source = resolve(focus, now, resetAt);
    } else if (meta.imageOrigins.isNotEmpty) {
      source = sources[seq];
    } else {
      final recent = sources.values.where((s) =>
          s.row['sender'] == focus['sender'] && (s.row['seq'] as int) < seq &&
          now - (s.row['received_at'] as int) <= _recentMs &&
          (s.row['observed_at'] as int) >= resetAt).take(2).toList();
      if (recent.length != 1) return null;
      source = recent.single;
    }
    if (source == null || source.row['role'] != 'user' ||
        source.row['accepted_identity'] != focus['accepted_identity'] ||
        source.row['accepted_policy'] != focus['accepted_policy'] ||
        (source.row['observed_at'] as int) < resetAt) return null;
    final item = QqMessageMaterial.fromRow(source.row);
    if (item.partial || item.imageOrigins.length != 1 ||
        item.imageOrigins.single != 'outer' || source.urls.length != 1 ||
        source.urls.single == null) return null;
    return (source:source, ordinal:0);
  }

  // A description of the first picture isn't a request to save it.
  // Do not change the independent ordinal rules for normal vision questions.
  static int? _collectionOrdinal(String text, int count) {
    if (!text.contains('第')) return ordinalFor(text, count);
    final clauses = text.split(RegExp(r'[，,。；;！!]')).where((s) =>
        RegExp(r'存|收藏').hasMatch(s) && s.contains('第')).toList();
    final focus = clauses.length == 1 ? clauses.single : text;
    if (_number.allMatches(focus).length != 1 ||
        '第'.allMatches(focus).length != 1) {
      return null;
    }
    return ordinalFor(focus, count);
  }

  QqCollectionTarget? collectionTarget(Map<String, Object?> focus, String text,
      int now, int resetAt) {
    final sources = _groupSources[focus['conversation_id']] ?? _privateSources;
    final material = QqMessageMaterial.fromRow(focus);
    final seq = focus['seq'] as int;
    bool eligible(QqReviewSource source) {
      final row = source.row;
      return row['conversation_id'] == focus['conversation_id'] &&
          row['accepted_identity'] == focus['accepted_identity'] &&
          row['accepted_policy'] == focus['accepted_policy'] &&
          (row['observed_at'] as int) >= resetAt;
    }
    QqCollectionTarget? select(QqReviewSource? source) {
      if (source == null || !eligible(source)) return null;
      final meta = QqMessageMaterial.fromRow(source.row);
      if (meta.partial) return null;
      final slots = <int>[
        for (int i=0; i<meta.imageOrigins.length; i++)
          if (meta.imageOrigins[i] == 'outer') i,
      ];
      final position = _collectionOrdinal(text, slots.length);
      if (position == null) return null;
      final ordinal = slots[position];
      if (ordinal >= source.urls.length || source.urls[ordinal] == null) return null;
      return (source: source, ordinal: ordinal);
    }
    // A broken or ambiguous reference must never fall through to an interloper.
    if (material.kind == 'quote' || material.reference.isNotEmpty ||
        (focus['reply_to'] as String? ?? '').isNotEmpty) {
      return select(resolve(focus, now, resetAt));
    }
    // A replacement needs its own attachment, quote or explicit ordinal.
    // Never reinterpret a bare “换这张” as the previous picture.
    if (text.startsWith('换') && material.imageOrigins.isEmpty && !text.contains('第')) return null;
    // Pronouns and unverified nicknames cannot identify another member.
    // Ask for a quote instead of reusing the requesting member's last image.
    if (RegExp(r'(?:他|她|它|对方|别人|群友|人家).{0,8}(?:发|传|图|表情|张)').hasMatch(text) ||
        RegExp(r'(?:发|传)的').hasMatch(text) && !RegExp(r'我(?:刚|才|刚刚|刚才)?(?:发|传)的').hasMatch(text)) {
      return null;
    }
    if (material.imageOrigins.isNotEmpty) return select(sources[seq]);
    final recent = sources.values.where((source) =>
        eligible(source) && (source.row['seq'] as int) < seq &&
        now - (source.row['received_at'] as int) <= _recentMs &&
        QqMessageMaterial.fromRow(source.row).imageOrigins.contains('outer')).toList();
    final own = recent.where((source) => source.row['sender'] == focus['sender']).toList();
    if (own.isNotEmpty) return own.length == 1 ? select(own.single) : null;
    if (text.contains('我发') || text.contains('我刚') || text.contains('我的')) return null;
    return recent.length == 1 ? select(recent.single) : null;
  }
  final _observations = <String, String>{};

  static final _picture = RegExp(r'图|截图|动图|画面|照片|表情包|附件');
  static final _detail = RegExp(
    r'写|读|文字|字样|字幕|水印|数字|号码|标题|小字|那行|角落|[上下左右]角|'
    r'[上下左右]边|第[一二三四五六七八\d]+行|颜色|背景|标志|'
    r'按钮|选项|对话框|报错|时间|日期|清[楚晰]|辨认|动作|变化|最后|'
    r'意思|是谁|是什么|是啥|在干[什啥]|[几多]个|多少',
  );
  static final _question = RegExp(
    r'[？?]|什么|啥|几|多少|哪|是谁|是不是|有没有|看得|能否|能不能|帮.*看|念一下|读一下|辨认',
  );
  static final _lookAgain = RegExp(r'重新[看读]|再[看读]一[遍次下眼]|仔细[看读]|放大[看读]|看清[楚晰]');
  static final _number = RegExp(r'第\s*([一二三四五六七八1-8])\s*[张幅]');

  static String questionFor(Map<String, Object?> row, {required bool linked}) {
    final comment = QqMentionTargets.withoutLeadingMentions(
      row['content'] as String,
    ).trim();
    if (!linked && !_picture.hasMatch(comment) && !_number.hasMatch(comment)) return '';
    if (!_lookAgain.hasMatch(comment) &&
        !((_detail.hasMatch(comment) || _number.hasMatch(comment)) && _question.hasMatch(comment)))
      return '';
    return QqMessageMaterial.bound(
      comment.replaceAll(
        RegExp(r'https?://[^\s<>]+', caseSensitive: false),
        '[链接已省略]',
      ),
      360,
    );
  }

  static String followupQuestion(Map<String, Object?> row) => questionFor(
    row,
    linked:
        QqMessageMaterial.fromRow(row).kind == 'quote' ||
        (row['reply_to'] as String? ?? '').isNotEmpty,
  );

  static int? ordinalFor(String question, int count) {
    final match = _number.firstMatch(question);
    if (match == null) return count == 1 ? 0 : null;
    final digit = match.group(1)!;
    final ordinal =
        (int.tryParse(digit) ?? ('一二三四五六七八'.indexOf(digit) + 1)) - 1;
    return ordinal >= 0 && ordinal < count ? ordinal : null;
  }

  /// Decide which originals fit *before* charging any slots. The caller
  /// still consumes them in archive order, with the original row/ordinal
  /// for ownership, sticker collection and echoes. No URL enters this plan.
  Map<(int, int), String> selectBatch(
      List<Map<String, Object?>> rows,
      Map<int, List<int>> available,
      int now, int resetAt, {
      (int, int)? followup,
      String question = '',
      QqCollectionTarget? collection,
    }) {
    const limit = 4;
    final candidates = <(int, int)>{
      for (final row in rows)
        for (final ordinal in available[row['seq']] ?? const <int>[])
          (row['seq'] as int, ordinal),
    };
    final selected = <(int, int), String>{};
    if (candidates.isEmpty) return selected;
    // A separate reread of a previous batch also costs one slot.
    final slots = followup != null && !candidates.contains(followup) ? limit - 1 : limit;
    void reserve((int, int) key, String focus) {
      if (candidates.contains(key) && selected.length < slots) {
        selected.putIfAbsent(key, () => focus);
      }
    }
    if (followup != null) reserve(followup, question);
    final mentioned = <(int, int)>[];
    final directed = <(int, int), String>{};
    for (final row in rows.reversed) {
      final seq = row['seq'] as int;
      final material = QqMessageMaterial.fromRow(row);
      final attached = material.imageOrigins.length;
      final inline = attached > 0;
      final prompt = inline ? questionFor(row, linked: true) : followupQuestion(row);
      final quote = material.kind == 'quote' || (row['reply_to'] as String? ?? '').isNotEmpty;
      if (!inline && !quote && prompt.isEmpty) continue;
      final source = inline ? null : resolve(row, now, resetAt);
      if (!inline && source == null) continue;
      final sourceSeq = inline ? seq : source!.row['seq'] as int;
      final count = inline ? attached : source!.urls.length;
      final comment = row['content'] as String;
      final index = ordinalFor(comment, count);
      if (index == null) {
        if (!_number.hasMatch(comment) && (row['mentioned'] == 1 || prompt.isNotEmpty || quote)) {
          for (final ordinal in available[sourceSeq] ?? const <int>[]) {
            mentioned.add((sourceSeq, ordinal));
          }
        }
        continue;
      }
      final key = (sourceSeq, index);
      if (row['mentioned'] == 1 && (prompt.isNotEmpty || _number.hasMatch(comment))) {
        reserve(key, prompt);
      } else if (prompt.isNotEmpty || quote || _number.hasMatch(comment)) {
        directed.putIfAbsent(key, () => prompt);
      } else if (row['mentioned'] == 1) {
        mentioned.add(key);
      }
    }
    if (collection != null) {
      final key = (collection.source.row['seq'] as int, collection.ordinal);
      reserve(key, directed[key] ?? '');
    }
    directed.forEach(reserve);
    for (final key in mentioned) { reserve(key, ''); }
    for (final key in candidates) { reserve(key, ''); }
    return selected;
  }

  void remember(Map<String, Object?> row, List<String> urls, int now, {required bool group}) {
    if (urls.isEmpty) return;
    final seq = row['seq'] as int;
    final QqReviewSource source = (row: row, urls: List<String?>.of(urls));
    if (!group) {
      prune(now);
      if (now - (row['received_at'] as int) >= _privateLifetime.inMilliseconds) return;
      if (!_privateSources.containsKey(seq) && _privateSources.length >= 32) {
        _privateSources.remove(_privateSources.keys.first);
      }
      _privateSources[seq] = source;
      return;
    }

    final cid = row['conversation_id'] as String;
    final sources = _groupSources.putIfAbsent(cid, () => SplayTreeMap<int, QqReviewSource>());
    if (sources.containsKey(seq)) return;
    sources[seq] = source;
    var remaining = _groupImageLimit;
    // Archive sequence and original attachment order determine recency, even
    // if two incoming messages finish processing in a different order.
    for (final key in sources.keys.toList().reversed) {
      if (remaining == 0) {
        sources.remove(key);
        continue;
      }
      final slots = sources[key]!.urls;
      for (var i=slots.length-1; i>=0; i--) {
        if (slots[i] == null) continue;
        if (remaining > 0) {
          remaining--;
        } else {
          slots[i] = null; // Preserve the original ordinal for a quoted album.
        }
      }
    }
  }

  void prune(int now) => _privateSources.removeWhere(
    (_, source) => now - (source.row['received_at'] as int) >= _privateLifetime.inMilliseconds,
  );

  QqReviewSource? resolve(Map<String, Object?> focus, int now, int resetAt) {
    prune(now);
    final material = QqMessageMaterial.fromRow(focus);
    final reply = focus['reply_to'] as String? ?? '';
    final reference = material.reference;
    final quoted =
        material.kind == 'quote' || reply.isNotEmpty || reference.isNotEmpty;
    final sources = _groupSources[focus['conversation_id']] ?? _privateSources;
    final candidates = sources.values
        .where((source) {
          final row = source.row;
          if (row['conversation_id'] != focus['conversation_id'] ||
              row['accepted_identity'] != focus['accepted_identity'] ||
              row['accepted_policy'] != focus['accepted_policy'] ||
              (row['seq'] as int) >= (focus['seq'] as int) ||
              (row['observed_at'] as int) < resetAt)
            return false;
          if (quoted) {
            if (reply.isEmpty && reference.isEmpty) return false;
            return (reply.isEmpty || row['platform_id'] == reply) &&
                (reference.isEmpty ||
                    QqMessageMaterial.fromRow(row).index == reference);
          }
          return now - (row['received_at'] as int) <= _recentMs;
        })
        .take(2)
        .toList();
    return candidates.length == 1 ? candidates.single : null;
  }

  String? cached(String key) => _observations[key];

  void record(String key, String text) {
    if (!_observations.containsKey(key) && _observations.length >= 16) {
      _observations.remove(_observations.keys.first);
    }
    // Cache complete typed observations, never a prefix of JSON.
    if (text.length <= QqVisionObservationData.maxStored) {
      _observations[key] = text;
    }
  }

  /// A reread is a bounded display, not the cache format. Preserve the
  /// uncertainty and make any excerpt explicit even if the model read it all.
  static String reviewInput(String stored, String question, {int limit = 1600}) {
    assert(limit >= 1000);
    final full = QqVisionObservationData.display(stored);
    if (full.length <= limit) return full;
    final fields = QqVisionObservationData.decode(stored);
    if (fields == null) return VisionExcerpt.bounded(full, limit: limit, focus: question);
    String field(String key, int length) =>
        QqMessageMaterial.excerpt(fields[key] is String ? fields[key] as String : '', length);
    final prefix = [
      field('frames', 80), field('summary', limit ~/ 10), field('key_text', limit ~/ 10),
      if (field('uncertainty', 310).isNotEmpty) '不确定处：${field('uncertainty', 310)}',
      if (fields['text_complete'] != true || fields['bounded'] == true) '部分内容未确认完整，请以原图为准',
      '本轮仅展示节选。图中文字：',
    ].where((s) => s.isNotEmpty).join('\n');
    final text = field('visible_text', QqVisionObservationData.maxStored);
    final room = limit - prefix.length - 1;
    if (text.length <= room) return '$prefix\n$text';
    // The shared projection keeps the opening, a quoted phrase or middle
    // and the actual ending. Preserve an explicitly requested line as well.
    final line = int.tryParse(RegExp(r'第\s*(\d{1,4})\s*行').firstMatch(question)?[1] ?? '');
    final lines = line == null ? const <String>[] : text.split('\n');
    final focus = line != null && line > 0 && line <= lines.length
        ? '提问相关行：${QqMessageMaterial.excerpt(lines[line-1], limit ~/ 8)}\n' : '';
    return '$prefix\n$focus${VisionExcerpt.bounded(text, limit: room-focus.length, focus: question)}';
  }

  void clear() {
    _privateSources.clear();
    _groupSources.clear();
    _observations.clear();
  }
}
