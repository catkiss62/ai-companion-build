import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'app_database.dart';

/// Forgetting a QQ conversation also erases pending owner approvals, remote
/// delivery anchors and their indexes. App messages and WAV files have their
/// own user-controlled histories.
Future<void> forgetQqSongRequests(
  DatabaseExecutor sql,
  String conversationId,
) async {
  const prefix = '${AppDatabase.qqSingingLocalPrefix}row:';
  final rows = await sql.query(
    'settings',
    columns: ['key', 'value'],
    where: 'key>=? AND key<?',
    whereArgs: [prefix, '$prefix\u{10ffff}'],
  );
  for (final row in rows) {
    final data = jsonDecode(row['value'] as String) as Map;
    if (data['conversationId'] == conversationId) {
      await forgetQqSongTicket(sql, row['key'] as String, data['id'] as String);
    }
  }
}

Future<void> forgetQqSongTicket(
  DatabaseExecutor sql,
  String rowKey,
  String id,
) async {
  const prefix = AppDatabase.qqSingingLocalPrefix;
  const range = 'key>=? AND key<?';
  const bounds = [prefix, '$prefix\u{10ffff}'];
  // First discard expiry entries pointing to keys (including event aliases)
  // that will disappear. Their values are keys; domain indexes contain IDs.
  await sql.rawDelete(
    'DELETE FROM settings WHERE $range AND (value=? OR '
    'value IN (SELECT key FROM settings WHERE $range AND value=?))',
    [...bounds, rowKey, ...bounds, id],
  );
  await sql.rawDelete(
    'DELETE FROM settings WHERE $range AND (key=? OR value=?)',
    [...bounds, rowKey, id],
  );
}
