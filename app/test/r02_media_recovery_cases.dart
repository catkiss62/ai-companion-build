import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/media_storage_optimizer.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_service.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Uses the portable snapshot suite's real DB, directories and native stub.
void registerR02MediaCases(
  AppDatabase Function() database,
  SnapshotService Function() snapshots,
  Directory Function() temporary,
  Future<void> Function() legacy,
) {
  final original = [1, 2, 3, 4];
  final alternate = [7, 8, 9];
  final id = sha256.convert(original).toString();

  Future<void> prepare(String mode) async {
    await legacy();
    if (mode == 'fresh') return;
    final service = snapshots();
    final source = await service.attachmentStorage.fileFor('originals/legacy.jpg');
    final preview = File(p.join(temporary().path, 'preexisting.png'));
    await preview.writeAsBytes(mode == 'same' ? original : alternate);
    await service.blobStorage.store(
      original: source, thumbnail: mode == 'original' ? source : preview,
      mimeType: 'image/jpeg', width: 2, height: 2, createdAt: DateTime(2026),
    );
  }

  Future<void> verify(List<int> expected) async {
    final db = database();
    final service = snapshots();
    final registered = (await db.mediaBlobById(id))!;
    final message = (await db.allMessageAttachments()).single;
    final album = (await db.allCompanionAlbumItemsForMediaMigration()).single;
    expect(message.blobId, id);
    expect(album.blobId, id);
    expect(message.originalPath, 'media/${registered.originalPath}');
    expect(album.originalPath, message.originalPath);
    expect(message.thumbnailPath, 'media/${registered.thumbnailPath}');
    expect(album.thumbnailPath, message.thumbnailPath);
    expect(album.originalContentSha256, id);
    expect(album.contentSha256, sha256.convert(expected).toString());
    expect(registered.thumbnailSha256, album.contentSha256);
    expect(registered.albumRefCount, 1);
    expect(registered.messageRefCount, 1);
    final full = await service.attachmentStorage.fileFor(message.originalPath);
    final thumb = await service.albumStorage.fileFor(album.thumbnailPath);
    expect(await full.readAsBytes(), original);
    expect(await thumb.readAsBytes(), expected);
  }

  for (final mode in ['fresh', 'same', 'different', 'original']) {
    test('R02 media chat and album survive ZIP with $mode preview', () async {
      await prepare(mode);
      final db = database();
      final service = snapshots();
      if (mode == 'original') {
        await (await db.database).update('companion_album_candidates',
            {'lifecycle_state': 'soft_deleted'}, where: 'id = ?', whereArgs: ['legacy-album']);
      }
      final result = await MediaStorageOptimizer(db: db).optimize();
      expect(result.migratedMessageReferences, 1);
      expect(result.migratedAlbumReferences, 1);
      final preview = mode == 'different' ? alternate : original;
      await verify(preview);
      final bundle = await service.exportBackupBundle();
      await service.inspectBundle(bundle.filePath);
      await service.restoreBackupBundle(bundle.filePath);
      await verify(preview);
    });
  }

  test('R02 media collision retains the second album entry and its legacy files', () async {
    await prepare('different');
    final db = database();
    final service = snapshots();
    final registered = (await db.mediaBlobById(id))!;
    await (await db.database).insert('companion_album_candidates', {
      'id': 'second', 'source_kind': 'fixture', 'source_id': 'second',
      'lifecycle_state': 'saved', 'created_at': 2, 'updated_at': 2,
      'original_path': 'media/${registered.originalPath}',
      'thumbnail_path': 'media/${registered.thumbnailPath}',
      'blob_id': id, 'original_content_sha256': id,
      'content_sha256': registered.thumbnailSha256,
    });
    final result = await MediaStorageOptimizer(db: db).optimize();
    expect(result.migratedMessageReferences, 1);
    expect(result.migratedAlbumReferences, 0);
    final rows = await db.allCompanionAlbumItemsForMediaMigration();
    expect(rows, hasLength(2));
    final retained = rows.singleWhere((row) => row.id == 'legacy-album');
    expect(retained.blobId, isEmpty);
    for (final path in [retained.originalPath, retained.thumbnailPath]) {
      expect(await (await service.albumStorage.fileFor(path)).readAsBytes(), original);
    }
    final bundle = await service.exportBackupBundle();
    await service.inspectBundle(bundle.filePath);
  });

  test('R02 media missing registered preview preserves legacy owners and files', () async {
    await prepare('different');
    final db = database();
    final service = snapshots();
    final registered = (await db.mediaBlobById(id))!;
    await (await service.blobStorage.fileFor(registered.thumbnailPath)).delete();
    await expectLater(MediaStorageOptimizer(db: db).optimize(), throwsStateError);
    expect((await db.allMessageAttachments()).single.blobId, isEmpty);
    expect((await db.allCompanionAlbumItemsForMediaMigration()).single.blobId, isEmpty);
    final file = await service.attachmentStorage.fileFor('originals/legacy.jpg');
    expect(await file.readAsBytes(), original);
  });

  test('R02 media fixes an old orphan preview in the copy only and rejects mixed originals', () async {
    await prepare('different');
    final db = database();
    final service = snapshots();
    await MediaStorageOptimizer(db: db).optimize();
    final bundle = await service.exportBackupBundle();
    final stale = 'media/thumbnails/$id.png';
    final initialZip = await File(bundle.filePath).readAsBytes();
    Future<File> oldZip({required bool mixed}) async {
      final zip = ZipDecoder().decodeBytes(initialZip);
      Map read(String path) => jsonDecode(
          utf8.decode(zip.findFile(path)!.content as List<int>)) as Map;
      final state = read('state.json');
      final tables = state['tables'] as Map;
      final message = (tables['message_attachments'] as List).single as Map;
      final album = (tables['companion_album_candidates'] as List).single as Map;
      message['thumbnail_path'] = stale;
      album['thumbnail_path'] = stale;
      album['content_sha256'] = id;
      if (mixed) message['original_path'] = 'media/originals/${sha256.convert(alternate)}.jpg';
      final bytes = utf8.encode(jsonEncode(state));
      final manifest = read('manifest.json');
      manifest['state_sha256'] = sha256.convert(bytes).toString();
      manifest['state_bytes'] = bytes.length;
      final meta = utf8.encode(jsonEncode(manifest));
      zip.addFile(ArchiveFile('state.json', bytes.length, bytes));
      zip.addFile(ArchiveFile('manifest.json', meta.length, meta));
      return File(p.join(temporary().path, 'old-$mixed.zip'))
          .writeAsBytes(ZipEncoder().encode(zip));
    }

    final bad = await oldZip(mixed: true);
    await expectLater(service.inspectBundle(bad.path), throwsFormatException);
    final old = await oldZip(mixed: false);
    final before = sha256.convert(await old.readAsBytes()).toString();
    await service.inspectBundle(old.path);
    await service.restoreBackupBundle(old.path);
    await verify(alternate);
    expect(sha256.convert(await old.readAsBytes()).toString(), before);

    final sql = await db.database;
    await sql.update('message_attachments', {'thumbnail_path': stale});
    await db.setSetting('transfer_lock', '1');
    final repaired = await service.exportBackupBundle();
    expect((await db.allMessageAttachments()).single.thumbnailPath, stale);
    await service.restoreBackupBundle(repaired.filePath);
    await verify(alternate);
    await sql.update('message_attachments', {'thumbnail_path': 'media/thumbnails/unknown.png'});
    await db.setSetting('transfer_lock', '1');
    await expectLater(service.exportBackupBundle(), throwsFormatException);
  });
}
