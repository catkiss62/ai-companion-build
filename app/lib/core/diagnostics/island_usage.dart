import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../ai/deepseek_client.dart';
import '../database/app_database.dart';
import 'daily_spend.dart';

/// Local estimates from the existing per-attempt ledger, never the island wallet.
/// Do not export arbitrary keys, execution IDs, response bodies or request data.
class IslandUsage {
  static const sceneLane = 'fishbowl_scene_vision';
  static const photoVisionLane = 'fishbowl_photo_vision';
  static const _lanes = {
    photoVisionLane,
    sceneLane,
    'fishbowl_chat_plan',
    'fishbowl_chat_summary',
    'fishbowl_chat_answer',
    'fishbowl_agency',
    'fishbowl_activity',
    'fishbowl_game',
    'fishbowl_visit',
    'fishbowl_jingyu',
    'fishbowl_errand',
    'fishbowl_task_result',
    'fishbowl_event_share',
    'fishbowl_recap',
  };
  static const _errors = {
    'timeout',
    'transport',
    'empty_json',
    'incomplete_json',
    'invalid_json',
    'invalid_share',
    'http_400',
    'http_401',
    'http_403',
    'http_429',
    'http_5xx',
    'http_other',
    'other',
  };
  static const _key = 'fishbowl_model_errors_v1:';

  // VisionRoutingTransport does not pass through DeepSeekClient's spend hook.
  // Charge only the first-channel call, never a map download or a cache hit.
  static Future<void> recordScene(
    AppDatabase db, {
    required String id,
    required DateTime at,
    required String model,
    required String endpoint,
    required Object? usage,
  }) async {
    try {
      await DailySpend.record(db, {
        'id': id,
        'at': at.millisecondsSinceEpoch,
        'model': model,
        'endpoint': endpoint,
        'lane': sceneLane,
        'usage': usage,
      });
    } catch (_) {
      // The received scene must survive an unavailable accounting database.
    }
  }

  static String category(Object error) {
    if (error is TimeoutException) return 'timeout';
    if (error is SocketException || error is http.ClientException)
      return 'transport';
    if (error is EmptyJsonCompletionException) return 'empty_json';
    if (error is IncompleteJsonCompletionException) return 'incomplete_json';
    if (error is MalformedJsonCompletionException || error is FormatException)
      return 'invalid_json';
    if (error is DeepSeekException) {
      final status = error.statusCode;
      if (const {400, 401, 403, 429}.contains(status)) return 'http_$status';
      return status >= 500 && status < 600 ? 'http_5xx' : 'http_other';
    }
    return 'other';
  }

  static Future<void> failure(
    AppDatabase db,
    String lane,
    String category, {
    DateTime? at,
  }) async {
    if (!_lanes.contains(lane) || !_errors.contains(category)) return;
    try {
      final time = at ?? DateTime.now();
      final key = '$_key${DailySpend.day(time)}:$lane:$category';
      final cutoff =
          '$_key${DailySpend.day(time.subtract(const Duration(days: 8)))}';
      await (await db.database).transaction((txn) async {
        await txn.rawInsert(
          'INSERT OR REPLACE INTO settings(key,value) VALUES(?,CAST(1+COALESCE((SELECT CAST(value AS INTEGER) FROM settings WHERE key=?),0) AS TEXT))',
          [key, key],
        );
        await txn.delete(
          'settings',
          where: 'key GLOB ? AND key < ?',
          whereArgs: ['$_key*', cutoff],
        );
      });
    } catch (_) {
      /* A diagnostic write must never trigger a model retry. */
    }
  }

  static Future<Map<String, Object?>> today(
    AppDatabase db, {
    DateTime? now,
  }) async {
    final day = DailySpend.day(now ?? DateTime.now());
    final sql = await db.database;
    final result = <String, Map<String, Object?>>{};
    Map<String, Object?> group(String lane) => result.putIfAbsent(
      lane,
      () => {
        'attempts': 0,
        'unpriced': 0,
        'knownEstimateCny': 0.0,
        'tokenSamples': 0,
        'hitTokens': 0,
        'missTokens': 0,
        'completionTokens': 0,
      },
    );
    final rows = await sql.query(
      'settings',
      columns: ['value'],
      where: 'key GLOB ?',
      whereArgs: ['${DailySpend.prefix}$day:*'],
    );
    for (final row in rows) {
      final raw = row['value'];
      if (raw is! String || !raw.contains('fishbowl_')) continue;
      try {
        final item = jsonDecode(raw);
        if (item is! Map || !_lanes.contains(item['lane'])) continue;
        final g = group(item['lane'] as String);
        void count(String name, [int n = 1]) => g[name] = (g[name] as int) + n;
        count('attempts');
        final amount = item['amount'];
        if (item['known'] == true &&
            amount is num &&
            amount.isFinite &&
            amount >= 0) {
          g['knownEstimateCny'] = (g['knownEstimateCny'] as double) + amount;
        } else {
          count('unpriced');
        }
        final t = item['tokens'];
        if (t is! Map) continue;
        final hit = t['prompt_cache_hit_tokens'],
            miss = t['prompt_cache_miss_tokens'],
            out = t['completion_tokens'];
        if (hit is! int ||
            miss is! int ||
            out is! int ||
            hit < 0 ||
            miss < 0 ||
            out < 0)
          continue;
        count('tokenSamples');
        count('hitTokens', hit);
        count('missTokens', miss);
        count('completionTokens', out);
      } on FormatException {
        continue;
      }
    }
    final errors = await sql.query(
      'settings',
      columns: ['key', 'value'],
      where: 'key GLOB ?',
      whereArgs: ['$_key$day:*'],
    );
    for (final e in errors) {
      final fields = (e['key'] as String).split(':');
      if (fields.length != 4 ||
          !_lanes.contains(fields[2]) ||
          !_errors.contains(fields[3]))
        continue;
      final n = int.tryParse('${e['value']}');
      if (n == null || n <= 0) continue;
      final counters =
          group(fields[2]).putIfAbsent('modelFailures', () => <String, int>{})
              as Map<String, int>;
      counters[fields[3]] = n;
    }
    return {'localDay': day, 'byLane': result};
  }
}
