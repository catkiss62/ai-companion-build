import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/stickers/sticker_pack_storage.dart';
import 'package:ai_companion_localfirst/core/storage/portable_companion_storage.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_service.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:ai_companion_localfirst/features/singing/song_cloud_store.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/singing_wave.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getTemporaryPath() async => '${root.path}/temp';
  @override
  Future<String?> getApplicationSupportPath() async => '${root.path}/support';
}

// 100 ms, five 20 ms vocal samples, one RIFF alignment byte.
Uint8List _wave() {
  final bytes = Uint8List.fromList([
    ...testSingingWave(),
    ...ascii.encode('whl1'),
    13, 0, 0, 0,
    244, 1, 0, 0,
    10, 0, 0, 0,
    0, 32, 100, 255, 120, 0,
  ]);
  ByteData.sublistView(bytes).setUint32(4, bytes.length - 8, Endian.little);
  return bytes;
}

class _Cloud implements SongCloudStore {
  final calls = <String>[];
  final uploads = <String>[];
  String? broken;
  bool denied = false;
  void _check(String digest) {
    if (denied) throw const SongCloudFailure('权限不足');
    if (digest == broken) {
      throw const SongCloudFailure('云端校验失败', invalidRecording: true);
    }
  }

  Future<void> Function()? beforePublish;
  @override
  Future<void> download(String digest, File destination) async {
    calls.add(digest);
    _check(digest);
    final bytes = _wave();
    // Same valid header and duration, wrong audio on the first request.
    if (calls.length == 1) bytes[44] = 1;
    await destination.writeAsBytes(bytes);
    await beforePublish?.call();
  }

  @override
  Future<void> check() async {}
  @override
  void close() {}
  @override
  Future<void> upload(String digest, File source) async {
    expect(digest, sha256.convert(await source.readAsBytes()).toString());
    uploads.add(digest);
    _check(digest);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('a bad remote asset cannot block later takes or mark a duplicate as '
      'backed up, and a verified legacy download survives restart', () async {
    final root = await Directory.systemTemp.createTemp('r125-batch');
    addTearDown(() => root.delete(recursive: true));
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    await db.setSetting('active_brain', '1');
    const channel = MethodChannel('little_whale/song_backup');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async =>
        call.method == 'readToken' ? 'mock-local-song-credential' : true);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final cloud = _Cloud();
    SingingService open() => SingingService(
      database: db, cloudStore: (_) => cloud,
      supportDirectory: () async => root,
      cacheDirectory: () async => Directory('${root.path}/cache'),
    );
    final bad = _wave()..[44] = 5;
    final broken = sha256.convert(bad).toString();
    final good = sha256.convert(_wave()).toString();
    cloud.broken = broken;
    final dir = await Directory('${root.path}/singing/songs').create(recursive: true);
    final rows = <SingingJob>[];
    for (var i = 0; i < 3; i++) {
      final request = 'r125-batch-$i';
      final card = SingingJob(
        id: SingingJob.idForRequest(request), requestId: request,
        attempt: '12345678-1234-4321-8123-123456789ab$i', scope: 'source',
        title: 'Take', aCappella: true, createdAt: 1700000000000 - i,
        status: 'completed', durationMs: 100, outputSha256: i < 2 ? broken : good,
      );
      rows.add(card);
      await db.setSetting('singing_record_v1:${card.id}', jsonEncode(card.toMap()));
      await File('${dir.path}/${card.id}.${card.attempt}.wav')
          .writeAsBytes(i < 2 ? bad : _wave());
    }
    final source = open();
    try {
      await source.initialize();
      cloud.denied = true;
      expect(await source.cloud.uploadAll(), contains('权限不足'));
      expect(cloud.uploads, [broken]);
      cloud.denied = false;
      cloud.uploads.clear();
      expect(await source.cloud.uploadPending(), contains('2 首录音校验失败'));
      expect(cloud.uploads, [broken, broken, good]);
      expect(source.jobs.map((j) => j.backedUp), [false, false, true]);
      for (final job in source.jobs) {
        await File(job.outputPath).delete();
      }
    } finally {
      source.dispose();
    }
    // Simulate the older snapshot exported before the successful upload.
    final key = 'singing_record_v1:${rows.last.id}';
    await db.setSetting(key, jsonEncode(rows.last.toMap()));
    final restored = open();
    try {
      await restored.initialize();
      expect(restored.jobs.last.backedUp, isFalse);
      expect(await restored.cloud.downloadAll(), contains('2 首录音校验失败'));
      expect(cloud.calls, [broken, broken, good]);
      expect(restored.jobs.map((j) => j.playable), [false, false, true]);
      expect(jsonDecode((await db.getSetting(key))!)['cloudSha256'], good);
    } finally {
      restored.dispose();
    }
    final reopened = open();
    addTearDown(reopened.dispose);
    await reopened.initialize();
    expect(reopened.jobs.last.backedUp, isTrue);
    expect(reopened.jobs.last.playable, isTrue);
    expect(await File(reopened.jobs.last.outputPath).readAsBytes(), orderedEquals(_wave()));
  });

