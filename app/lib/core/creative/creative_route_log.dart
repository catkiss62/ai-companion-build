import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../ai/deepseek_client.dart';
import '../ai/first_channel_route.dart';
import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import 'creative_contract.dart';

/// Each creative request owns one session. A retry inside that session is an
/// attempt, not another row. A rejected request can have no provider or usage.
class CreativeRouteLog {
  CreativeRouteLog._();

  static const settingKey = 'creative_route_log_v1';
  static const limit = 60;
  static final _recorded = Expando<bool>();
  static final _workId = RegExp(r'^[0-9a-f]{24}$');
  static final _model = RegExp(
    r'^(deepseek(-v[0-9]{1,2}(\.[0-9]{1,2})?)?(-(pro|flash|chat|reasoner))?|minimax-m[0-9]{1,2}(\.[0-9]{1,2})?)$',
    caseSensitive: false,
  );
  static const _tags = <String, Set<String>>{
    'lane': {'creative_build', 'creative_inspiration'},
    // Keep pre-upgrade observations readable. New workers cannot emit independent.
    'provider': {'minimax_plan', 'deepseek', 'independent'},
    'decision': {'independent', 'disabled', 'subscription', 'exhausted', 'deferred', 'paused', 'fallback'},
    'reason': {'quota', '2053', '2067', 'config', 'model', 'temporary', 'interrupted', 'cooldown', 'auth', 'unavailable', 'request', 'response'},
    'fallback_reason': {
      '周额度已用尽', '订阅额度状态未确认', '积分不足', '订阅资源受限', '请使用订阅 Key', '当前套餐不支持该模型',
      '订阅限速', '服务繁忙', '处理超时', '额度已用尽且未开启平台积分扣除', '模型已下线',
      '订阅认证失败', '订阅接口响应异常', '订阅模型不支持可选工具', '订阅连接中断', '订阅响应格式异常',
    },
    'creation_kind': {'autonomous', 'new', 'edit', 'legacy'},
    'trigger_source': {'foreground_poll', 'background_poll', 'direct'},
  };

  static String? _hash(Object? value) => value is String && value.isNotEmpty
      ? CreativeContract.hash(value).substring(0, 24) : null;

  // Apply the same closed projection to imported rows before diagnostics or
  // re-saving. In particular a custom model name may contain arbitrary text.
  static Map<String, Object?> _project(Map row) {
    final model = row['model'];
    final usage = row['usage_available'] == true;
    return {
      for (final tag in _tags.entries)
        if (tag.value.contains(row[tag.key])) tag.key: row[tag.key],
      if (model is String && _model.hasMatch(model)) 'model': model,
      for (final key in const ['work_id', 'request_hash', 'model_hash'])
        if (row[key] is String && _workId.hasMatch(row[key] as String)) key: row[key],
      if (row['private'] is bool) 'private': row['private'],
      if (row['work_rebound'] == true) 'work_rebound': true,
      if (row['automatic_retry'] == true) 'automatic_retry': true
      else if (row['resumed_at'] is int && row['attempts'] == 1) 'manual_resume': true,
      'usage_available': usage,
      for (final key in [
        'at', 'plan_attempts', 'official_attempts', 'attempts', 'agent_step', 'model_turns', 'resumed_at',
        if (usage) ...['input_tokens', 'output_tokens', 'reasoning_tokens', 'cache_hit_tokens', 'cache_miss_tokens'],
      ])
        if (row[key] is int && (row[key] as int) >= 0) key: row[key],
    };
  }

  static List<Map<String, Object?>> _decode(String? raw) {
    if (raw == null || raw.isEmpty || raw.length > 96000) return [];
    try {
      final rows = jsonDecode(raw);
      if (rows is List) {
        return rows.whereType<Map>().where((row) => row['at'] is int && _tags['lane']!.contains(row['lane']))
            .take(limit).map(_project).toList();
      }
    } on FormatException {
      // A damaged optional trace should not prevent recording the next turn.
    }
    return [];
  }

  static Future<List<Map<String, Object?>>> recent(AppDatabase db) async {
    try {
      return _decode(await db.getSetting(settingKey));
    } catch (_) {
      return [];
    }
  }

  static Future<void> record(AppDatabase db, {
    required String lane,
    required FirstChannelSession session,
    DeepSeekUsageEvent? usage,
    Map? work,
    bool automaticRetry = false,
    required BrainWorkFence fence,
  }) async {
    if (!_tags['lane']!.contains(lane) || _recorded[session] == true) return;
    _recorded[session] = true;
    try {
      final model = session.routeModel;
      final row = _project({
        'at': DateTime.now().millisecondsSinceEpoch,
        'lane': lane,
        'provider': session.routeProvider,
        'model': model,
        if (model != null && !_model.hasMatch(model)) 'model_hash': _hash(model),
        'decision': session.routeDecision,
        'reason': session.routeReason,
        'fallback_reason': session.fallbackReason,
        'plan_attempts': session.planAttempts,
        'official_attempts': session.officialAttempts,
        if (work != null) ...{
          'work_id': work['id'],
          'automatic_retry': automaticRetry,
          'request_hash': _hash(work['request_id']),
          'creation_kind': work['origin'] == 'autonomous' ? 'autonomous' : work['creation_kind'] ?? 'legacy',
          'private': work['visibility'] == 'private',
        if (work['work_rebound'] == true) 'work_rebound': true,
          for (final key in const ['trigger_source', 'resumed_at', 'attempts', 'agent_step', 'model_turns'])
            key: work[key],
        },
        'usage_available': usage != null,
        if (usage != null) ...{
          'input_tokens': usage.inputTokens,
          'output_tokens': usage.outputTokens,
          'reasoning_tokens': usage.reasoningTokens,
          if (usage.cacheUsageAvailable) ...{
            'cache_hit_tokens': usage.cacheHitTokens,
            'cache_miss_tokens': usage.cacheMissTokens,
          },
        },
      });
      final handle = await db.database;
      await handle.transaction((txn) async {
        if (!await fence.matches(txn)) return;
        final old = _decode(await BrainWorkFence.value(txn, settingKey));
        await txn.insert('settings', {
          'key': settingKey,
          'value': jsonEncode([row, ...old.take(limit - 1)]),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
    } catch (_) {
      // Best effort only. Never cause another paid request on a trace failure.
    }
  }
}
