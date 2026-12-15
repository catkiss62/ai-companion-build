import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  for (final old in [0, 7, 8, 9]) {
    test(
      'island errands columns and limits survive creation and upgrading from $old',
      () async {
        final db = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(singleInstance: false),
        );
        addTearDown(db.close);
        await IslandStore.create(db);
        if (old != 0) {
          await db.execute('DROP TABLE island_phone_limits');
          await db.execute('DROP TABLE island_errand_people');
          if (old < 8) {
            await db.execute('DROP TABLE island_errands');
          } else {
            await db.execute("""CREATE TABLE island_errand_people (
            ref TEXT NOT NULL, peer TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL,
            incoming INTEGER NOT NULL, met INTEGER NOT NULL DEFAULT 0,
            stage TEXT NOT NULL DEFAULT 'waiting', retry INTEGER NOT NULL DEFAULT 0,
            tries INTEGER NOT NULL DEFAULT 0, note TEXT NOT NULL DEFAULT '',
            PRIMARY KEY(ref,peer,name))""");
            await db.insert('island_errand_people', {
              'ref': 'saved',
              'peer': 'p',
              'name': 'A',
              'kind': 'phone',
              'incoming': 123,
            });
          }
          await IslandStore.upgrade(db, old, 13);
        }
        final fields = await db.rawQuery(
          'PRAGMA table_info(island_errand_people)',
        );
        expect(fields.where((f) => f['name'] == 'source_stamp').length, 1);
        expect(await db.query('island_phone_limits'), isEmpty);
        if (old >= 8) {
          final restored = (await db.query('island_errand_people')).single;
          expect(restored['source_stamp'], '');
          expect(restored['incoming'], 123);
        }
      },
    );
  }
}
