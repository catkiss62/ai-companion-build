import 'dart:convert';
import '../ai/deepseek_client.dart';
import '../ai/first_channel_route.dart';
import '../database/app_database.dart';
import 'model_usage_telemetry.dart';

/// App-local estimate, deliberately independent of balance changes/top-ups.
class DailySpend {
  static const prefix = 'deepseek_spend_v1:';
  static const priceVersion = '2026-11-02';
  static String day(DateTime at) => at.toLocal().toIso8601String().substring(0, 10);

  static void install(AppDatabase db) {
    FirstChannelTrace.writer = (row) => ModelUsageTelemetry.recordRoute(db, row);
    FirstChannelTrace.qwenWriter = (row) => ModelUsageTelemetry.recordRoute(db, row);
    DeepSeekClient.costRecorder = (attempt) => record(db, attempt);
    DeepSeekClient.planCostRecorder = (attempt) => ModelUsageTelemetry.recordPlanAttempt(db, attempt);
  }

  // Official CNY pricing, checked 2026-11-02:
  // https://api-docs.deepseek.com/zh-cn/quick_start/pricing/
  // Holiday exclusions can lower peak pricing; this remains an estimate.
  static double? estimate(Map<String, Object?> attempt) {
    if (Uri.tryParse(attempt['endpoint'] as String? ?? '')?.host != 'api.deepseek.com') return null;
    final model = attempt['model'];
    final List<double> rates;
    if ({'deepseek-flash', 'deepseek-v4-flash', 'deepseek-v4-flash-vision-exp'}.contains(model)) {
      rates = [0.02, 1, 4];
    } else if (model == 'deepseek-v4-pro') {
      rates = [0.15, 4.5, 13.5];
    } else { return null; }
    final usage = attempt['usage'];
    if (usage is! Map) return null;
    final hit = usage['prompt_cache_hit_tokens'];
    final miss = usage['prompt_cache_miss_tokens'];
    final out = usage['completion_tokens'];
    if (hit is! num || miss is! num || out is! num || hit < 0 || miss < 0 || out < 0) return null;
    final instant = DateTime.fromMillisecondsSinceEpoch(attempt['at'] as int, isUtc: true);
    final peak = instant.weekday <= 5 && ((instant.hour >= 1 && instant.hour < 4) || (instant.hour >= 6 && instant.hour < 10));
    return (hit * rates[0] + miss * rates[1] + out * rates[2]) * (peak ? 2 : 1) / 1000000;
  }

  static Future<void> record(AppDatabase db, Map<String, Object?> attempt) async {
    // A subscription request cannot become an unpriced DeepSeek request,
    // even when a legacy visual receipt submits an untagged endpoint.
    if (attempt['provider'] == 'minimax_plan' ||
        Uri.tryParse(attempt['endpoint'] as String? ?? '')?.host == 'api.minimax.cn') return;
    // No API key, endpoint query string, prompt, reply or reasoning is stored.
    final at = DateTime.fromMillisecondsSinceEpoch(attempt['at'] as int);
    final amount = estimate(attempt);
    final key = '$prefix${day(at)}:${attempt['id']}';
    final handle = await db.database;
    await handle.transaction((txn) async {
      final previous = await txn.query('settings', columns: ['value'], where: 'key = ?', whereArgs: [key]);
      final before = previous.isEmpty ? <String, dynamic>{} :
          Map<String, dynamic>.from(jsonDecode(previous.first['value'] as String) as Map);
      final rawUsage = attempt['usage'];
      final tokens = <String, int>{};
      if (Uri.tryParse(attempt['endpoint'] as String? ?? '')?.host == 'api.deepseek.com' && rawUsage is Map) {
        for (final field in ['prompt_cache_hit_tokens', 'prompt_cache_miss_tokens', 'completion_tokens']) {
          final value = rawUsage[field];
          if (value is num && value.isFinite && value >= 0 && value == value.truncateToDouble()) tokens[field] = value.toInt();
        }
      }
      if (before['known'] == true && (before['tokens'] is Map || tokens.length != 3)) return;
      await txn.rawInsert('INSERT OR REPLACE INTO settings (key,value) VALUES (?,?)', [key,
        jsonEncode({'known': before['known'] == true || amount != null,
          'amount': before['known'] == true ? before['amount'] : amount, 'at': attempt['at'],
          'lane': attempt['lane'], 'price_version': before['price_version'] ?? priceVersion,
          if (tokens.length == 3) 'tokens': tokens,
        })]);
      final cutoff = '$prefix${day(DateTime.now().subtract(const Duration(days: 8)))}';
      await txn.delete('settings', where: 'key LIKE ? AND key < ?', whereArgs: ['$prefix%', cutoff]);
    });
  }

  /// Full diagnostic only. Reuse the local ledger's stored estimates, including
  /// calls that have aged out of the recent model telemetry window.
  static Future<Map<String, Object?>> diagnostics(
    AppDatabase db, {
    DateTime? now,
  }) async {
    final localDay = day(now ?? DateTime.now());
    final rows = await (await db.database).query(
      'settings',
      columns: ['value'],
      where: 'key GLOB ?',
      whereArgs: ['$prefix$localDay:*'],
    );
    final total = _SpendTotals();
    final groups = <String, _SpendTotals>{};
    final valley = <String, _SpendTotals>{};
    var invalidRows = 0;
    for (final row in rows) {
      final value = row['value'];
      Object? item;
      try {
        if (value is String) item = jsonDecode(value);
      } on FormatException {
        // A damaged local row must not discard the remaining aggregates.
      }
      if (item is! Map) {
        invalidRows++;
        continue;
      }
      total.add(item);
      final category = DailySpend.category(item['lane']);
      groups.putIfAbsent(category, _SpendTotals.new).add(item);
      final use = valleyUse(item['lane']);
      if (use != null) valley.putIfAbsent(use, _SpendTotals.new).add(item);
    }
    return {
      'localDay': localDay,
      'total': total.summary(),
      'byCategory': groups.map((key, value) => MapEntry(key, value.summary())),
      if (valley.isNotEmpty)
        'byValleyUse': valley.map((key, value) => MapEntry(key, value.summary())),
      'invalidRows': invalidRows,
    };
  }

