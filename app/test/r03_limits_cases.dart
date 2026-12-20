import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/qq_archive_schema.dart';
import 'package:ai_companion_localfirst/core/storage/media_storage_optimizer.dart';
import 'package:ai_companion_localfirst/core/storage/snapshot_state_decoder.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_archive_limits.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// The count checks must run before walking or allocating huge row sets.
class _LengthsOnly extends ListBase<Object?> {
  _LengthsOnly(this.rows);
  final int rows;
  @override
  int get length => rows;
  @override
  set length(int value) => throw UnsupportedError('read only');
  @override
  Object? operator [](int index) => throw StateError('unexpected row read');
  @override
  void operator []=(int index, Object? value) => throw UnsupportedError('read only');
}

void registerR03LimitsCases(
  AppDatabase Function() database,
  SnapshotService Function() snapshots,
  Directory Function() temporary,
  Future<void> Function() legacy,
) {
  const limits = SnapshotArchiveLimits();
  const hash = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

  for (final pairs in [3000, 3400]) {
    test('R03 manifest with $pairs pairs and shared references fits before copying', () async {
      final files = <String, String>{};
      for (var i = 0; i < pairs; i++) {
        final id = i.toRadixString(16).padLeft(64, '0');
        files['originals/$id.jpg'] = id;
        files['thumbnails/$id.png'] = id;
      }
      final paths = {...files.keys, ...files.keys};
      final legacyPaths = ['a"b', '中文🙂/icon.jpg'];
      final attachments = <String, String>{};
      final media = <String, String>{};
      final header = {
        'media_files': media,
        'attachment_files': attachments,
        'album_files': <String, String>{},
        'portable_files': {'one': hash},
        'missing_album_files': ['missing'],
      };
      final groups = <Iterable<String>>[paths, legacyPaths, const <String>[]];
      final estimate = limits.projectManifestBytes(header, groups);
      expect(paths.length, 2 * pairs);
      expect(SnapshotArchiveLimits(maxManifestBytes: estimate)
          .projectManifestBytes(header, groups), estimate);
      expect(() => SnapshotArchiveLimits(maxManifestBytes: estimate - 1)
          .projectManifestBytes(header, groups), throwsFormatException);
      attachments.addAll({for (final name in legacyPaths) name: hash});
      media.addAll(files);
      expect(estimate, JsonUtf8Encoder().convert(header).length);
      if (pairs == 3400) {
        final oldBytes = utf8.encode(
            const JsonEncoder.withIndent('  ').convert({'media_files': files}));
        expect(oldBytes.length, greaterThan(1024 * 1024));
        limits.validateManifestBytes(oldBytes.length);
        final original = await File(p.join(temporary().path, 'original.json'))
            .writeAsBytes(oldBytes);
        final decoded = await decodeSnapshotManifest(original.path,
            maxBytes: limits.maxManifestBytes, declaredBytes: oldBytes.length);
        expect(decoded['media_files'], hasLength(6800));
        await expectLater(decodeSnapshotManifest(original.path,
            maxBytes: oldBytes.length - 1, declaredBytes: oldBytes.length), throwsFormatException);
      }
    });
  }

  test('R03 manifest stays bounded on both sides of the 32 MiB boundary', () {
    const limit = 32 * 1024 * 1024;
    expect(limits.maxManifestBytes, limit);
    for (final size in [limit - 1, limit, limit + 1]) {
      void check() => limits.validatePayload(
        stateBytes: 1, manifestBytes: size, bundledFileBytes: 1,
        expandedBytes: size + 2, entryCount: 3,
      );
      if (size > limit) {
        expect(check, throwsFormatException);
      } else {
        check();
      }
    }
  });

  test('R03 QQ admits receipts and image rows without lifting the ingress threshold', () {
    final raw = <String, dynamic>{
      for (final table in QqArchiveSchema.tables) table: <Object?>[],
    };
    void check() => QqArchiveSchema.validatePortableCapacity(raw, version: 67);
    expect(QqArchiveSchema.ingressArchiveThreshold, 250000);
    for (final count in [249999, 250000, 250001, 250002, 250003]) {
      raw['qq_archive'] = _LengthsOnly(count);
      check();
    }
    raw['qq_archive'] = _LengthsOnly(31251);
    raw['qq_images'] = _LengthsOnly(31251 * 8);
    check();
    for (final table in ['qq_archive', 'qq_images', 'qq_notes']) {
      final limit = QqArchiveSchema.portableRowLimit(table);
      raw[table] = _LengthsOnly(limit);
      check();
      raw[table] = _LengthsOnly(limit + 1);
      expect(check, throwsA(isA<FormatException>()
          .having((e) => e.message, 'partition', contains(table))));
      raw[table] = <Object?>[];
    }
    raw.remove('qq_reply_tasks');
    expect(check, throwsFormatException);
    QqArchiveSchema.validatePortableCapacity(raw, version: 66);
    QqArchiveSchema.validatePortableCapacity(const {}, version: 61);
    // Row capacity alone never authorizes unverified records.
    raw['qq_reply_tasks'] = <Object?>[];
    raw['qq_images'] = [{'id': 'invalid'}];
    check();
    expect(() => QqArchiveSchema.validate(raw, version: 67), throwsFormatException);
  });

  test('R03 equal-length damage blocks export without changing original bindings', () async {
    await legacy();
    final db = database();
    final service = snapshots();
    await MediaStorageOptimizer(db: db).optimize();
    final registered = (await db.allMediaBlobs()).first;
    final original = await service.blobStorage.fileFor(registered.originalPath);
    final good = await original.readAsBytes();
    final changed = good.toList();
    changed[0] ^= 1;
    await original.writeAsBytes(changed, flush: true);
    await expectLater(service.exportBackupBundle(), throwsFormatException);
    expect(await original.readAsBytes(), orderedEquals(changed));
    expect((await db.allMediaBlobs()).first.originalSha256, registered.originalSha256);
    expect(await Directory(p.join(temporary().path, 'temp')).list().toList(), isEmpty);
    await original.writeAsBytes(good, flush: true);
    final ok = await service.exportBackupBundle();
    expect((await service.inspectBundle(ok.filePath)).missingLegacyMediaFiles, 0);
  });
}
