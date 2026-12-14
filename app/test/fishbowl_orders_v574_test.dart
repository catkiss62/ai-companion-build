import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandStore store;
  late IslandService service;
  final now = DateTime.utc(2026, 12, 13, 6);

  const ref = 'med_legacy';
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('me', {'id': 'me'}, now);
    await store.setEnabled('me', true);
    service = IslandService(
      store: store,
      clock: () => now,
      client: IslandClient(),
      readCredential: () async => '{"id":"me","nonce":"n","token":"offline"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
    );
  });
  tearDown(() async => db.close());
  Future<int> epoch() async => (await store.profile('me'))['epoch'] as int;
  Future<int> reportEpoch() async =>
      (await db.query('island_media_reports')).single['epoch'] as int;
  Future<void> photo() async {
    await db.insert('island_media_requests', {
      'fish': 'me',
      'ref': ref,
      'category': 'photo',
      'phase': 'sending',
      'week': islandWeek(now),
    });
    await db.insert('island_media_reports', {
      'fish': 'me',
      'ref': ref,
      'binding': 'n',
      'epoch': await epoch(),
      'born': now.millisecondsSinceEpoch,
    });
  }

  Future<void> receipt(String state) => recordIslandMediaReceipt(db, 'me', {
    'ref': ref,
    'fish_id': 'me',
    'action': 'photo',
    'order_id': 'sm_1',
    'ok': true,
    'state': state,
    'spent_yuan': '0.25',
  });

  test(
    'report follows a submitted order across budget and quota edits',
    () async {
      await photo();
      await service.configure('n', 75, islandQuotas);
      expect(await reportEpoch(), await epoch());
      await service.configure('n', 75, {...islandQuotas, 'photo': 0});
      expect(await reportEpoch(), await epoch());
      await receipt('done');
      await service.configure('n', 80, islandQuotas);
      expect(await reportEpoch(), await epoch());
      expect(
        (await db.query('island_media_reports')).single['report'],
        'pending',
      );
      expect(await db.query('island_media_reports'), hasLength(1));
    },
  );

  for (final stop in [
    'restore',
    'disable',
    'binding',
    'delivered',
    'cancelled',
  ]) {
    test('budget change never revives a $stop report', () async {
      await photo();
      final original = await reportEpoch();
      if (stop == 'restore') {
        await store.observeLineage('me', 'old');
        await store.observeLineage('me', 'new');
      } else if (stop == 'disable') {
        await store.setEnabled('me', false);
        await store.setEnabled('me', true);
      } else if (stop == 'binding') {
        await db.update('island_media_reports', {'binding': 'old'});
      } else if (stop == 'delivered') {
        await db.update('island_media_reports', {'report': 'sent'});
      } else {
        await db.update('island_media_requests', {'phase': 'cancelled'});
      }
      final before = await epoch();
      final reports = await db.query('island_media_reports');
      final requests = await db.query('island_media_requests');
      await service.configure('n', 50, islandQuotas);
      expect(await reportEpoch(), original);
      expect(await epoch(), before);
      expect(await db.query('island_media_reports'), reports);
      expect(await db.query('island_media_requests'), requests);
    });
  }
}