  // A second view of the same calls. Screenshots remain in images, and the
  // share nomination is separate from the eventual proactive chat reply.
  static const _valleyText = {
    'valley_decision', 'valley_share', 'valley_npc_reply', 'valley_npc_summary',
  };
  static String? valleyUse(Object? lane) =>
      lane is String && (_valleyText.contains(lane) || lane == 'vision_valley') ? lane : null;

  // Never export an arbitrary lane, attempt ID, endpoint or stored payload.
  // Each attempt belongs to one feature, e.g. QQ history extraction is QQ.
  static String category(Object? lane) {
    if (lane is! String) return 'other';
    if (lane.startsWith('qq_')) return 'qq';
    if (lane.startsWith('fishbowl_')) return 'fishbowl';
    if (lane.startsWith('cedar_')) return 'cedar';
    if (_valleyText.contains(lane)) return 'valley';
    if (lane.startsWith('creative_')) return 'creative';
    if (lane.startsWith('memory_') ||
        lane == 'explicit_memory_query_expansion' ||
        lane == 'conversation_summary' ||
        lane == 'personality_evidence_review') {
      return 'memory';
    }
    if (lane.startsWith('vision_') ||
        lane.startsWith('image_') ||
        lane.startsWith('illustration_') ||
        lane == 'vision') {
      return 'images';
    }
    if (lane.startsWith('agent_') ||
        lane == 'web_question_plan' ||
        lane == 'web_appraisal') {
      return 'planning';
    }
    if (lane.startsWith('chat_') ||
        lane == 'final_reply' ||
        lane == 'proactive_final_reply' ||
        lane == 'message_translation' ||
        lane == 'reasoning_translation') {
      return 'chat';
    }
    return 'other';
  }

  static Future<({String label, String detail})> today(AppDatabase db, {DateTime? now}) async {
    final handle = await db.database;
    final rows = await handle.query('settings', columns: ['value'], where: 'key LIKE ?',
        whereArgs: ['$prefix${day(now ?? DateTime.now())}:%']);
    var amount = 0.0;
    var unknown = 0;
    var hits = 0, misses = 0, measured = 0;
    for (final row in rows) {
      final item = jsonDecode(row['value'] as String) as Map;
      final tokens = item['tokens'];
      if (tokens is Map && tokens['prompt_cache_hit_tokens'] is num && tokens['prompt_cache_miss_tokens'] is num) {
        hits += (tokens['prompt_cache_hit_tokens'] as num).toInt();
        misses += (tokens['prompt_cache_miss_tokens'] as num).toInt();
        measured++;
      }
      if (item['known'] != true) { unknown++; } else { amount += (item['amount'] as num).toDouble(); }
    }
    return (label: unknown > 0 ? '今日：—' : '今日：-￥${amount.toStringAsFixed(2)}',
      detail: '本 App 今日 DeepSeek 用量估算，含聊天、后台和作品。按手机日期统计，首日从启用时开始。已知约 ￥${amount.toStringAsFixed(4)}。'
        '${unknown > 0 ? '另有 $unknown 次调用等待用量、缺失用量或价格未知，因此暂不显示完整金额。' : ''}'
        '${hits + misses > 0 ? '已记录输入缓存命中率 ${(hits * 100 / (hits + misses)).toStringAsFixed(1)}%（$measured 次完整用量；升级前未记录的调用不计入）。' : ''}'
        '不是账户账单，不包含其他设备或 App。价格参考 $priceVersion；工作日高峰价未扣除节假日优惠，可能偏高。');
  }
}

class _SpendTotals {
  int attempts = 0, unpriced = 0, tokenSamples = 0;
  int hit = 0, miss = 0, completion = 0;
  double knownEstimateCny = 0;

  void add(Map item) {
    attempts++;
    final amount = item['amount'];
    if (item['known'] == true && amount is num && amount.isFinite && amount >= 0) {
      knownEstimateCny += amount;
    } else {
      unpriced++;
    }
    final tokens = item['tokens'];
    if (tokens is! Map) return;
    final h = tokens['prompt_cache_hit_tokens'];
    final m = tokens['prompt_cache_miss_tokens'];
    final c = tokens['completion_tokens'];
    if (h is! int || m is! int || c is! int || h < 0 || m < 0 || c < 0) return;
    tokenSamples++;
    hit += h;
    miss += m;
    completion += c;
  }

  Map<String, Object?> summary() => {
    'attempts': attempts,
    'unpriced': unpriced,
    'knownEstimateCny': knownEstimateCny,
    'tokenSamples': tokenSamples,
    'hitTokens': hit,
    'missTokens': miss,
    'completionTokens': completion,
    'hitRatio': hit + miss > 0 ? hit / (hit + miss) : null,
  };
}
