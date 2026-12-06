import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/diagnostics/jev_usage_log.dart';
import 'package:ai_companion_localfirst/core/database/sqlite_settings_reader.dart';

void main() {
  sqfliteFfiInit();
  test(
    'legacy traces roll over without bulk rewrites or losing concurrent answers',
    () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      addTearDown(db.close);
      await db.execute(
        'CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)',
      );
      final history = [
        for (int i = 0; i < 120; i++) {'i': i, 'request': '问🐋' * 4000},
      ];
      final old = jsonEncode(history);
      await db.insert('settings', {'key': JevUsageLog.legacy, 'value': old});
      await db.insert('settings', {'key': 'other', 'value': 'keep'});
      final event = {
        'i': 120,
        'request': '🐋' * 20000,
        'answers': [.1, .9],
      };
      await JevUsageLog.append(db, event);
      expect(await SqliteSettingsReader.read(db, JevUsageLog.legacy), old);
      final initial = await JevUsageLog.recent(db);
      expect(initial, hasLength(120));
      expect(initial.first, history[1]);
      expect(initial.last, event);
      await Future.wait([
        for (int i = 121; i <= 245; i++)
          JevUsageLog.append(db, {'i': i, 'at': 1}),
      ]);
      final current = await JevUsageLog.recent(db);
      expect(current.map((e) => (e as Map)['i']).toSet(), {
        for (int i = 126; i <= 245; i++) i,
      });
      expect(await SqliteSettingsReader.read(db, JevUsageLog.legacy), isNull);
      expect(await SqliteSettingsReader.read(db, 'other'), 'keep');
      expect((await db.query('settings', columns: ['key'])).length, 121);
      // Portable restore round trip using the same keys.
      final rows = await SqliteSettingsReader.readAll(db);
      await db.delete('settings');
      for (final row in rows.reversed) {
        await db.insert('settings', row);
      }
      expect(await JevUsageLog.recent(db), current);
      await JevUsageLog.append(db, {'i': 246});
      expect((await JevUsageLog.recent(db)).last, {'i': 246});
    },
  );
}
