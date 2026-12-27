import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/stickers/sticker_pack_storage.dart';
import 'package:ai_companion_localfirst/core/storage/portable_companion_storage.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/sync/snapshot_service.dart';
import 'package:ai_companion_localfirst/features/singing/singing_service.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  // Preserve the legacy round trip, including an original take with no
  // portable digest and the optional WHL1 performance envelope.
  test('lightweight exports retain missing songs and recover locally after '
      'a late directory grant, with no credential lookup', () async {
    final root = await Directory.systemTemp.createTemp('r125-snapshot');
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    addTearDown(() async {
      PathProviderPlatform.instance = previous;
      await root.delete(recursive: true);
    });
    await Directory('${root.path}/temp').create();
    const retired = MethodChannel('little_whale/song_backup');
    const library = MethodChannel('ai_companion/song_library');
    const secret = 'mock-local-song-credential';
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final retiredCalls = <String>[];
    messenger.setMockMethodCallHandler(retired, (call) async {
      retiredCalls.add(call.method);
      return secret;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(retired, null));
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

    var granted = false;
    var valid = false;
    final reads = <String>[];
    messenger.setMockMethodCallHandler(library, (call) async {
      if (call.method == 'supported') return true;
      if (call.method == 'pickDirectory') {
        granted = true;
        return true;
      }
      final hash = call.arguments['sha256'] as String;
      if (call.method == 'verify') return granted && valid && hash == digest;
      if (call.method == 'copyTo') {
        if (!granted) return false;
        reads.add(hash);
        final out = File(call.arguments['path'] as String);
        final copy = Uint8List.fromList(bytes);
        if (!valid) copy[44] = 1;
        await out.writeAsBytes(copy);
        return true;
      }
      if (call.method == 'ensure') return 'content://songs/$hash';
      throw StateError('Unexpected ${call.method}');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(library, null));

    Future<SnapshotBundle> exportAndInspect({required bool hasLocal}) async {
      await db.setSetting('transfer_lock', '1');
      final bundle = await snapshots.exportBackupBundle(lightweight: true);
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
        expect(data, isNot(contains('cloudSha256')));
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
    final second = await exportAndInspect(hasLocal: false);
    expect((await snapshots.restoreBackupBundle(second.filePath))!.imported, isTrue);
    await db.setSetting('active_brain', '1');
    await db.setSetting('transfer_lock', '0');
    final service = SingingService(database: db);
    addTearDown(service.dispose);
    await service.initialize();
    final missing = service.jobs.single;
    expect(missing.id, id);
    expect(missing.attempt, attempt);
    expect(missing.semitones, 4);
    expect(missing.status, 'completed');
    expect(missing.playable, isFalse);
    expect(missing.outputSha256, digest);
    expect(reads, isEmpty);

    expect(await service.library.pickDirectory(), isTrue);
    await service.library.setEnabled(true);
    expect(reads, contains(digest));
    expect(service.jobs.single.playable, isFalse);
    expect(await file.exists(), isFalse);
    valid = true;
    await service.library.sync();
    expect(service.jobs.single.playable, isTrue);
    expect(await file.readAsBytes(), bytes);
    expect(await file.parent.list().where((e) => e.path.endsWith('.local')).length, 0);
    expect(retiredCalls, isEmpty);
  });
}
