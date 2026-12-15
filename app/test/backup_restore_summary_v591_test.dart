import 'dart:convert';
import 'package:ai_companion_localfirst/core/sync/backup_restore_summary.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('restore summary is bounded, chronological and allowlisted', () {
    final rows = backupRestoreSummary([
      for (final stage in [
        'preferences',
        'secure',
        'island_photos',
        'island_memories',
      ])
        {
          'status': 'interrupted',
          'stage': stage,
          'atLeastMs': 30000,
          'startedAt': 1,
          'id': 'secret',
          'process': 'secret',
          'path': 'secret',
          'totalMs': 'secret',
          'elapsed': {'secret': 42, 'secure': 5, 'database': -1},
        },
      {'stage': 'secret', 'status': 'failed'},
      null,
    ]);
    expect(rows.map((e) => e['stage']), [
      'secure',
      'island_photos',
      'island_memories',
    ]);
    expect(rows.last['elapsed'], {'secure': 5});
    expect(rows.first['atLeastMs'], 30000);
    expect(jsonEncode(rows), isNot(contains('secret')));
    expect(backupRestoreSummary([]), isEmpty);
  });
}
