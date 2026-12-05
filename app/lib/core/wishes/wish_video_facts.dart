import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../../features/video/video_records.dart';
import 'companion_wish.dart';

/// 只取最近成片的索引。分钟笔记、播放位置、旧提醒都不能证明她只读了一半，
/// 更不能用她读完一 P 来证明用户看完、其他 P 也看完或愿望已经完成。
class WishVideoFacts {
  const WishVideoFacts(this.rows);
  final List<Map<String, dynamic>> rows;
  static const rule =
      '视频索引是她已经读完的单条或单 P。不能据此推断用户进度、别的分 P，'
      '也不能把局部回忆、旧愿望和旧发言当作中断。对不明进度不要编造续看。';
  static final _unfinished = RegExp(
    r'看了半截|只看了?一半|看到一半.{0,10}(?:停|没|断)|后半(?:段|截|部分).{0,8}(?:没|未|看完|放完)|剩下的?.{0,6}(?:看完|放完)|还没看完',
  );
  static bool unfinished(String s) =>
      _unfinished.hasMatch(s) &&
      !RegExp(r'你(?:还没看完|只看了?一半|看了半截)|重看|再看一遍|回看').hasMatch(s);

  static Future<WishVideoFacts> load(DatabaseExecutor sql) async {
    final result = <Map<String, dynamic>>[];
    final data = await sql.rawQuery(
      "SELECT key,value FROM settings WHERE key GLOB ? AND value != 'null' ORDER BY rowid DESC LIMIT 16",
      ['${VideoRecords.headers}*'],
    );
    for (final r in data) {
      try {
        final h = jsonDecode(r['value'] as String) as Map;
        if (h['id'] is! String ||
            r['key'] != '${VideoRecords.headers}${h['id']}' ||
            h['read_at'] is! int ||
            h['title'] is! String ||
            h['count'] is! int ||
            (h['count'] as int) <= 0)
          continue;
        result.add({
          for (final k in [
            'id',
            'read_at',
            'title',
            'number',
            'bv',
            'cid',
            'part',
          ])
            if (h[k] != null) k: h[k],
        });
      } on FormatException {
        continue;
      } on TypeError {
        continue;
      }
    }
    return WishVideoFacts(result);
  }

  // 无 ID 的旧条目仅认同日前后完整标题、BV 或明确引号中的唯一标题片段。
  // 遇到多条、相同标题不同分 P 或没有对象线索，绝不猜“最近那条”。
  Map<String, dynamic>? match(String text, DateTime near, {String id = ''}) {
    final pages = RegExp(
      r'(?:[pP]\s*(\d+)|第\s*(\d+)\s*[pP集段])',
    ).allMatches(text).map((m) => int.tryParse(m[1] ?? m[2]!)).toSet();
    if (pages.length > 1) return null;
    final marked = RegExp(
      r'[「《“]([^」》”]{3,100})[」》”]',
    ).allMatches(text).map((m) => m[1]!).toList();
    final bvs = RegExp(
      r'BV[a-zA-Z0-9]{10}',
    ).allMatches(text).map((m) => m[0]).toSet();
    final found = rows.where((h) {
      if (pages.isNotEmpty && !pages.contains(h['number'])) return false;
      if (bvs.isNotEmpty && (bvs.length != 1 || !bvs.contains(h['bv'])))
        return false;
      if (id.isNotEmpty) return h['id'] == id;
      if (((h['read_at'] as int) - near.millisecondsSinceEpoch).abs() >
          86400000)
        return false;
      final title = h['title'] as String;
      return bvs.isNotEmpty ||
          title.length >= 3 &&
              (text.contains(title) ||
                  (text.contains('视频') && marked.any(title.contains)));
    }).toList();
    if (found.length != 1) return null;
    final h = found.single;
    if (id.isEmpty && pages.isEmpty && (h['number'] ?? 1) != 1) return null;
    return h;
  }

  bool contradicts(
    String claim,
    DateTime at, {
    String id = '',
    String context = '',
  }) => unfinished(claim) && match('$claim $context', at, id: id) != null;

  /// 老愿望只剥掉已证伪的续看前提。后面的分享仍保留，原笔记和真实约定继续复核。
  /// 无法安全拆分时保持原文，用读取事实阻止错误提醒。
  CompanionWish repair(CompanionWish w) {
    if (!w.active ||
        w.manualHold ||
        w.route != 'user' ||
        w.completionKind != 'user_text' ||
        !unfinished(w.goal) ||
        !w.goal.contains('视频'))
      return w;
    final h = match('${w.goal} ${w.reason}', w.createdAt, id: w.videoId);
    if (h == null) return w;
    final split = RegExp(r'(?:看完|放完)[，, ]*(?:然后|之后|再)(.+)').firstMatch(w.goal);
    if (split == null) return w;
    final rest = split[1]!.trim();
    if (rest.length < 5 || unfinished(rest)) return w;
    final title = h['title'] as String;
    final label = title.length <= 48 ? title : '${title.substring(0, 47)}…';
    final part = h['number'] == null ? '' : ' P${h['number']}';
    final invitation = rest.replaceFirst(RegExp(r'^(?:我们)?(?:各自|分别|互相)'), '');
    return CompanionWish.fromJson({
      ...w.toJson(),
      'video_id': h['id'],
      'previous_criterion': w.criterion,
      'goal': '想听你聊聊《$label》$part，$invitation',
      'reason': '这条视频我已经读完了，还想听听你的想法。',
      'criterion': '$invitation 如双方明确约好互换，按原约定核对。',
      'next_step': '',
      'progress': '视频已读完。分享是否实现仍按实际对话核对。',
    });
  }
}
