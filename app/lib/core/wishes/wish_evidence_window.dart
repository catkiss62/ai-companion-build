import 'package:sqflite/sqflite.dart';
import 'companion_wish.dart';

/// Retrieval only: these hints never decide a wish's state. Keep actual nearby
/// dialogue so a reference like "that wish" has a subject. Model + evidence
/// validation still decide whether this is a considered change of intention.
class WishEvidenceWindow {
  static List<String> searchTerms(CompanionWish w) {
    final words = <String>{};
    for (final match in RegExp(r'[\u3400-\u9fff]+|[a-zA-Z0-9]{2,}').allMatches('${w.goal} ${w.criterion}')) {
      final word = match[0]!;
      if (word.length < 2) continue;
      if (RegExp(r'^[a-zA-Z0-9]').hasMatch(word)) { words.add(word); continue; }
      for (var i = 0; i + 2 <= word.length; i++) {
        words.add(word.substring(i, i + 2));
      }
    }
    return words.take(48).toList();
  }

  /// SQLite versions bundled with older Android releases lack tuple comparisons.
  /// Keep the time bound indexable while resolving same-millisecond ties by sequence and id.
  static Future<List<Map<String,Object?>>> neighbors(DatabaseExecutor txn, {
    required String id, required int at, required int sequence,
    required bool forward, required int limit, DateTime? after, DateTime? through,
  }) {
    final sign = forward ? '>' : '<';
    final order = forward ? 'ASC' : 'DESC';
    return txn.rawQuery(
      "SELECT id,role FROM messages WHERE role IN ('user','assistant') "
      'AND created_at $sign= ? AND (created_at $sign ? OR source_ingest_seq $sign ? '
      'OR (source_ingest_seq = ? AND id $sign ?)) '
      "${after == null ? '' : 'AND created_at > ? '}"
      "${through == null ? '' : 'AND created_at <= ? '}"
      'ORDER BY created_at $order,source_ingest_seq $order,id $order LIMIT ?',
      [at, at, sequence, sequence, id, if (after != null) after.millisecondsSinceEpoch,
        if (through != null) through.millisecondsSinceEpoch, limit],
    );
  }

  /// Fetch candidate message IDs. The caller rehydrates their provenance and
  /// rechecks revisions before committing a decision.
  static Future<Map<String,Set<String>>> photoWishMessages(DatabaseExecutor txn,
      List<CompanionWish> wishes, DateTime now, {Set<String>? negotiationIds}) async {
    final byWish = <String,Set<String>>{};
    final pending = wishes.where((w) => w.route == 'user' &&
        !w.manualHold && !w.legacy &&
        (w.active || w.state == 'expired' || w.state == 'paused')).toList()
      ..sort((a, b) {
        if (a.active != b.active) return a.active ? -1 : 1;
        return b.updatedAt.compareTo(a.updatedAt);
      });
    for (final w in pending) {
      final end = w.deadline != null && w.deadline!.isBefore(now) ? w.deadline! : now;
      if (!end.isAfter(w.createdAt)) continue;
      final ids = byWish[w.id] = <String>{};
      negotiationIds?.addAll(w.notes
          .where((n) => const {'agreement','proposal','correction'}.contains(n.kind))
          .expand((n) => n.ids).where((id) => id.startsWith('chat:')).map((id) => id.substring(5)));
      final rankedSearch = byWish.length <= 8;
      for (final id in [...w.notes.expand((n) => n.ids), if (rankedSearch) ...w.sourceIds]) {
        if (id.startsWith('chat:')) ids.add(id.substring(5));
        if (id.startsWith('photo:') && id.lastIndexOf(':') > 5) {
          ids.add(id.substring(6, id.lastIndexOf(':')));
        }
      }
      if (!rankedSearch) continue;
      final terms = searchTerms(w);
      String score(String column) => ['0', for (final _ in terms) '(instr($column, ?) > 0)'].join(' + ');
      final photoRows = !{'user_photo','user_visual'}.contains(w.completionKind) ? <Map<String,Object?>>[] : await txn.rawQuery('''
        SELECT m.id, MAX(${score("coalesce(a.vision_summary,'') || ' ' || m.content")}) AS relevance
        FROM message_attachments a JOIN messages m ON m.id = a.message_id
        WHERE m.role = 'user' AND m.created_at <= ? AND a.kind = 'image'
        AND a.vision_status = 'completed' AND a.source NOT GLOB 'user_sticker:*'
        AND a.source NOT GLOB 'assistant_*' AND a.source NOT GLOB 'mcp/*'
        GROUP BY m.id ORDER BY relevance DESC, abs(m.created_at - ?) ASC, m.id LIMIT 6
      ''', [...terms, end.millisecondsSinceEpoch, w.createdAt.millisecondsSinceEpoch]);
      final textRows = await txn.rawQuery('''
        SELECT id, (${score('content')}) +
          (instr(content,'愿望') > 0) * 3 +
          ((instr(content,'那张') > 0 OR instr(content,'之前') > 0 OR instr(content,'上次') > 0)
           AND (instr(content,'就是') > 0 OR instr(content,'已经') > 0 OR instr(content,'完整') > 0)) * 4 AS relevance
        FROM messages WHERE role = 'user' AND created_at > ? AND created_at <= ?
        AND length(trim(content)) > 0 ORDER BY relevance DESC, created_at DESC, id LIMIT 6
      ''', [...terms, w.createdAt.millisecondsSinceEpoch, end.millisecondsSinceEpoch]);
      // Keep the negotiation and its immediate answer together, even after
      // intervening chat pushes both turns out of the shared recent window.
      final proposals = await txn.rawQuery('''
        SELECT id, created_at, (${score('content')}) AS relevance FROM messages
        WHERE role='user' AND created_at > ? AND created_at <= ?
          AND (instr(content,'可以吗') OR instr(content,'行吗') OR instr(content,'换')
               OR instr(content,'代替') OR instr(content,'不过') OR instr(content,'但是'))
        ORDER BY relevance DESC, created_at DESC, id LIMIT 3
      ''', [...terms, w.createdAt.millisecondsSinceEpoch, end.millisecondsSinceEpoch]);
      final answers = await txn.rawQuery('''
        SELECT id, created_at, source_ingest_seq FROM messages
        WHERE role='assistant' AND created_at > ? AND created_at <= ?
          AND (instr(content,'也行') OR instr(content,'算过关') OR instr(content,'给你算')
            OR instr(content,'一言为定') OR instr(content,'就这么') OR instr(content,'交卷')
            OR instr(content,'改成') OR instr(content,'不算') OR instr(content,'还是按原'))
        ORDER BY (${score('content')}) DESC, created_at DESC, id LIMIT 4
      ''', [w.createdAt.millisecondsSinceEpoch,end.millisecondsSinceEpoch,...terms]);
      final seeds = <String>{...ids, for (final row in [...proposals,...answers,...textRows]) row['id'] as String};
      for (final id in seeds) {
        final rows = await txn.query('messages',columns:['role','created_at','source_ingest_seq'],
            where:'id = ? AND created_at > ? AND created_at <= ?',whereArgs:[id,w.createdAt.millisecondsSinceEpoch,end.millisecondsSinceEpoch],limit:1);
        if (rows.isEmpty) continue;
        final row = rows.single;
        final forward = row['role'] == 'user';
        final at = row['created_at'] as int, sequence = row['source_ingest_seq'] as int;
        final adjacent = await neighbors(txn, id:id, at:at, sequence:sequence,
          forward:forward, limit:5, after:w.createdAt, through:end);
        // A user can accept the companion's preceding offer too. Load the
        // opposite neighbour for an older pinned turn outside recent chat.
        final other = await neighbors(txn, id:id, at:at, sequence:sequence,
          forward:!forward, limit:1, after:w.createdAt, through:end);
        if (other.isNotEmpty && other.single['role'] != row['role']) {
          final otherId = other.single['id'] as String;
          ids.add(otherId);
          negotiationIds?.add(otherId);
        }
        ids.add(id);
        negotiationIds?.add(id);
        for (final neighbor in adjacent) {
          if (!forward && neighbor['role'] != 'user') break;
          ids.add(neighbor['id'] as String);
          negotiationIds?.add(neighbor['id'] as String);
          if (forward && neighbor['role'] == 'assistant') break;
        }
      }
      ids.addAll([...photoRows, ...textRows].map((r) => r['id'] as String));
    }
    return byWish;
  }

