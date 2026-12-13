import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:ai_companion_localfirst/core/storage/portable_companion_storage.dart';
import 'package:ai_companion_localfirst/core/storage/snapshot_restore_journal.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_restore_coordinator.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test(
    'v8 to v13, then install a real backup without replaying pre-restore stories',
    () async {
      final root = await Directory.systemTemp.createTemp('fishbowl-snapshot-');
      addTearDown(() => root.delete(recursive: true));
      final oldPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root);
      addTearDown(() {
        PathProviderPlatform.instance = oldPaths;
      });
      FlutterSecureStorage.setMockInitialValues({
        'fishbowl_binding_v1': jsonEncode({
          'id': 'f1',
          'nonce': 'bound',
          'token': 'fbo_demo',
        }),
      });
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final archive = await db.exportAll();
      final now = DateTime.now();
      final old = await databaseFactoryFfi.openDatabase(
        '${root.path}/fishbowl_device_v1.db',
        options: OpenDatabaseOptions(
          version: 8,
          onCreate: (database, _) async {
            await IslandStore.create(database);
            // Reproduce the pre-v9 story schema. The other v9 upgrades have
            // separate tests and intentionally remain present here.
            await database.execute(
              'ALTER TABLE island_stories DROP COLUMN memory_fallback',
            );
            await database.execute(
              'ALTER TABLE island_stories DROP COLUMN memory_restore',
            );
            await database.execute(
              'ALTER TABLE island_stories DROP COLUMN memory_nonce',
            );
          },
        ),
      );
      final prior = IslandStore(open: () async => old);
      await prior.save('f1', {'id': 'f1'}, now);
      await prior.setEnabled('f1', true);
      await old.insert('island_stories', {
        'fish': 'f1',
        'rid': 'legacy',
        'kind': 'visit',
        'detail': '旧版活动窗记录',
        'at': 1,
        'shared': -1,
        'memory': 1,
      });
      await old.execute('ALTER TABLE island_decisions DROP COLUMN jy_check');
      await old.execute('DROP TABLE island_coin_entries');
      await old.execute('DROP TABLE island_coin_days');
      await old.execute('DROP TABLE island_coin_orders');
      await old.close();

      final island = IslandService.instance;
      final local = await island.store.db;
      addTearDown(local.close);
      expect(await local.getVersion(), 13);
      expect(await local.query('island_coin_entries'), isEmpty);
      expect(
        await local.query('island_decisions', columns: ['jy_check']),
        isEmpty,
      );
      expect(await local.query('island_coin_days'), isEmpty);
      expect(await local.query('island_coin_orders'), isEmpty);
      expect(await local.query('island_album_veto'), isEmpty);
      expect(
        await local.query(
          'island_album_inbox',
          columns: ['art_retry_at', 'art_checks'],
        ),
        isEmpty,
      );
      final retained = (await local.query('island_stories')).single;
      expect(retained['detail'], '旧版活动窗记录');
      expect(retained['memory_nonce'], '');
      expect(retained['memory_restore'], '');
      expect(retained['memory_fallback'], '');
      await island.synchronizeLineage(
        await db.getSetting('runtime_state_epoch_v1') ?? '',
      );
      final stories = IslandStories(db);
      await local.insert('island_stories', {
        'fish': 'f1',
        'rid': 'new',
        'kind': 'visit',
        'detail': '新认识的朋友带我逛书店。',
        'at': now.millisecondsSinceEpoch,
      });
      await stories.remember();
      final offered = (await stories.offer(now))!;
      final coordinator = SnapshotRestoreCoordinator(
        db,
        PortableCompanionStorage(),
        journal: SnapshotRestoreJournal(root),
      );
      final outcome = await coordinator.install(
        prepare: (_) async => SnapshotInstallPlan([]),
        commitDatabase: (runtime) =>
            db.importAll(archive, runtimeSettingOverrides: runtime),
      );
      expect(outcome.recoveryPending, false);
      final epoch = await db.getSetting('runtime_state_epoch_v1');
      expect(epoch, isNotEmpty);
      expect(
        (await local.query(
          'island_stories',
          where: "rid='new'",
        )).single['memory_restore'],
        epoch,
      );
      // Even before observeLineage, a previously chosen share must not fire.
      expect(await stories.offer(now), isNull);
      expect(
        await stories.share(offered, now, (await db.captureBrainWorkFence())!),
        isNull,
      );
      await island.synchronizeLineage(epoch!);
      await stories.remember();
      final main = await db.database;
      final repaired = await main.query(
        'memory_items',
        where: "source GLOB 'fishbowl:*'",
      );
      expect(repaired.single['source'], 'fishbowl:f1:new');
      expect(await stories.offer(now), isNull);
      expect(
        await main.query('messages', where: "id GLOB 'fishbowl:*'"),
        isEmpty,
      );
    },
  );
}
