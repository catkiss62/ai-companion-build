import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const revision = AppDatabase.singingAuthorityRevisionKey;
  late AppDatabase db;

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() => db.closeForTesting());

  test(
    'brief owned freezes and manual standby permanently retire old singing work',
    () async {
      expect(await db.getSetting(revision), isNull);
      final first = (await db.captureBrainWorkFence(settingKeys: [revision]))!;
      final freeze = await db.acquireTransferFreeze(purpose: 'backup_export');
      expect(await db.releaseTransferFreeze(freeze), isTrue);
      expect(
        await db.setSettingsAtomically({
          'song_test': 'stale',
        }, workFence: first),
        isFalse,
      );

      final second = (await db.captureBrainWorkFence(settingKeys: [revision]))!;
      await db.setSetting('active_brain', '0');
      final offlineRevision = await db.getSetting(revision);
      await db.setSetting('active_brain', '0');
      expect(await db.getSetting(revision), offlineRevision);
      await db.setSetting('active_brain', '1');
      expect(
        await db.setSettingsAtomically({
          'song_test': 'stale',
        }, workFence: second),
        isFalse,
      );
      final current = (await db.captureBrainWorkFence(
        settingKeys: [revision],
      ))!;
      expect(
        await db.setSettingsAtomically({
          'song_test': 'current',
        }, workFence: current),
        isTrue,
      );
    },
  );

  test(
    'atomic and legacy freezes invalidate only successful state changes',
    () async {
      final initial = (await db.captureBrainWorkFence(
        settingKeys: [revision],
      ))!;
      expect(
        await db.setSettingsAtomically(
          {'transfer_lock': '1'},
          expectedSettings: {'active_brain': '0'},
        ),
        isFalse,
      );
      expect(
        await db.setSettingsAtomically({'song_test': 'ok'}, workFence: initial),
        isTrue,
      );
      await db.setSetting('transfer_lock', '1');
      await db.setSetting('transfer_lock', '0');
      expect(
        await db.setSettingsAtomically({
          'song_test': 'stale',
        }, workFence: initial),
        isFalse,
      );
      final next = (await db.captureBrainWorkFence(settingKeys: [revision]))!;
      expect(await db.setSettingsAtomically({'transfer_lock': '1'}), isTrue);
      expect(await db.setSettingsAtomically({'transfer_lock': '0'}), isTrue);
      expect(
        await db.setSettingsAtomically({'song_test': 'stale'}, workFence: next),
        isFalse,
      );
    },
  );

  test(
    'singing authority belongs to the local installation, never to the archive',
    () async {
      await db.setSetting('active_brain', '0');
      await db.setSetting('active_brain', '1');
      expect(await db.getSetting(revision), isNotEmpty);
      final backup = await db.exportAll();
      final tables = backup['tables'] as Map;
      final settings = tables['settings'] as List;
      expect(settings.where((row) => row['key'] == revision), isEmpty);
      tables['settings'] = [
        ...settings,
        {'key': revision, 'value': 'source-device'},
      ];
      final before = (await db.captureBrainWorkFence(settingKeys: [revision]))!;
      await db.importAll(backup);
      expect(await db.getSetting(revision), isNot('source-device'));
      expect(
        await db.setSettingsAtomically({
          'song_test': 'stale',
        }, workFence: before),
        isFalse,
      );
    },
  );
}
