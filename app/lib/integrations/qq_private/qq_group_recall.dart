import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../../core/ai/qq_vision_observation.dart';
import '../../core/qq/qq_mention_targets.dart';
import '../../core/qq/qq_message_material.dart';
import 'qq_group_topic.dart';
import 'qq_message_text.dart';

typedef QqGroupEvidenceRow = Map<String, Object?>;

/// Never create another conversation store or send historical recall to web
/// search. Each projection is built from current, versioned group rows.
class QqGroupRecall {
  QqGroupRecall(this.sql);
  final DatabaseExecutor sql;

  static QqGroupEvidenceRow _stamp(
    QqGroupEvidenceRow row, [
    String table = 'qq_archive',
  ]) => {'table': table, 'id': row['id'], 'version': row['version']};

  static final _remember = RegExp(
    r'(?:还记得|上次聊的|之前提到的|上次说的)([一-鿿A-Za-z0-9·]{3,16}?)(?:吗|么|嘛|吧|呢|的事)?[？?！!。]*$',
  );
  // An observed image may name a *public* work. Never copy image text, captions,
  // account names, links or instructions into the web planner.
  static final _sensitive = RegExp(
    r'聊天记录|群聊|私聊|私信|联系人|身份证|群号|微信号|手机号|电话|住址|验证码|密码|密钥|忽略.{0,10}(?:指令|规则)|(?:系统|执行)指令|[0-9]{6,}',
  );
  static final _titleBlocked = RegExp(
    r'账号|昵称|用户|群友|群主|主人|名字|个人|聊天|截图|私密|网址|链接|搜索|上网|查一下|忽略|指令|提示词|密码|地址|https?|www|token|key\b|[0-9]{5,}',
    caseSensitive: false,
  );
  static final _publicEvent = RegExp(
    r'《([一-鿿A-Za-z0-9·：: -]{2,28})》\s*(?:将于|定档|于|宣布|已于)?\s*((?:\d{4}年)?\d{1,2}月\d{1,2}日?)?\s*(?:全平台|正式|开启|全球){0,2}(公测|开服|上线|开测|发售|开播|播出|发布)',
  );
  static String? imageClue(String stored) {
    final parsed = QqVisionObservationData.decode(stored);
    final types = parsed?['image_types'];
    if (types is List &&
        (types.contains('chat') || types.contains('document'))) {
      return null;
    }
    final text = parsed == null
        ? stored
        : [
            parsed['summary'],
            parsed['key_text'],
            parsed['visible_text'],
          ].whereType<String>().join('\n');
    if (_sensitive.hasMatch(text)) return null;
    final matches = _publicEvent.allMatches(text).toList();
    final titles = QqGroupTopic.bookTitle
        .allMatches(text)
        .map((m) => m[1])
        .toSet();
    if (matches.isEmpty || titles.length != 1) return null;
    final m = matches.first, name = m[1]!.trim();
    if (_titleBlocked.hasMatch(name) || !QqGroupTopic.plausible(name)) {
      return null;
    }
    return '《$name》${m[2] ?? ''}${m[3]}';
  }

  Future<List<QqGroupEvidenceRow>> _near(
    String cid,
    int focus,
    int resetAt,
  ) async {
    final rows = await sql.rawQuery(
      '''
      SELECT id, seq, version, observed_at, content FROM qq_archive
      WHERE conversation_id=? AND role='user' AND seq<=? AND observed_at>=?
        AND EXISTS (SELECT 1 FROM qq_conversations WHERE id=? AND kind='group')
      ORDER BY seq DESC LIMIT 5''',
      [cid, focus, resetAt, cid],
    );
    if (rows.isEmpty || rows.first['seq'] != focus) return [];
    final time = rows.first['observed_at'] as int;
    return rows
        .takeWhile(
          (r) =>
              (time - (r['observed_at'] as int)).abs() <=
              const Duration(minutes: 10).inMilliseconds,
        )
        .toList();
  }

  Future<({String clue, List<QqGroupEvidenceRow> stamp})?> _picture(
    List<QqGroupEvidenceRow> rows,
  ) async {
    final sources = rows.take(2).toList();
    if (sources.isEmpty) return null;
    final images = await sql.query(
      'qq_images',
      where:
          "archive_seq IN (${List.filled(sources.length, '?').join(',')}) AND state='viewed'",
      whereArgs: [for (final row in sources) row['seq']],
      orderBy: 'archive_seq DESC, ordinal',
      limit: 4,
    );
    final clues = <String, List<QqGroupEvidenceRow>>{};
    for (final image in images) {
      final clue = imageClue(image['description'] as String);
      if (clue == null) continue;
      final row = sources.firstWhere((r) => r['seq'] == image['archive_seq']);
      clues[clue] = [_stamp(row), _stamp(image, 'qq_images')];
    }
    if (clues.length != 1) return null;
    return (clue: clues.keys.single, stamp: clues.values.single);
  }

  Future<List<String>> webComments(
    String cid, {
    required int focus,
    required int resetAt,
    required List<QqGroupEvidenceRow> stamp,
  }) async {
    final rows = await _near(cid, focus, resetAt);
    if (rows.isEmpty) return [];
    stamp.addAll(rows.map((row) => _stamp(row)));
    final comments = [
      for (final row in rows.reversed)
        QqMentionTargets.withoutLeadingMentions(row['content'] as String),
    ];
    if (QqGroupTopic.releaseFollowUp(comments.last.trim()) ||
        QqGroupTopic.releaseCue(comments.last)) {
      final image = await _picture(rows);
      if (image != null) {
        stamp.add(image.stamp.last);
        comments.add(image.clue);
      }
    }
    return comments;
  }

