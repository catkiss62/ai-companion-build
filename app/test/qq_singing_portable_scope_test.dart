import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('restore does not reactivate a QQ song approval or group delivery', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    const requestKey = '${AppDatabase.qqSingingLocalPrefix}request';
    const deliveryKey = '${AppDatabase.qqSingingLocalPrefix}delivery';
    await db.setSetting(requestKey, 'pending');
    await db.setSetting(deliveryKey, 'sending');
    await db.setSetting('user_rest_days_v1_2026_12', '[6]');
    final snapshot = await db.exportAll();
    final tables = snapshot['tables'] as Map;
    final rows = tables['settings'] as List;
    expect(rows.map((r) => r['key']), isNot(contains(requestKey)));
    expect(rows.map((r) => r['key']), isNot(contains(deliveryKey)));
    expect(rows.map((r) => r['key']), contains('user_rest_days_v1_2026_12'));
    tables['settings'] = [
      ...rows,
      {'key': requestKey, 'value': 'approved'},
      {'key': deliveryKey, 'value': 'ready'},
    ];
    await db.importAll(Map<String, dynamic>.from(snapshot));
    expect(await db.getSetting(requestKey), isNull);
    expect(await db.getSetting(deliveryKey), isNull);
    expect(await db.getSetting('user_rest_days_v1_2026_12'), '[6]');
  });
}