  test('R12.5 restore a missing take, re-export, reject a wrong WAV and '
      'recover the original recording with its performance data', () async {
    final root = await Directory.systemTemp.createTemp('r125-snapshot');
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    addTearDown(() async {
      PathProviderPlatform.instance = previous;
      await root.delete(recursive: true);
    });
    await Directory('${root.path}/temp').create();
    const channel = MethodChannel('little_whale/song_backup');
    const secret = 'mock-local-song-credential';
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    bool automatic = false, wifi = false;
    messenger.setMockMethodCallHandler(channel, (call) async => switch (call.method) {
      'readToken' => secret,
      'auto' => automatic,
      'wifi' => wifi,
      'wifiOnly' || 'online' => true,
      _ => null,
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    FlutterSecureStorage.setMockInitialValues({});
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final snapshots = SnapshotService(db, portableStorage: PortableCompanionStorage(
      secure: SecureConfig.forTesting(const FlutterSecureStorage()),
      stickers: StickerPackStorage(db: db),
    ));
    final bytes = _wave();
    final digest = sha256.convert(bytes).toString();
    const request = 'r125-snapshot-song';
    final id = SingingJob.idForRequest(request);
    const attempt = '12345678-1234-4321-8123-123456789abc';
    final file = File('${root.path}/support/singing/songs/$id.$attempt.wav');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    final song = SingingJob(
      id: id,
      requestId: request,
      attempt: attempt,
      scope: 'source',
      createdAt: 1700000000000,
      title: 'Test take',
      pitchMode: 'shift:4',
      aCappella: true,
      status: 'completed',
      stage: '已完成',
      durationMs: 100,
      outputPath: file.path,
      // A locally available legacy recording has no digest yet.
    );
    final key = 'singing_record_v1:$id';
    await db.setSetting('active_brain', '1');
    await db.setSetting(key, jsonEncode(song.toMap()));

    final cloud = _Cloud();
    final original = SingingService(database: db, cloudStore: (_) => cloud);
    try {
      await original.initialize();
      expect(original.jobs.single.hasRecordingKey, isFalse);
      await original.cloud.uploadPending();
      expect(cloud.uploads, isEmpty);
      automatic = true;
      await original.cloud.uploadPending();
      expect(cloud.uploads, isEmpty);
      wifi = true;
      final first = original.cloud.uploadPending();
      final duplicate = original.cloud.uploadAll();
      await Future.wait([first, duplicate]);
      expect(cloud.uploads, [digest]);
      expect(original.jobs.single.backedUp, isTrue);
      await original.cloud.uploadPending();
      expect(cloud.uploads, [digest]);
      automatic = false;
    } finally {
      original.dispose();
    }

    Future<SnapshotBundle> exportAndInspect({required bool hasLocal}) async {
      await db.setSetting('transfer_lock', '1');
      final bundle = await snapshots.exportBackupBundle();
      final zip = ZipDecoder().decodeBytes(await File(bundle.filePath).readAsBytes());
      expect(zip.files.any((f) => f.name.endsWith('.wav')), isFalse);
      final state = utf8.decode(zip.findFile('state.json')!.content as List<int>);
      expect(state, isNot(contains(secret)));
      expect(state, isNot(contains(base64Encode(bytes))));
      var inspected = false;
      await snapshots.inspectBundle(bundle.filePath, onLocalFiles: (_, rows) async {
        final local = await SingingService.inspectBackupRecordings(rows);
        expect(local.available, hasLocal ? 1 : 0);
        expect(local.missing, hasLocal ? 0 : 1);
        final row = rows.single as Map;
        expect(row['key'], key);
        final data = jsonDecode(row['value'] as String) as Map;
        expect(data['attempt'], attempt);
        expect(data['status'], 'completed');
        expect(data['outputSha256'], digest);
        expect(data['cloudSha256'], digest);
        inspected = true;
      });
      expect(inspected, isTrue);
      return bundle;
    }

    final bundle = await exportAndInspect(hasLocal: true);
    await file.delete();
    await db.setSetting(key, '{}');
    final result = await snapshots.restoreBackupBundle(bundle.filePath);
    expect(result!.imported, isTrue);
    expect(await file.exists(), isFalse);
    final service = SingingService(database: db, cloudStore: (_) => cloud);
    addTearDown(service.dispose);
    await service.initialize();
    final missing = service.jobs.single;
    expect(missing.id, id);
    expect(missing.attempt, attempt);
    expect(missing.semitones, 4);
    expect(missing.status, 'completed');
    expect(missing.playable, isFalse);
    expect(missing.cloudSha256, digest);
    expect(cloud.calls, isEmpty);
    final second = await exportAndInspect(hasLocal: false);
    final reloaded = await snapshots.restoreBackupBundle(second.filePath);
    expect(reloaded!.imported, isTrue);
    for (var i = 0; i < 100 && service.jobs.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(service.jobs.single.backedUp, isTrue);
    await db.setSetting('transfer_lock', '0');

    await service.cloud.download(service.jobs.single);
    expect(cloud.calls, [digest]);
    expect(await file.exists(), isFalse);
    expect(service.jobs.single.playable, isFalse);
    expect(service.jobs.single.outputSha256, digest);
    await service.cloud.downloadAll();
    expect(cloud.calls, [digest, digest]);
    final ready = service.jobs.single;
    expect(ready.playable, isTrue);
    await service.cloud.downloadAll();
    expect(cloud.calls, [digest, digest]);
    expect(cloud.uploads, [digest]);
    expect(ready.outputPath, file.path);
    expect(await file.readAsBytes(), orderedEquals(bytes));
    expect(await SingingService.recordingDuration(file, ready, refreshDigest: true), 100);

    // Stale in-memory card cannot recreate a song removed by a different engine.
    await file.delete();
    cloud.beforePublish = () async { await db.setSetting(key, '{}'); };
    await service.cloud.download(ready);
    expect(cloud.calls.length, 3);
    expect(await file.exists(), isFalse);
    expect(await file.parent.list().where((e) => e.path.endsWith('.download')).isEmpty, isTrue);
  });
}
