import 'package:sqflite/sqflite.dart';

/// Identity captured before asynchronous work. Check it inside the same SQLite
/// transaction as the resulting write, not in a separate preflight query.
class BrainWorkFence {
  const BrainWorkFence({
    required this.identity,
    this.leaseKey,
    this.leaseToken,
    this.expectedSettings = const {},
  });

  final Map<String, String> identity;
  final String? leaseKey;
  final String? leaseToken;
  final Map<String, String> expectedSettings;

  static Future<String> value(DatabaseExecutor db, String key) async {
    final rows = await db.query('settings', columns: ['value'],
        where: 'key = ?', whereArgs: [key], limit: 1);
    return rows.isEmpty ? '' : rows.first['value'] as String? ?? '';
  }

  // One snapshot per poll. These six small keys are indexed. Only the
  // presence of pending recovery is needed, never its (potentially large) body.
  static const _identityKeys = {
    'state_lineage_id', 'state_generation', 'runtime_state_epoch_v1',
  };

  static Future<bool> _current(DatabaseExecutor db, Map<String, String> expected) async {
    final rows = await db.rawQuery("""
      SELECT key, CASE WHEN key = 'snapshot_recovery_pending_v1'
        THEN CASE WHEN COALESCE(value, '') = '' THEN '' ELSE 'pending' END
        ELSE COALESCE(value, '') END AS current_value
      FROM settings WHERE key IN ('active_brain', 'transfer_lock',
        'snapshot_recovery_pending_v1', 'state_lineage_id', 'state_generation',
        'runtime_state_epoch_v1')
    """);
    final state = {for (final row in rows) row['key'] : row['current_value']};
    if (state['active_brain'] == '0' || state['transfer_lock'] == '1' ||
        (state['snapshot_recovery_pending_v1'] ?? '') != '') return false;
    for (final key in _identityKeys) {
      if (expected.containsKey(key) && (state[key] ?? '') != expected[key]) return false;
    }
    return true;
  }

  static Future<bool> workAllowed(DatabaseExecutor db) => _current(db, const {});

  Future<bool> matches(DatabaseExecutor db) async {
    final expected = {...identity, ...expectedSettings};
    if (!await _current(db, expected)) return false;
    for (final entry in expected.entries) {
      if (_identityKeys.contains(entry.key)) continue;
      // Compare in SQLite so even large settings never enter a CursorWindow.
      final rows = await db.rawQuery(
        "SELECT COALESCE((SELECT COALESCE(value, '') = ? FROM settings "
        'WHERE key = ? LIMIT 1), ?) AS matches',
        [entry.value, entry.key, entry.value.isEmpty ? 1 : 0],
      );
      if (rows.first['matches'] != 1) return false;
    }
    if (leaseKey != null) {
      final raw = await value(db, leaseKey!);
      if (leaseToken == null || !raw.startsWith('$leaseToken|')) return false;
      final expires = int.tryParse(raw.split('|').last) ?? 0;
      if (expires <= DateTime.now().millisecondsSinceEpoch) return false;
    }
    return true;
  }
}

class BrainWorkInvalidated implements Exception {
  const BrainWorkInvalidated();
  @override
  String toString() => '当前状态已切换，旧任务已停止写入。';
}
