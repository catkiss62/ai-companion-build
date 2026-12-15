import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../database/brain_work_fence.dart';
import 'creative_autonomy_policy.dart';
import 'creative_contract.dart';

/// No delivery receipt is synthesized when a finished work becomes visible.
/// Time in the queue always runs from completion, never a retry or restore.
abstract final class CreativeRelease {
  static const ordinaryDayKey = 'creative_last_normal_share_day_v1';
  static const maxWait = Duration(hours: 72);
  static const quiet = Duration(minutes: 10);
  static String day(DateTime at) =>
      at.toLocal().toIso8601String().substring(0, 10);

  static String target(Map w) {
    final value = w['target_day'];
    if (value is! String || value.length != 10) return '';
    final stamp = DateTime.tryParse(value);
    return stamp != null && day(stamp) == value ? value : '';
  }

  static int finished(Map w) {
    final stamp = w['completed_at'] is num ? w['completed_at'] : w['updated'];
    return stamp is num ? stamp.toInt() : 0;
  }

  static int _elapsed(Map w, DateTime at) =>
      at.millisecondsSinceEpoch - finished(w);

  static bool privateReady(Map w) =>
      CreativeAutonomyPolicy.autonomous(w) &&
      w['visibility'] == 'private' &&
      w['preempt'] != 'self_retired' &&
      w['status'] == 'ready' &&
      w['current'] is String &&
      (w['current'] as String).isNotEmpty &&
      (w['completion_message_id'] ?? '') == '' &&
      w['shared_at'] == null;

  static bool expired(Map w, DateTime at) {
    final date = target(w);
    if (date.isNotEmpty) return date.compareTo(day(at)) < 0;
    return finished(w) > 0 && _elapsed(w, at) >= maxWait.inMilliseconds;
  }

  static double score(Map w, DateTime at) {
    if (target(w).isNotEmpty) return .86;
    final age = _elapsed(w, at);
    if (age >= const Duration(hours: 48).inMilliseconds) return .76;
    if (age >= const Duration(hours: 24).inMilliseconds) return .66;
    return .56;
  }

  static bool dueTonight(Map w, DateTime at) =>
      at.toLocal().hour >= 22 && target(w) == day(at) && privateReady(w);

  static bool eligible(Map w, DateTime at) =>
      privateReady(w) &&
      !expired(w, at) &&
      (target(w).isEmpty || target(w) == day(at) && at.toLocal().hour < 22) &&
      (w['share_after'] is! num ||
          (w['share_after'] as num) <= at.millisecondsSinceEpoch);

  static List<Map<String, dynamic>> candidates(
    Iterable<Map<String, dynamic>> works,
    DateTime at, {
    required bool ordinarySent,
  }) {
    final rows =
        works
            .where(
              (w) => eligible(w, at) && (!ordinarySent || target(w).isNotEmpty),
            )
            .toList()
          ..sort((a, b) {
            final byScore = score(b, at).compareTo(score(a, at));
            return byScore != 0 ? byScore : finished(a).compareTo(finished(b));
          });
    return rows.take(2).toList();
  }

  static Future<bool> sentToday(DatabaseExecutor sql, DateTime now) async =>
      await BrainWorkFence.value(sql, ordinaryDayKey) == day(now);

  static Future<bool> quietForGift(DatabaseExecutor sql, DateTime at) async {
    final busy = await sql.rawQuery(
      "SELECT 1 FROM generation_jobs WHERE status IN "
      "('pending','running','retry_wait','awaiting_confirmation') LIMIT 1",
    );
    if (busy.isNotEmpty) return false;
    final latest = await sql.rawQuery(
      "SELECT created_at FROM messages WHERE role IN ('user','assistant') ORDER BY created_at DESC LIMIT 1",
    );
    return latest.isEmpty ||
        (latest.first['created_at'] as int) <=
            at.subtract(quiet).millisecondsSinceEpoch;
  }

  static Map<String, dynamic> shelve(
    Map<String, dynamic> ready,
    DateTime now,
  ) =>
      {
          ...ready,
          'visibility': 'shared',
          'shelved_at': now.millisecondsSinceEpoch,
          'share_after': 0,
          'preempt': '',
          'note': '已收入作品集',
        }
        ..remove('recheck_v589')
        ..remove('recheck_identity_v589');

  static Future<bool> validSource(DatabaseExecutor sql, Map work) async {
    final version = work['current'];
    if (version is! String ||
        version.length != 64 ||
        work['versions'] is! List ||
        !(work['versions'] as List).contains(version))
      return false;
    final source = await BrainWorkFence.value(
      sql,
      '${CreativeContract.sourcePrefix}$version',
    );
    return source.trim().isNotEmpty && CreativeContract.hash(source) == version;
  }

  static Future<void> put(
    DatabaseExecutor sql,
    String key,
    String value,
  ) async {
    await sql.insert('settings', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<int> shelveExpired(Database db, DateTime now) =>
      db.transaction((sql) async {
        if (!await BrainWorkFence.workAllowed(sql)) return 0;
        final rows = await sql.query(
          'settings',
          columns: ['key', 'value'],
          where: 'key GLOB ? AND value LIKE ? AND value LIKE ?',
          whereArgs: [
            '${CreativeContract.metaPrefix}*',
            '%"private"%',
            '%"ready"%',
          ],
        );
        var count = 0;
        for (final row in rows) {
          final w = CreativeContract.decode(row['value'] as String?);
          if (row['key'] != '${CreativeContract.metaPrefix}${w['id']}' ||
              !privateReady(w) ||
              !expired(w, now) ||
              !await validSource(sql, w))
            continue;
          await put(sql, row['key'] as String, jsonEncode(shelve(w, now)));
          count++;
        }
        return count;
      });
}
