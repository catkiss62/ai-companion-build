import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_restore_coordinator.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_service.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_space_guard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void registerR03SpaceCases(
  AppDatabase Function() database,
  SnapshotService Function() snapshots,
  Directory Function() temporary,
  Future<void> Function() fixture,
) {
  SnapshotService withProbe(Future<int?> Function() probe) => SnapshotService(
    database(),
    portableStorage: snapshots().portableStorage,
    spaceGuard: SnapshotSpaceGuard(availableBytes: probe),
  );

  Matcher full(String stage) => throwsA(
    isA<FileSystemException>().having((e) => e.message, 'stage', contains(stage)),
  );

  Future<String> migratePack() async {
    final files = snapshots().blobStorage.stickerFiles;
    final pack = Directory(p.join((await files.packRoot).path, 'fixture-pack'));
    await files.migrate(pack, ['memes/1.png']);
    return (await files.ownedOriginals()).single;
  }

  test('R03 exact space fits, one byte short fails and unknown is not zero', () async {
    var free = SnapshotSpaceGuard.reserve + 123;
    final guard = SnapshotSpaceGuard(availableBytes: () async => free);
    await guard.requireRoom('恢复', 123);
    free--;
    await expectLater(guard.requireRoom('恢复', 123), full('恢复'));
    free = 0;
    await expectLater(guard.requireRoom('恢复', 1), full('恢复'));
    final unavailable = withProbe(() async => null);
    final saved = await unavailable.exportBackupBundle();
    expect((await unavailable.inspectBundle(saved.filePath)).isBackup, isTrue);
  });

  for (final step in [1, 2]) {
    test('R03 export rejects low space at step $step and can retry', () async {
      await fixture();
      var reads = 0;
      final service = withProbe(() async => ++reads == step ? 0 : null);
      await expectLater(service.exportBackupBundle(), full(step == 1 ? '生成备份' : '压缩备份'));
      expect(reads, step);
      final temp = Directory(p.join(temporary().path, 'temp'));
      expect(await temp.list().where((entry) =>
          p.basename(entry.path).startsWith('companion_snapshot_work_') ||
          entry.path.endsWith('.zip')).isEmpty, isTrue);
      final retry = await service.exportBackupBundle();
      expect(await File(retry.filePath).exists(), isTrue);
    });

    test('R03 restore rejects low space at step $step before replacing files', () async {
      await fixture();
      final db = database();
      final saved = await snapshots().exportBackupBundle();
      final original = await snapshots().blobStorage.fileFor(await migratePack());
      final before = await original.readAsBytes();
      await db.setSetting('caicai_jev_motion', '1');
      var reads = 0;
      final service = withProbe(() async => ++reads == step ? 0 : null);
      final stages = <String>[];
      await expectLater(service.restoreBackupBundle(saved.filePath, onStage: (stage) async {
        stages.add(stage);
      }), full(step == 1 ? '解压备份' : '准备恢复'));
      expect(reads, step);
      expect(stages, isNot(contains('attachments')));
      expect(stages, isNot(contains('journal')));
      expect(await db.getSetting('caicai_jev_motion'), '1');
      expect(await db.getSetting(SnapshotRestoreCoordinator.pendingKey) ?? '', '');
      expect(await original.readAsBytes(), orderedEquals(before));
      expect(await File(saved.filePath).exists(), isTrue);
      final temp = Directory(p.join(temporary().path, 'temp'));
      expect(await temp.list().where((entry) =>
          p.basename(entry.path).startsWith('companion_import_')).isEmpty, isTrue);
    });
  }

  test('R03 pack-only originals go straight to stage, never the extracted ZIP', () async {
    await fixture();
    final store = snapshots().blobStorage;
    final path = await migratePack();
    final source = await store.fileFor(path);
    final bytes = await source.readAsBytes();
    expect(await store.localSnapshotExtras({}), (bytes: bytes.length, files: 1));
    expect(await store.localSnapshotExtras({path}), (bytes: 0, files: 0));
    final extracted = await Directory(p.join(temporary().path, 'extracted')).create();
    final swap = await store.prepareSnapshotInstall(
      extractedMedia: extracted, expectedPaths: const [], snapshotId: 'test-only',
    );
    expect(await extracted.list().isEmpty, isTrue);
    final staged = File(p.join(swap.stagedDirectory.path, path));
    expect(await staged.readAsBytes(), orderedEquals(bytes));
    await swap.rollback();
    expect(await swap.stagedDirectory.exists(), isFalse);
    expect(await source.readAsBytes(), orderedEquals(bytes));
    await source.writeAsBytes([1, 2, 3]);
    await expectLater(store.prepareSnapshotInstall(
      extractedMedia: extracted, expectedPaths: const [], snapshotId: 'test-corrupt',
    ), full('本机表情原图'));
    expect(await source.readAsBytes(), [1, 2, 3]);
    expect(await extracted.list().isEmpty, isTrue);
  });
}
