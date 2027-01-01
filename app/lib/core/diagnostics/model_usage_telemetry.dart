import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../ai/deepseek_client.dart';
import '../ai/first_channel_route.dart';
import 'daily_spend.dart';
import '../database/app_database.dart';
import '../database/sqlite_settings_reader.dart';

/// Stores provider accounting only. Prompt text, model output, credentials and
/// tool parameters are deliberately absent from this diagnostic stream.
class ModelUsageTelemetry {
  const ModelUsageTelemetry._();

  static const settingKey = 'deepseek_usage_telemetry_v1';
  static const maxEvents = 120;

  // Isolate plan counts from the priced official ledger. This device-local
  // table contains neither the subscription key nor raw prompts/identifiers.
  static const planPrefix = AppDatabase.planAttemptPrefix;

  // The device-only prefix is excluded from ordinary backups and restores.
  // Its non-date suffix cannot match the plan's daily totals or date pruning.
  static const routePrefix = '${planPrefix}route_v1:';
  static const qwenPrefix = '${planPrefix}qwen_routes_v1:';
  static const routeLimit = 160;

  static Future<void> recordRoute(AppDatabase db, Map<String, Object?> event) async {
    final row = FirstChannelTrace.project(event);
    if (row == null) return;
    final at = row['at'].toString().padLeft(13, '0');
    final prefix = row['provider']=='qwen' ? qwenPrefix : routePrefix;
    final key = '$prefix$at:${row['request_id']}:${row['attempt']}';
    final handle = await db.database;
    await handle.transaction((txn) async {
      await txn.rawInsert('INSERT OR REPLACE INTO settings (key,value) VALUES (?,?)',
          [key, jsonEncode(row)]);
      await txn.rawDelete('DELETE FROM settings WHERE key IN '
          '(SELECT key FROM settings WHERE key GLOB ? ORDER BY key DESC LIMIT -1 OFFSET ?)',
          ['$prefix*', routeLimit]);
    });
  }

  static Future<List<Map<String, Object?>>> recentRoutes(AppDatabase db, {bool qwen=false}) async {
    final prefix=qwen ? qwenPrefix : routePrefix;
    final rows = await (await db.database).query('settings', columns: ['value'],
        where: 'key GLOB ?', whereArgs: ['$prefix*'], orderBy: 'key DESC', limit: routeLimit);
    final safe = <Map<String, Object?>>[];
    for (final item in rows.reversed) {
      final raw = item['value'];
      if (raw is! String || raw.length > 2048) continue;
      try {
        final value = jsonDecode(raw);
        if (value is! Map) continue;
        final projected = FirstChannelTrace.project(value);
        if (projected != null && (projected['provider']=='qwen')==qwen) safe.add(projected);
      } on FormatException { /* Skip only the damaged item. */ }
    }
    return safe;
  }

  static Future<void> recordPlanAttempt(AppDatabase db, Map<String, Object?> attempt) async {
    final at = attempt['at'];
    final id = attempt['id'];
    if (at is! int || id is! String || id.isEmpty) return;
    final date = DailySpend.day(DateTime.fromMillisecondsSinceEpoch(at));
    final key = '$planPrefix$date:${sha256.convert(utf8.encode(id))}';
    final usage = attempt['usage'];
    int? count(String key, String alternate) {
      if (usage is! Map) return null;
      final value = usage[key] ?? usage[alternate];
      return value is num && value.isFinite && value >= 0 && value == value.truncateToDouble()
          ? value.toInt() : null;
    }
    final input = count('prompt_tokens', 'input_tokens');
    final output = count('completion_tokens', 'output_tokens');
    final measured = input != null && output != null;
    final valleyUse = DailySpend.valleyUse(attempt['lane']);
    final row = jsonEncode({
      'category': DailySpend.category(attempt['lane']),
      if (valleyUse != null) 'valleyUse': valleyUse,
      if (measured) 'input': input,
      if (measured) 'output': output,
    });
    final handle = await db.database;
    await handle.transaction((txn) async {
      // Upsert by attempt, including a late usage update. Never let a delayed
      // initial notification erase a usage report already received.
      await txn.rawInsert(measured
          ? 'INSERT OR REPLACE INTO settings (key,value) VALUES (?,?)'
          : 'INSERT OR IGNORE INTO settings (key,value) VALUES (?,?)', [key, row]);
      if (!measured) {
        final cutoff = '$planPrefix${DailySpend.day(DateTime.now().subtract(const Duration(days: 8)))}';
        await txn.delete('settings', where: 'key >= ? AND key < ?', whereArgs: [planPrefix, cutoff]);
      }
    });
  }