  static List<WishEvidence> select(List<WishEvidence> all, List<CompanionWish> wishes) {
    final chat = all.where((e) => e.kind == 'user_text' || e.kind == 'assistant_text').toList()
      ..sort((a, b) => a.at.compareTo(b.at));
    final selected = <String, WishEvidence>{};
    for (final kind in ['user_text', 'assistant_text']) {
      for (final e in chat.reversed.where((e) => e.kind == kind).take(16)) {
        selected[e.id] = e;
      }
    }
    final pending = wishes.where((w) => !w.legacy && !w.manualHold &&
        (w.active || w.state == 'paused' || w.state == 'expired')).toList();
    final ranked = <({int index, int score})>[];
    for (var i = 0; i < chat.length; i++) {
      final e = chat[i];
      if (!pending.any((w) => w.acceptsIntentionAt(e.at))) continue;
      var overlap = 0;
      for (final w in pending.where((w) => w.acceptsIntentionAt(e.at))) {
        final target = '${w.goal} ${w.criterion}';
        for (var j = 0; j + 3 <= target.length; j++) {
          final part = target.substring(j, j + 3);
          if (!RegExp(r'\s').hasMatch(part) && e.text.contains(part)) overlap++;
        }
      }
      final mentionsWish = e.text.contains('愿望');
      final disposition = RegExp(r'放下|不再|暂时|不想|想通|满足|结案|不执着|不执著').hasMatch(e.text);
      // A nearby user message can identify a wish referred to elliptically.
      final previous = i > 0 ? chat[i - 1].text : '';
      final contextual = pending.any((w) {
        for (var j = 0; j + 3 <= w.goal.length; j++) {
          if (previous.contains(w.goal.substring(j, j + 3))) return true;
        }
        return false;
      });
      if (overlap > 0 || mentionsWish || (contextual && disposition)) {
        ranked.add((index: i, score: (disposition ? 100 : 0) + (mentionsWish ? 20 : 0) + overlap.clamp(0, 10).toInt()));
      }
    }
    ranked.sort((a, b) {
      final score = b.score.compareTo(a.score);
      return score != 0 ? score : b.index.compareTo(a.index);
    });
    for (final entry in ranked.take(4)) {
      for (final i in [entry.index - 1, entry.index, entry.index + 1]) {
        if (i >= 0 && i < chat.length) selected[chat[i].id] = chat[i];
      }
    }
    return selected.values.toList()..sort((a, b) => a.id.compareTo(b.id));
  }
}
