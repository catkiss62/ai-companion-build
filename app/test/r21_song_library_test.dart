import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/singing_wave.dart';

Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 500 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(done(), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  const channel = MethodChannel('ai_companion/song_library');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late AppDatabase db;
  late SingingService service;
  final shared = <String, List<int>>{};
  final reads = <String>[];
  final writes = <String>[];
  Future<void> Function()? beforeReturn;
  final wave = testSingingWave();
  final digest = sha256.convert(wave).toString();
  final other = testSingingWave()..[44] = 91;
  final alternate = sha256.convert(other).toString();

  SingingService open() => SingingService(
    database: db,
    supportDirectory: () async => root,
    cacheDirectory: () async => Directory('${root.path}/cache'),
  );

  File file(SingingJob card) =>
      File('${root.path}/singing/songs/${card.id}.${card.attempt}.wav');

  Future<SingingJob> add(int i, String hash, {bool legacyUpload = false}) async {
    final request = 'r21-song-$i';
    final card = SingingJob(
      id: SingingJob.idForRequest(request), requestId: request,
      attempt: '12345678-1234-4321-8123-123456789ab$i', scope: 'source',
      title: '同一首歌', aCappella: true, createdAt: 1700000000000 - i,
      status: 'completed', durationMs: 100, outputSha256: hash,
    );
    await db.setSetting('singing_record_v1:${card.id}', jsonEncode({
      ...card.toMap(),
      if (legacyUpload) 'cloudSha256': hash,
    }));
    return card;
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    shared.clear();
    reads.clear();
    writes.clear();
    beforeReturn = null;
    root = await Directory.systemTemp.createTemp('r21-songs');
    await Directory('${root.path}/singing/songs').create(recursive: true);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('active_brain', '1');
    service = open();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'supported' || call.method == 'pickDirectory') return true;
      final hash = call.arguments['sha256'] as String;
      final target = File(call.arguments['path'] as String);
      if (call.method == 'ensure') {
        writes.add(hash);
        final bytes = await target.readAsBytes();
        if (sha256.convert(bytes).toString() != hash) throw StateError('digest mismatch');
        shared[hash] = bytes;
        return 'content://songs/$hash';
      }
      if (call.method != 'copyTo') throw StateError('unexpected ${call.method}');
      reads.add(hash);
      if (!shared.containsKey(hash)) return false;
      await target.writeAsBytes(shared[hash]!);
      await beforeReturn?.call();
      return true;
    });
  });

  tearDown(() async {
    service.dispose();
    messenger.setMockMethodCallHandler(channel, null);
    await db.closeForTesting();
    await root.delete(recursive: true);
  });

  test('device opt-in, old/new snapshot switch, exact recovery and explicit deletion', () async {
    final empty = await db.exportAll();
    final card = await add(0, digest);
    await file(card).writeAsBytes(wave);
    await service.initialize();
    final library = service.library;
    expect(await library.enabled, isFalse);
    expect(await library.pickDirectory(), isTrue);
    expect(await library.enabled, isFalse);
    expect(writes, isEmpty);
    await library.setEnabled(true);
    expect(writes, [digest]);
    expect(service.byId(card.id)!.previouslyUploaded, isFalse);
    final current = await db.exportAll();
    expect(jsonEncode(current), isNot(contains('content://songs/')));
    expect(current['tables'] as Map, isNot(contains('device_song_library_v1')));
    await db.importAll(Map<String, dynamic>.from(empty));
    expect(await library.enabled, isTrue);
    expect(service.byId(card.id), isNull);
    expect(await file(card).exists(), isTrue);
    await file(card).delete();
    expect(reads, isEmpty);
    await db.importAll(Map<String, dynamic>.from(current));
    await _until(() => (service.byId(card.id)?.playable ?? false) && !library.busy);
    expect(reads, [digest]);
    expect(await file(card).readAsBytes(), wave);
    expect(service.byId(card.id)!.previouslyUploaded, isFalse);
    await db.setSetting('active_brain', '1');
    await service.deleteRecord(card.id);
    await library.sync();
    expect(service.byId(card.id), isNull);
    expect(await file(card).exists(), isFalse);
    expect(shared[digest], wave);
    expect(reads, [digest]);
  });

  test('cold cleanup leaves another engine’s live library staging file alone', () async {
    final card = await add(0, digest);
    final path = file(card).path;
    final live = await File('$path.${card.attempt}.local').writeAsBytes(wave);
    final stale = await File('$path.${card.id}.local').writeAsBytes(other);
    await stale.setLastModified(DateTime.now().subtract(const Duration(days: 1)));
    final orphan = await File('$path.partial.local').writeAsBytes(other);
    await service.initialize();
    expect(await live.readAsBytes(), wave);
    expect(await stale.exists(), isFalse);
    expect(await orphan.exists(), isFalse);
    expect(service.byId(card.id)!.playable, isFalse);
  });

  test('auto-backfills a new take on open, skips a saved one and repairs on demand', () async {
    await service.initialize();
    await service.library.setEnabled(true);
    service.dispose();
    final card = await add(0, digest);
    await file(card).writeAsBytes(wave);
    service = open();
    await service.initialize();
    await _until(() => writes.isNotEmpty && !service.library.busy);
    expect(writes, [digest]);
    shared.clear();
    await service.library.sync(automatic: true);
    expect(writes, [digest]);
    await service.library.sync();
    expect(shared[digest], wave);
    await service.library.setEnabled(false);
    await file(card).delete();
    await service.library.sync();
    expect(reads, isEmpty);
    expect(shared[digest], wave);
  });

  test('one corrupt WAV does not block a namesake with a legacy upload hint', () async {
    final bad = await add(0, digest);
    final good = await add(1, alternate, legacyUpload: true);
    final noKey = await add(2, '');
    shared[digest] = other;
    shared[alternate] = other;
    await service.initialize();
    await service.library.setEnabled(true);
    expect(reads, [digest, alternate]);
    expect(service.byId(bad.id)!.playable, isFalse);
    expect(service.byId(good.id)!.playable, isTrue);
    expect(service.byId(good.id)!.previouslyUploaded, isTrue);
    expect(service.byId(good.id)!.toMap(), isNot(contains('cloudSha256')));
    expect(service.byId(noKey.id)!.playable, isFalse);
    expect(await file(bad).exists(), isFalse);
    expect(await file(good).readAsBytes(), other);
    expect(await file(good).parent.list().length, 1);
  });

  test('only an existing private legacy take can establish a portable digest', () async {
    final card = await add(0, '');
    await file(card).writeAsBytes(wave);
    await service.initialize();
    await service.library.setEnabled(true);
    expect(writes, [digest]);
    final raw = await db.getSetting('singing_record_v1:${card.id}');
    expect(jsonDecode(raw!)['outputSha256'], digest);
    expect(service.byId(card.id)!.previouslyUploaded, isFalse);
    expect(service.library.message, contains('重新导出'));
  });

  for (final change in ['scope', 'delete', 'disable', 'conflict']) {
    test('late shared WAV cannot overwrite after $change', () async {
      final card = await add(0, digest);
      shared[digest] = wave;
      await service.initialize();
      var ran = false;
      beforeReturn = () async {
        switch (change) {
          case 'scope':
            await db.setSetting(AppDatabase.videoRestoreScopeKey, 'new-snapshot');
          case 'delete':
            await service.deleteRecord(card.id);
          case 'disable':
            await service.library.setEnabled(false);
          case 'conflict':
            await file(card).writeAsBytes(other);
        }
        ran = true;
      };
      await service.library.setEnabled(true);
      expect(ran, isTrue);
      expect(service.byId(card.id)?.playable, isNot(isTrue));
      final target = file(card);
      if (change == 'conflict') {
        expect(await target.readAsBytes(), other);
      } else {
        expect(await target.exists(), isFalse);
      }
      expect(await target.parent.list().where((f) => f.path.endsWith('.local')).isEmpty, isTrue);
    });
  }
}