  static Future<Map<String, Object?>> planDaily(AppDatabase db, {DateTime? now}) async {
    final day = DailySpend.day(now ?? DateTime.now());
    final rows = await (await db.database).query('settings', columns: ['value'],
        where: 'key GLOB ?', whereArgs: ['$planPrefix$day:*']);
    final byCategory = <String, Map<String, int>>{};
    final byValleyUse = <String, Map<String, int>>{};
    Map<String, int> empty() => {'attempts':0, 'reported':0, 'inputTokens':0, 'outputTokens':0};
    final total = empty();
    for (final row in rows) {
      try {
        final item = jsonDecode(row['value'] as String) as Map;
        final category = item['category'];
        if (category is! String || !const {'qq','fishbowl','cedar','valley','creative','memory',
            'images','planning','chat','other','maintenance'}.contains(category)) continue;
        // Legacy rows only identify the category. Count them fully without
        // guessing whether a valley request chose a move or a share.
        final use = DailySpend.valleyUse(item['valleyUse']);
        final input = item['input'], output = item['output'];
        for (final group in [
          total, byCategory.putIfAbsent(category, empty),
          if (use != null && DailySpend.category(use) == category)
            byValleyUse.putIfAbsent(use, empty),
        ]) {
          group['attempts'] = group['attempts']! + 1;
          if (input is! int || output is! int || input < 0 || output < 0) continue;
          group['reported'] = group['reported']! + 1;
          group['inputTokens'] = group['inputTokens']! + input;
          group['outputTokens'] = group['outputTokens']! + output;
        }
      } catch (_) { /* Ignore a corrupt local sample. */ }
    }
    return {'localDay':day, 'total':total, 'byCategory':byCategory,
      if (byValleyUse.isNotEmpty) 'byValleyUse':byValleyUse};
  }

