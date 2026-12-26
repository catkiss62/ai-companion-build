import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/generated_image_library.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/generated_library');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AppDatabase db;
  late Directory root;
  late Database sql;
  late GeneratedImageLibrary library;
  final calls = <String>[];
  final originals = <String, List<int>>{};
  final copies = <String, List<int>>{};
  final fail = <String>{};

  setUp(() async {
    calls.clear();
    originals.clear();
    copies.clear();
    fail.clear();
    final old = PathProviderPlatform.instance;
    root = await Directory.systemTemp.createTemp('generated_library_');
    PathProviderPlatform.instance = _Paths(root.path);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
    library = GeneratedImageLibrary(db);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      final args = call.arguments as Map?;
      final id = args?['sha256'] as String?;
      switch (call.method) {
        case 'supported':
        case 'pickDirectory':
          return true;
        case 'ensure':
          if (fail.contains(id)) throw PlatformException(code: 'full');
          copies[id!] = await File(args!['path'] as String).readAsBytes();
          return 'content://media/external/downloads/$id';
        case 'verify':
          return copies[id] != null && sha256.convert(copies[id]!).toString() == id;
        case 'copyTo':
          if (!copies.containsKey(id)) return false;
          await File(args!['path'] as String).writeAsBytes(copies[id]!);
          return true;
        case 'remove':
          return copies.remove(id) != null;
        default:
          throw StateError(call.method);
      }
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      PathProviderPlatform.instance = old;
      await db.closeForTesting();
      await root.delete(recursive: true);
    });
  });

  Future<String> blob(int n) async {
    final bytes = [1, 2, 3, n];
    final id = sha256.convert(bytes).toString();
    originals[id] = bytes;
    final path = 'originals/$id.png';
    final file = File('${root.path}/media_blobs/$path');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    await sql.insert('media_blobs', {
      'id': id, 'original_path': path, 'thumbnail_path': path,
      'original_sha256': id, 'thumbnail_sha256': id,
      'mime_type': 'image/png', 'byte_size': bytes.length, 'created_at': n,
    });
    return id;
  }

  Future<void> album(String sha, {String source = 'generated_illustration',
      String state = 'saved'}) async {
    await sql.insert('companion_album_candidates', {
      'id': sha, 'source_kind': source, 'source_id': sha,
      'category': 'generated', 'lifecycle_state': state, 'content_sha256': sha,
      'blob_id': sha, 'created_at': 1, 'updated_at': 1,
    });
  }

  Future<void> message(String sha, {String role = 'assistant'}) async {
    await sql.insert('messages', {'id': sha, 'role': role, 'content': '画图', 'created_at': 1});
    await sql.insert('message_attachments', {
      'id': sha, 'message_id': sha, 'blob_id': sha,
      'original_path': 'media/originals/$sha.png',
      'thumbnail_path': 'media/originals/$sha.png',
      'kind': 'image', 'mime_type': 'image/png', 'byte_size': 4,
      'width': 1, 'height': 1, 'source': 'assistant_illustration:chat', 'created_at': 1,
    });
  }

  test('opt in, recover partial backfill, do not publish other or deleted images', () async {
    final chat = await blob(1);
    final drawing = await blob(2);
    final diary = await blob(3);
    final preview = await blob(4);
    await message(chat);
    await album(chat);
    await album(drawing);
    await db.setSetting('illustration_diary_media:sample', diary);
    await album(preview);
    await db.setSetting('generated_preview_v1:$preview', drawing);
    await album(await blob(5), source: 'fishbowl_photo');
    await album(await blob(6), state: 'deleted');
    await message(await blob(7), role: 'user');
    await db.setSetting('room_art_media:private', await blob(8));
    await album(await blob(9), state: 'soft_deleted');
    expect(await library.enabled, isFalse);
    expect((await library.sync()).total, 0);
    expect(calls, isEmpty);
    expect(await library.supported, isTrue);
    fail.add(chat);
    await library.setEnabled(true);
    expect(await library.sync(), (total: 3, saved: 2, failed: 1));
    expect(copies.keys, unorderedEquals([drawing, diary]));
    fail.clear();
    expect(await library.sync(), (total: 3, saved: 3, failed: 0));
    expect(copies.keys, unorderedEquals([chat, drawing, diary]));
    expect(calls.where((s) => s == 'ensure'), hasLength(4));
    copies.remove(chat);
    expect((await library.sync(verify: true)).failed, 1);
    expect(await library.verifyCopy(chat), isFalse);
    expect(copies, isNot(contains(chat)));
    expect(calls.where((s) => s == 'ensure'), hasLength(4));
    expect(await library.verifyCopy(drawing), isTrue);
    await library.setEnabled(false);
    expect(await library.verifyCopy(drawing), isFalse);
    expect(copies[drawing], originals[drawing]);
  });

  test('read permission alone restores exact bytes, never clobbers files or publishes', () async {
    final sha = await blob(10);
    final target = File('${root.path}/stage/restored.png');
    expect(await library.pickDirectory(), isTrue);
    expect(await library.copyOriginal(sha, target), isFalse);
    copies[sha] = [9];
    expect(await library.copyOriginal(sha, target), isFalse);
    expect(await target.exists(), isFalse);
    copies[sha] = originals[sha]!;
    expect(await library.copyOriginal(sha, target), isTrue);
    expect(await target.readAsBytes(), originals[sha]);
    await target.writeAsString('keep');
    expect(await library.copyOriginal(sha, target), isFalse);
    expect(await target.readAsString(), 'keep');
    expect(await library.hasCopy(sha), isFalse);
    expect(await library.enabled, isFalse);
    expect(calls, isNot(contains('ensure')));
    expect(await Directory('${root.path}/generated_library').list().toList(), isEmpty);
  });

  test('an explicit deletion protects all surviving owners and persists suppression', () async {
    final sha = await blob(11);
    await album(sha);
    await message(sha);
    await library.setEnabled(true);
    expect((await library.sync()).saved, 1);
    expect(await library.hasCopy(sha), isTrue);
    await db.deleteCompanionAlbumItem(sha);
    expect(await library.deleteIfUnreferenced(sha), contains('仍在使用'));
    await sql.delete('message_attachments');
    await db.setSetting('creative_media_v1:work:$sha', sha);
    expect(await library.deleteIfUnreferenced(sha), contains('仍在使用'));
    expect(calls, isNot(contains('remove')));
    await sql.delete('settings', where: 'key=?', whereArgs: ['creative_media_v1:work:$sha']);
    expect(await library.deleteIfUnreferenced(sha), contains('已同时删除'));
    expect(copies, isEmpty);
    expect(await library.hasCopy(sha), isFalse);
    await sql.update('companion_album_candidates', {'lifecycle_state': 'saved'});
    expect((await library.sync(verify: true)).total, 0);
    expect(copies, isEmpty);
    expect(calls.where((s) => s == 'remove'), hasLength(1));
  });
}
