import 'dart:convert';
import 'dart:isolate';

import 'package:sqflite/sqflite.dart';

import '../database/sqlite_settings_reader.dart';
import 'chat_display_trace.dart';

/// One setting per event so existing portable backups need no schema change.
/// Only explicit diagnostic export reads the legacy array. New events gradually
/// replace it, so upgrading never has to decode megabytes on the reply path.
class JevUsageLog {
  static const legacy = 'jev_short_usage_v1';
  static const prefix = 'jev_short_usage_v2:';
  static const limit = 120;

  static Future<void> append(Database db, Map<String, Object?> event) async {
    final clock = Stopwatch()..start();
    final value = jsonEncode(event);
    final encoded = clock.elapsedMicroseconds;
    var entered = encoded;
    await db.transaction((txn) async {
      entered = clock.elapsedMicroseconds;
      // Use the database ordering, including across Flutter engines. A
      // timestamp alone can collide or go backwards on a clock adjustment.
      final rows = await txn.query(
        'settings',
        columns: ['key'],
        where: 'key GLOB ?',
        whereArgs: ['$prefix*'],
        orderBy: 'key DESC',
        limit: 1,
      );
      final last = rows.isEmpty
          ? 0
          : int.parse((rows.single['key'] as String).substring(prefix.length));
      String key(int n) => '$prefix${n.toString().padLeft(16, '0')}';
      final next = last + 1;
      await txn.insert('settings', {'key': key(next), 'value': value});
      if (next >= limit) {
        await txn.delete(
          'settings',
          where: 'key>=? AND key<=?',
          whereArgs: [prefix, key(next - limit)],
        );
        if (next == limit) {
          await txn.delete('settings', where: 'key=?', whereArgs: [legacy]);
        }
      }
    });
    ChatDisplayTrace.jev(
      encoded,
      entered - encoded,
      clock.elapsedMicroseconds - entered,
    );
  }

  static Future<List<Object>> recent(Database db) async {
    final data = await db.transaction((txn) async {
      final keys = await txn.query(
        'settings',
        columns: ['key'],
        where: 'key GLOB ?',
        whereArgs: ['$prefix*'],
        orderBy: 'key DESC',
        limit: limit,
      );
      final old = keys.length < limit
          ? await SqliteSettingsReader.read(txn, legacy)
          : null;
      final entries = <String>[];
      for (final row in keys.reversed) {
        final raw = await SqliteSettingsReader.read(txn, row['key'] as String);
        if (raw != null) entries.add(raw);
      }
      return (old, entries);
    });
    return _decodeAsync(data.$1, data.$2);
  }

  static Future<List<Object>> _decodeAsync(String? old, List<String> entries) =>
      Isolate.run(() {
        final events = <Object>[];
        if (old != null) {
          try {
            final a = jsonDecode(old);
            if (a is List) events.addAll(a.whereType<Map>());
          } on FormatException {
            /* Keep readable new rows. */
          }
        }
        for (final raw in entries) {
          try {
            final event = jsonDecode(raw);
            if (event is Map) events.add(event);
          } on FormatException {
            /* One damaged row cannot hide the others. */
          }
        }
        return events.length > limit
            ? events.sublist(events.length - limit)
            : events;
      });
}