  /// Gateway-specific visible-output and reasoning counts are disjoint.
  /// Other providers' completion conventions and prices are not applied here.
  static Map<String, Object?> thirdChannelAudit(String raw) {
    final lanes = <String, Map<String, int>>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) for (final event in decoded.whereType<Map>()) {
        if (event['provider'] != 'third_channel') continue;
        final lane = event['lane']?.toString() ?? 'unclassified';
        final values = lanes.putIfAbsent(lane, () => {'calls': 0, 'inputTokens': 0,
          'visibleOutputTokens': 0, 'reasoningTokens': 0, 'totalTokens': 0});
        int count(String key) => (event[key] as num?)?.toInt() ?? 0;
        final input = count('input_tokens'), output = count('output_tokens'), reasoning = count('reasoning_tokens');
        values['calls'] = values['calls']! + 1;
        values['inputTokens'] = values['inputTokens']! + input;
        values['visibleOutputTokens'] = values['visibleOutputTokens']! + output;
        values['reasoningTokens'] = values['reasoningTokens']! + reasoning;
        values['totalTokens'] = values['totalTokens']! + input + output + reasoning;
      }
    } catch (_) { /* Best-effort diagnostics. Missing usage is never a zero-cost event. */ }
    return {'byLane': lanes, 'accounting': 'input_plus_visible_output_plus_reasoning',
      'priceEstimated': false, 'missingUsageIsZero': false};
  }

  /// DeepSeek-only samples; unlabelled/missing accounting is not zero hit rate.
  static Map<String, Object?> cacheAudit(String raw) {
    final groups = <String, Map<String, Object?>>{};
    var legacy = 0;
    var otherProvider = 0;
    var unavailable = 0;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final event in decoded.whereType<Map>()) {
          final provider = event['provider']?.toString() ?? 'unknown';
          if (provider == 'unknown') { legacy++; continue; }
          if (provider != 'deepseek') { otherProvider++; continue; }
          if (event['cache_usage_available'] != true) { unavailable++; continue; }
          int value(String key) => (event[key] as num?)?.toInt() ?? 0;
          final input = value('input_tokens');
          final hit = value('cache_hit_tokens');
          final miss = value('cache_miss_tokens');
          if (input <= 0 || hit < 0 || miss < 0 || hit + miss != input) {
            unavailable++; continue;
          }
          final lane = event['lane']?.toString() ?? 'unclassified';
          final model = event['model_hash']?.toString() ?? '';
          final endpoint = event['endpoint_hash']?.toString() ?? '';
          final group = groups.putIfAbsent('$lane|$model|$endpoint', () => {
            'lane': lane, 'modelHash': model, 'endpointHash': endpoint,
            'calls': 0, 'inputTokens': 0, 'cacheHitTokens': 0,
            'cacheMissTokens': 0, 'usageLatencyMsTotal': 0, 'timedCalls': 0,
          });
          void add(String key, int amount) => group[key] = (group[key] as int) + amount;
          add('calls', 1); add('inputTokens', input);
          add('cacheHitTokens', hit); add('cacheMissTokens', miss);
          final latency = (event['usage_latency_ms'] as num?)?.toInt() ?? -1;
          if (latency >= 0) { add('usageLatencyMsTotal', latency); add('timedCalls', 1); }
        }
      }
    } catch (_) { /* Best-effort body-free diagnostics. */ }
    for (final group in groups.values) {
      group['hitRatio'] = (group['cacheHitTokens'] as int) / (group['inputTokens'] as int);
      final count = group['timedCalls'] as int;
      group['meanUsageLatencyMs'] = count == 0 ? null : (group['usageLatencyMsTotal'] as int) / count;
    }
    return {
      'groups': groups.values.toList(growable: false),
      'legacyUnlabelledCalls': legacy,
      'otherProviderCallsExcluded': otherProvider,
      'cacheAccountingUnavailableCalls': unavailable,
      'latencyMeaning': 'request_start_to_usage_report_not_first_token',
    };
  }

  /// Per-job planning costs from the bounded telemetry window. Cold starts
  /// and follow-up requests stay separate; absent provider usage stays absent.
  static List<Map<String, Object?>> planningTasks(String raw) {
    final tasks = <String, List<Map>>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      for (final event in decoded.whereType<Map>()) {
        final lane = event['lane'];
        if (event['provider'] != 'deepseek' ||
            (lane != 'agent_tool_planning' && lane != 'fishbowl_chat_plan' && lane != 'commission_research_planning')) continue;
        final id = event['execution_id'];
        if (id is! String || id.isEmpty) continue;
        tasks.putIfAbsent('$id|$lane', () => []).add(event);
      }
    } on FormatException { return []; }
    return tasks.values.toList().reversed.take(12).map((events) {
      Map<String, Object?> totals(List<Map> calls) {
        var input = 0, output = 0, reasoning = 0, hits = 0, metered = 0, covered = 0;
        for (final event in calls) {
          int n(String key) => (event[key] as num?)?.toInt() ?? 0;
          input += n('input_tokens'); output += n('output_tokens'); reasoning += n('reasoning_tokens');
          if (event['cache_usage_available'] == true && n('input_tokens') > 0 &&
              n('cache_hit_tokens') >= 0 && n('cache_miss_tokens') >= 0 &&
              n('cache_hit_tokens') + n('cache_miss_tokens') == n('input_tokens')) {
            metered++; hits += n('cache_hit_tokens'); covered += n('input_tokens');
          }
        }
        return {'callsWithUsage':calls.length, 'inputTokens':input,'outputTokens':output,
          'reasoningTokens':reasoning, 'callsWithCacheUsage':metered,
          'hitTokens':metered == 0 ? null : hits,'missTokens':metered == 0 ? null : covered-hits,
          'hitRatio':covered == 0 ? null : hits/covered};
      }
      return <String,Object?>{'executionId':events.first['execution_id'],'lane':events.first['lane'],
        'firstObserved':totals(events.take(1).toList()), 'laterObserved':totals(events.skip(1).toList()),
        'totalObserved':totals(events)};
    }).toList();
  }

  static Future<void> record(
    AppDatabase db,
    DeepSeekUsageEvent event, {
    bool room = false,
  }) async {
    // A stream may report cumulative counts more than once. Never key on
    // executionId, since continuations and retries share that identifier.
    final attempt = event.attemptId.isEmpty ? null
        : sha256.convert(utf8.encode(event.attemptId)).toString();
    final row = <String, Object?>{
      if (attempt != null) 'attempt_hash': attempt,
      'lane': room ? _roomLane(event.lane) : event.lane,
      'provider': event.provider,
      if (!room) 'model_hash': event.modelHash,
      if (!room) 'endpoint_hash': event.endpointHash,
      'usage_latency_ms': event.usageLatencyMs,
      'cache_usage_available': event.cacheUsageAvailable,
      if (!room) 'execution_id': event.executionId,
      'input_tokens': event.inputTokens,
      'output_tokens': event.outputTokens,
      'reasoning_tokens': event.reasoningTokens,
      if (event.provider == 'third_channel')
        'total_tokens': event.inputTokens + event.outputTokens + event.reasoningTokens,
      'cache_hit_tokens': event.cacheHitTokens,
      'cache_miss_tokens': event.cacheMissTokens,
      'streaming': event.streaming,
      if (!room) 'prompt_shape': <String, Object?>{
        'version': DeepSeekPromptShape.version,
        'messages': event.promptShape.messages
            .map((segment) => <String, Object?>{
                  'index': segment.index,
                  'role': segment.role,
                  'characters': segment.characters,
                  'hash': segment.hash,
                  'request_hash': segment.requestHash,
                })
            .toList(growable: false),
        'tools': <String, Object?>{
          'count': event.promptShape.toolCount,
          'characters': event.promptShape.toolCharacters,
          'hash': event.promptShape.toolHash,
        },
      },
      'at': DateTime.now().millisecondsSinceEpoch,
    };
    // Serialize the entire read-modify-write across foreground and background
    // engines. Preserve chunked reads for existing large prompt-shape samples.
    final handle = await db.database;
    await handle.transaction((txn) async {
      final raw = await SqliteSettingsReader.read(txn, settingKey);
      final events = <Map>[];
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is List) events.addAll(decoded.whereType<Map>());
        } on FormatException { /* Replace corrupt diagnostics, never a bill. */ }
      }
      if (attempt != null) {
        events.removeWhere((item) => item['attempt_hash'] == attempt);
      }
      events.add(row);
      if (events.length > maxEvents) events.removeRange(0, events.length - maxEvents);
      await txn.rawInsert('INSERT OR REPLACE INTO settings (key,value) VALUES (?,?)',
          [settingKey, jsonEncode(events)]);
    });
  }

  static String _roomLane(String lane) => switch (lane) {
    'immersive_reply' || 'immersive_summary' || 'immersive_route' ||
    'immersive_archive' || 'room_art_tags' || 'room_art_planning' => lane,
    'message_translation' => 'immersive_translation',
    _ => 'immersive_other',
  };
}
