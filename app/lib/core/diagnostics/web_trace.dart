import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../autonomy/layered_public_web_provider.dart';
import '../database/app_database.dart';
import '../storage/secure_config.dart';
import 'provider_health.dart';

/// One entry per lookup. Only enumerated labels, timings and counts survive.
/// Do not use the turn id, search term, address or raw service error as a key.
abstract final class WebTrace {
  static const recoverySetting = 'public_web_deepseek_recovery_enabled';
  static const _key = 'web_stage_history_v1';
  static const _labels = {
    'search': '搜索',
    'extract': '读取',
    'compact': '整理',
    'appraise': '判断',
  };
  static const _names = {
    'tavily': 'Tavily',
    'baidu_qianfan': '百度',
    'deepseek': 'DeepSeek',
    'wikimedia': 'Wikimedia',
    'agnes': 'Agnes',
    'minimax_plan': 'M Plan',
  };

  static DeepSeekWebRecovery recovery(
    AppDatabase db,
    SecureConfig secure, {
    Future<bool> Function()? allowed,
  }) => DeepSeekWebRecovery(
    secure,
    allowed: () async {
      try {
        return await db.getSetting(recoverySetting) == '1' &&
            (allowed == null || await allowed());
      } catch (_) {
        return false;
      }
    },
  );

  static String category(WebStage stage) {
    final raw = stage.error;
    if (ProviderHealth.errorCategories.contains(raw)) return raw;
    if (raw.endsWith('_not_configured')) return 'missing_key';
    if (raw.endsWith('_empty') && stage.stage == 'search') {
      return 'empty_result';
    }
    if (raw.contains('cancelled')) return 'cancelled';
    if (raw.contains('blocked') || raw.contains('not_allowed')) {
      return 'gate_blocked';
    }
    if (raw.contains('partial')) return 'partial';
    if (raw.isEmpty) return 'none';
    return ProviderHealth.errorCategory(raw);
  }

  static bool fault(WebStage s) =>
      !const {
        'none',
        'cancelled',
        'gate_blocked',
        'missing_key',
      }.contains(category(s)) &&
      !(s.stage == 'search' && category(s) == 'empty_result');

  static String _label(WebStage s) =>
      '${_names[s.service] ?? '网页服务'}${_labels[s.stage] ?? ''}';

  static String notice(Iterable<WebStage> stages) {
    final faults = stages.where(fault).map((s) {
      final code = s.statusCode;
      final reason = switch (category(s)) {
        'timeout' => '超时',
        'partial' => '部分失败',
        'network' => '连接失败',
        'authorization' => '鉴权失败',
        'quota_exhausted' => '额度不足',
        'rate_limited' => '限流',
        'empty_result' => '无正文',
        _ => '失败',
      };
      return '${_label(s)}$reason${code != null && code >= 400 && code < 600 ? ' ($code)' : ''}';
    }).toSet();
    if (faults.isEmpty) return '';
    final restored = stages
        .where((s) => s.recovery && s.output > 0)
        .map((s) => '${_label(s)}补回${s.output}项')
        .toSet();
    return '联网异常 · ${[...faults, ...restored].join('，')}';
  }

  static String display(String outcome, Iterable<WebStage> stages) {
    final warning = notice(stages);
    return warning.isEmpty ? outcome : '$warning。$outcome';
  }

  static Future<void> record(
    AppDatabase db,
    List<WebStage> stages, {
    required String context,
    int? delivered,
  }) async {
    if (stages.isEmpty) return;
    try {
      final entry = {
        'at': DateTime.now().millisecondsSinceEpoch,
        'context': ProviderHealth.safeContext(context),
        if (delivered != null) 'delivered': delivered,
        'steps': [
          for (final step in stages.take(40))
            {
              'step': _labels.containsKey(step.stage) ? step.stage : 'other',
              'service': _names.containsKey(step.service)
                  ? step.service
                  : 'other',
              'category': category(step),
              if (step.statusCode case final int status
                  when status >= 100 && status < 600)
                'http': status,
              'ms': step.elapsed.inMilliseconds,
              'in': step.input,
              'out': step.output,
              'fallback': step.recovery,
            },
        ],
      };
      await (await db.database).transaction((txn) async {
        final previous = await _read(txn);
        await txn.insert('settings', {
          'key': _key,
          'value': jsonEncode([entry, ...previous.take(23)]),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
    } catch (_) {
      // A diagnostic write cannot invalidate a successful lookup.
    }
  }

  static Future<List<Map<String, dynamic>>> _read(DatabaseExecutor db) async {
    try {
      final rows = await db.query(
        'settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [_key],
        limit: 1,
      );
      if (rows.isEmpty) return [];
      return _decode(rows.single['value'] as String?);
    } catch (_) {
      return [];
    }
  }

  static List<Map<String, dynamic>> _decode(String? data) {
    if (data == null || data.isEmpty) return [];
    return (jsonDecode(data) as List)
        .whereType<Map<String, dynamic>>()
        .take(24)
        .toList();
  }

  static Future<List<Map<String, Object>>> recent(AppDatabase db) async {
    final List<Map<String, dynamic>> entries;
    try {
      entries = _decode(await db.getSetting(_key));
    } catch (_) {
      return [];
    }
    final result = <Map<String, Object>>[];
    for (final entry in entries) {
      if (entry['steps'] is! List || entry['at'] is! int) continue;
      final steps = <Map<String, Object>>[];
      for (final row in (entry['steps'] as List).whereType<Map>().take(40)) {
        steps.add({
          'step': _labels.containsKey(row['step']) ? row['step'] : 'other',
          'service': _names.containsKey(row['service'])
              ? row['service']
              : 'other',
          'category':
              const {'partial', 'gate_blocked'}.contains(row['category'])
              ? row['category']
              : ProviderHealth.safeErrorCategory('${row['category']}'),
          'fallback': row['fallback'] == true,
          for (final key in ['http', 'ms', 'in', 'out'])
            if (row[key] is int) key: row[key],
        });
      }
      result.add({
        'at': entry['at'],
        'context': ProviderHealth.safeContext('${entry['context']}'),
        if (entry['delivered'] is int) 'delivered': entry['delivered'],
        'steps': steps,
      });
    }
    return result;
  }

  static Future<String> latestWarning(AppDatabase db) async {
    for (final item in await recent(db)) {
      final steps = item['steps'] as List<Map<String, Object>>;
      final warning = notice([
        for (final s in steps)
          WebStage(
            stage: s['step'] as String,
            service: s['service'] as String,
            statusCode: s['http'] as int?,
            error: s['category'] == 'none' ? '' : s['category'] as String,
            recovery: s['fallback'] == true,
            output: s['out'] as int? ?? 0,
          ),
      ]);
      if (warning.isNotEmpty) {
        final ms = item['at'] as int;
        if (ms < 0 || ms > 8640000000000000) continue;
        final time = DateTime.fromMillisecondsSinceEpoch(ms);
        return '最近一次异常（${time.toString().substring(0, 16)}）\n$warning';
      }
    }
    return '';
  }
}
