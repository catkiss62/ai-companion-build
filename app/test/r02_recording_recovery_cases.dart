import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_service.dart';
import 'package:ai_companion_localfirst/features/singing/qq_singing_requests.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/singing_wave.dart';

class _RecordingPaths extends PathProviderPlatform {
  _RecordingPaths(this.root);
  final Directory root;

  @override
  Future<String> getTemporaryPath() async => '${root.path}/temp';
  @override
  Future<String> getApplicationSupportPath() async => '${root.path}/support';
}

void registerRecordingRecoveryCases() {
  late Directory root, support, cache, songs;
  late AppDatabase db;
  late PathProviderPlatform prior;
  late File wav;
  late SingingJob song;
  late String key;
  final bytes = testSingingWave(channels: 2);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('r02-recording-');
    prior = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _RecordingPaths(root);
    support = Directory('${root.path}/support');
    songs = await Directory('${support.path}/singing/songs').create(recursive: true);
    cache = await Directory('${root.path}/temp').create();
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('active_brain', '1');
    await db.setSetting('transfer_lock', '0');
    const request = 'r02-completed-take';
    const attempt = '00000000-0000-0000-0000-000000000001';
    final id = SingingJob.idForRequest(request);
    key = 'singing_record_v1:$id';
    wav = File('${songs.path}/$id.$attempt.wav');
    song = SingingJob(
      id: id, requestId: request, title: '回声', aCappella: false,
      createdAt: 100, scope: await db.getSetting(AppDatabase.videoRestoreScopeKey) ?? '',
      attempt: attempt, status: 'completed', durationMs: 100, outputPath: wav.path,
    );
  });
  tearDown(() async {
    PathProviderPlatform.instance = prior;
    await db.closeForTesting();
    await root.delete(recursive: true);
  });

  Future<SingingService> open() async {
    final result = SingingService(
      database: db, supportDirectory: () async => support,
      cacheDirectory: () async => cache,
    );
    await result.initialize();
    return result;
  }

  List<Map<String, String>> rows(SingingJob job) => [
    {'key': key, 'value': jsonEncode(job.toMap())},
  ];

  for (final (legacy, light) in [
    (true, true), (false, true), (true, false), (false, false),
  ]) {
    test('R02 recording survives ZIP B to A to B without leaking into A, legacy=$legacy, light=$light', () async {
      final backup = SnapshotService(db);
      await db.setSetting('transfer_lock', '1');
      final a = await backup.exportBackupBundle(lightweight: light);
      final emptyArchive = ZipDecoder().decodeBytes(await File(a.filePath).readAsBytes());
      expect(emptyArchive.files.where((e) => e.name.endsWith('.wav')), isEmpty);
      await wav.writeAsBytes(bytes, flush: true);
      if (!legacy) song = song.update(outputSha256: sha256.convert(bytes).toString());
      await db.setSetting(key, jsonEncode(song.toMap()));
      final b = await backup.exportBackupBundle(lightweight: light);
      final zip = ZipDecoder().decodeBytes(await File(b.filePath).readAsBytes());
      final recordings = zip.files.where((e) => e.name.endsWith('.wav'));
      if (light) {
        expect(recordings, isEmpty);
      } else {
        expect(recordings.single.name, 'songs/${sha256.convert(bytes)}.wav');
        expect(recordings.single.content, orderedEquals(bytes));
      }
      final menu = QqSingingRequests(db, supportDirectory: () async => support);
      await backup.restoreBackupBundle(a.filePath);
      final earlier = await open();
      try {
        expect(earlier.jobs, isEmpty);
        expect(earlier.forRequest(song.requestId), isNull);
        expect(await menu.playableMenu(), isEmpty);
        expect(await db.getSetting(key), isNull);
        expect(await wav.readAsBytes(), orderedEquals(bytes));
      } finally {
        earlier.dispose();
      }
      await backup.restoreBackupBundle(b.filePath);
      final later = await open();
      try {
        expect(later.byId(song.id)?.playable, isTrue);
        expect((await menu.playableMenu()).single.attempt, song.attempt);
        expect(await wav.readAsBytes(), orderedEquals(bytes));
        await db.setSetting('transfer_lock', '0');
        await later.deleteRecord(song.id);
        expect(await wav.exists(), isFalse);
        expect(await menu.playableMenu(), isEmpty);
      } finally {
        later.dispose();
      }
    });
  }

  test('R02 preview reads only matching local takes and detects altered PCM', () async {
    final current = song.update(outputSha256: sha256.convert(bytes).toString());
    Future<({int available, int missing})> inspect(SingingJob job) =>
        SingingService.inspectBackupRecordings(rows(job), supportDirectory: support);
    expect(await inspect(current), (available: 0, missing: 1));
    await wav.writeAsBytes(bytes);
    expect(await inspect(current), (available: 1, missing: 0));
    expect(await inspect(song), (available: 1, missing: 0));
    expect(await inspect(song.update(durationMs: 500)), (available: 0, missing: 1));
    expect(await inspect(song.update(attempt: '00000000-0000-0000-0000-000000000002')),
        (available: 0, missing: 1));
    expect(await inspect(song.update(status: 'running')), (available: 0, missing: 0));
    final changed = bytes.toList();
    changed.last ^= 1;
    await wav.writeAsBytes(changed, flush: true);
    expect(await inspect(current), (available: 0, missing: 1));
    expect(await db.getSetting(key), isNull);
    await db.setSetting(key, jsonEncode(current.toMap()));
    final menu = QqSingingRequests(db, supportDirectory: () async => support);
    expect(await menu.playableMenu(), isEmpty);
    expect(await wav.readAsBytes(), orderedEquals(changed));
  });

  test('R02 deleting an older failed card never deletes another snapshot take', () async {
    await wav.writeAsBytes(bytes);
    final old = song.update(status: 'failed', outputPath: '');
    await db.setSetting(key, jsonEncode(old.toMap()));
    final part = await File('${songs.path}/temporary.part').writeAsBytes(bytes);
    final earlier = await open();
    try {
      expect(earlier.jobs.single.playable, isFalse);
      expect(await part.exists(), isFalse);
      await earlier.deleteRecord(song.id);
      expect(await db.getSetting(key), isNull);
      expect(await wav.readAsBytes(), orderedEquals(bytes));
    } finally {
      earlier.dispose();
    }
  });
}