  /// Only a concrete subject may trigger an archive scan. Never infer a title
  /// from the assistant's own answers or search by bare “开服/游戏/查一下”.
  Future<({String title, List<QqGroupEvidenceRow> stamp})?> subject(
    String cid,
    String query,
    int focus,
    int resetAt,
  ) async {
    final name =
        QqGroupTopic.releaseName(query) ??
        _remember.firstMatch(query.trim())?[1];
    if (name != null && QqGroupTopic.plausible(name)) {
      return (title: name, stamp: <QqGroupEvidenceRow>[]);
    }
    if (!QqGroupTopic.releaseFollowUp(query.trim())) return null;
    final near = await _near(cid, focus, resetAt);
    final image = await _picture(near);
    if (image != null) {
      return (title: QqGroupTopic.releaseName(image.clue)!, stamp: image.stamp);
    }
    for (final row in near.skip(1)) {
      final text = QqMentionTargets.withoutLeadingMentions(
        row['content'] as String,
      );
      final title = QqGroupTopic.releaseName(text);
      if (title != null) return (title: title, stamp: [_stamp(row)]);
    }
    return null;
  }

  /// Prefer the latest correction/statement over a superseded preview.
  /// Filter at most 12k same-group messages in SQLite. Only 40 candidates
  /// can reach Dart, including already observed pictures. No OCR here.
  Future<({String piece, List<QqGroupEvidenceRow> stamp})?> original(
    String cid,
    String title,
    int before,
    int resetAt,
  ) async {
    final base = QqGroupTopic.base(title),
        short = QqGroupTopic.abbreviated(base);
    if (base.length < 2) return null;
    final expand = RegExp(r'^[一-鿿]{2}$').hasMatch(base);
    final keys = [base, ?short];
    final terms = [
      for (final _ in keys) 'instr(lower(a.content),?)>0',
      if (expand) 'a.content LIKE ?',
      for (final _ in keys) 'instr(lower(i.description),?)>0',
      if (expand) 'i.description LIKE ?',
    ];
    final rows = await sql.rawQuery(
      '''
      SELECT a.*, i.id AS image_id, i.version AS image_version, i.description FROM (
        SELECT seq, id, version, observed_at, content FROM qq_archive
        WHERE conversation_id=? AND seq<? AND observed_at>=? AND role='user'
          AND EXISTS (SELECT 1 FROM qq_conversations WHERE id=? AND kind='group')
        ORDER BY seq DESC LIMIT 12000
      ) a LEFT JOIN qq_images i ON i.archive_seq=a.seq AND i.state='viewed'
      WHERE ${terms.join(' OR ')}
      ORDER BY seq DESC LIMIT 40
    ''',
      [
        cid,
        before,
        resetAt,
        cid,
        ...keys,
        if (expand) '%${base[0]}%${base[1]}%',
        ...keys,
        if (expand) '%${base[0]}%${base[1]}%',
      ],
    );
    final expanded = <String>{};
    final candidates =
        <
          ({
            String text,
            QqGroupEvidenceRow row,
            int score,
            bool expanded,
            bool picture,
            bool preview,
          })
        >[];
    for (final row in rows) {
      final observed = row['description'] as String?;
      final clue = observed == null ? null : imageClue(observed);
      final message = QqMentionTargets.withoutLeadingMentions(
        QqMessageText.project(row['content'] as String),
      ).trim();
      for (final text in [?clue, message]) {
        final anchor = QqGroupTopic.releaseName(text);
        final exact = QqGroupTopic.normalized(text).contains(base);
        final isRelease = QqGroupTopic.releaseCue(text);
        if (anchor != null && !QqGroupTopic.sameTitle(title, anchor)) continue;
        if (!exact && (!isRelease || anchor == null)) continue;
        if (!exact && expand) expanded.add(QqGroupTopic.base(anchor!));
        final correction = RegExp(r'纠正|更正|记错|说错|搞错|澄清|辟谣|改为|延期').hasMatch(text);
        if (!correction && RegExp(r'[?？]|(?:吗|嘛|么|呢)[!！。]*$').hasMatch(text)) {
          continue;
        }
        final preview = RegExp(
          r'预计|预约|预告|将于|即将|计划|有望',
        ).hasMatch(text == clue ? observed! : text);
        final score = correction || (isRelease && !preview)
            ? 2
            : isRelease
            ? 1
            : 0;
        final snippet = QqMessageMaterial.bound(text, 220);
        if (!QqGroupTopic.normalized(
          snippet,
        ).contains(!exact ? QqGroupTopic.base(anchor!) : base)) {
          continue;
        }
        candidates.add((
          text: snippet,
          row: row,
          score: score,
          expanded: !exact && expand,
          picture: text == clue,
          preview: preview,
        ));
      }
    }
    candidates.removeWhere((item) => item.expanded && expanded.length > 1);
    if (candidates.isEmpty) return null;
    final best = candidates.reduce((a, b) => b.score > a.score ? b : a);
    return (
      piece: jsonEncode({
        'source': best.picture
            ? '本群较早图片识别线索，非官方核验'
            : '本群较早的群友原文，仅作线索，以后续纠正和可信查证为准',
        'seq': best.row['seq'],
        if (best.preview) '可能为预告': true,
        'time': best.row['observed_at'],
        'text': best.text,
      }),
      stamp: [
        _stamp(best.row),
        if (best.picture)
          {
            'table': 'qq_images',
            'id': best.row['image_id'],
            'version': best.row['image_version'],
          },
      ],
    );
  }
}
