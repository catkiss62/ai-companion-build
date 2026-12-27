import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';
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
  final repairedUris = <String, String>{};
  final repairErrors = <String, String>{};
  final fail = <String>{};
  bool switchOnCopy = false;
  Future<void> Function()? beforeCopy;

  setUp(() async {
    calls.clear();
    originals.clear();
    copies.clear();
    repairedUris.clear();
    repairErrors.clear();
    fail.clear();
    switchOnCopy = false;
    beforeCopy = null;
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
        case 'repair':
          final sha = id!;
          final error = repairErrors[sha];
          if (error != null) throw PlatformException(code: error, message: '/private/path');
          if (fail.contains(sha)) throw PlatformException(code: 'access_denied');
          final prior = copies[sha];
          if (prior != null && sha256.convert(prior).toString() == sha) {
            return {
              'uri': repairedUris[sha] ?? 'content://media/external/downloads/$sha',
              'created': false,
            };
          }
          final bytes = await File(args!['path'] as String).readAsBytes();
          if (sha256.convert(bytes).toString() != sha) throw PlatformException(code: 'invalid');
          copies[sha] = bytes;
          final uri = 'content://media/external/downloads/$sha-${calls.length}';
          repairedUris[sha] = uri;
          return {'uri': uri, 'created': true};
        case 'verify':
          return copies[id] != null && sha256.convert(copies[id]!).toString() == id;
        case 'copyTo':
          await beforeCopy?.call();
          if (switchOnCopy) await db.setSetting('runtime_state_epoch_v1', 'new-state');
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
      String state = 'saved', int nsfw = 0, String? legacy}) async {
    await sql.insert('companion_album_candidates', {
      'id': sha, 'source_kind': source, 'source_id': sha,
      'category': 'generated', 'lifecycle_state': state, 'content_sha256': sha,
      'blob_id': legacy == null ? sha : '', 'created_at': 1, 'updated_at': 1,
      'original_content_sha256': sha, 'original_status': 'stored', 'nsfw': nsfw,
      'original_path': legacy ?? 'media/originals/$sha.png',
    });
  }

  Future<void> message(String sha, {String role = 'assistant', bool legacy = false}) async {
    await sql.insert('messages', {'id': sha, 'role': role, 'content': '画图', 'created_at': 1});
    await sql.insert('message_attachments', {
      'id': sha, 'message_id': sha, 'blob_id': legacy ? '' : sha,
      'original_path': legacy ? 'originals/old.gif' : 'media/originals/$sha.png',
      'thumbnail_path': legacy ? 'thumbnails/old.png' : 'media/originals/$sha.png',
      'kind': 'image', 'mime_type': 'image/png', 'byte_size': 4,
      'width': 1, 'height': 1, 'source': legacy ? 'file' : 'assistant_illustration:chat', 'created_at': 1,
    });
  }

  final originalPng = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAgAAAAACCAAAAAALRDsEAAAAFUlEQVR4nGNYOQpGNGAYaAeMgoEFAPdYpB8AjDj+AAAAAElFTkSuQmCC',
  );
  final original = sha256.convert(originalPng).toString();
  Future<String> previewOnly({String source = 'user_requested_web'}) async {
    final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAQAAAAABCAAAAAAUMi+rAAAADElEQVR4nGNYOcIBANptqQFD1Q1iAAAAAElFTkSuQmCC',
    );
    final id = sha256.convert(bytes).toString();
    final path = 'originals/$id.png';
    final file = File('${root.path}/media_blobs/$path');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    await sql.insert('media_blobs', {
      'id': id, 'original_path': path, 'thumbnail_path': path,
      'original_sha256': id, 'thumbnail_sha256': id, 'mime_type': 'image/png',
      'byte_size': bytes.length, 'width': 256, 'height': 1, 'created_at': 1,
    });
    await db.setSetting('generated_preview_v1:$id', original);
    await album(id, source: source);
    await sql.update('companion_album_candidates', {
      'thumbnail_path': 'media/$path', 'user_comment': 'keep',
    }, where: 'id=?', whereArgs: [id]);
    return id;
  }

  Future<String> collectedChatPreview() async {
    final preview = await previewOnly(source: 'user_message');
    final blob = (await db.mediaBlobById(preview))!;
    await sql.update('companion_album_candidates', {
      'source_id': 'photo-gallery', 'original_mime_type': blob.mimeType,
      'original_byte_size': blob.byteSize, 'width': blob.width, 'height': blob.height,
    }, where: 'id=?', whereArgs: [preview]);
    for (final source in ['gallery', 'camera']) {
      await sql.insert('messages', {
        'id': 'msg-$source', 'role': 'user', 'content': '', 'created_at': 1,
      });
      await sql.insert('message_attachments', {
        'id': 'photo-$source', 'message_id': 'msg-$source', 'source': source,
        'kind': 'image', 'blob_id': preview, 'mime_type': blob.mimeType,
        'original_path': 'media/${blob.originalPath}', 'thumbnail_path': 'media/${blob.thumbnailPath}',
        'byte_size': blob.byteSize, 'width': blob.width, 'height': blob.height, 'created_at': 1,
      });
    }
    copies[original] = originalPng;
    return preview;
  }

  test('R26.5.2 a new read grant restores the album and both chat photos exactly once', () async {
    final preview = await collectedChatPreview();
    final file = File('${root.path}/media_blobs/originals/$preview.png');
    beforeCopy = () async => throw PlatformException(code: 'image_library_access');
    expect(await library.checkAndRecover(), (copies: null, found: 0, missing: 1));
    expect(calls, contains('copyTo'));
    expect(sha256.convert(await file.readAsBytes()).toString(), preview);
    expect(await db.getSetting('generated_preview_v1:$preview'), original);
    expect((await sql.query('companion_album_candidates')).single['blob_id'], preview);
    expect((await sql.query('message_attachments')).map((r) => r['blob_id']), [preview, preview]);

    beforeCopy = null;
    expect(await library.pickDirectory(), isTrue);
    calls.clear();
    expect(await library.checkAndRecover(), (copies: null, found: 1, missing: 0));
    final restored = (await db.allMediaBlobs()).single;
    expect(restored.id, original);
    expect(restored.albumRefCount, 1);
    expect(restored.messageRefCount, 2);
    final albumRow = (await sql.query('companion_album_candidates')).single;
    expect(albumRow['source_id'], 'photo-gallery');
    expect(albumRow['original_content_sha256'], original);
    expect(albumRow['content_sha256'], preview);
    expect(albumRow['original_byte_size'], originalPng.length);
    expect(albumRow['user_comment'], 'keep');
    final photos = await sql.query('message_attachments');
    expect(photos.map((r) => r['source']), unorderedEquals(['gallery', 'camera']));
    for (final photo in photos) {
      expect(photo['id'], 'photo-${photo['source']}');
      expect(photo['message_id'], 'msg-${photo['source']}');
      expect(photo['blob_id'], original);
      expect(photo['original_path'], 'media/originals/$original.png');
      expect(photo['thumbnail_path'], 'media/thumbnails/$preview.png');
      expect(photo['byte_size'], originalPng.length);
      expect(photo['width'], 512);
      expect(photo['height'], 2);
    }
    expect(await db.getSetting('generated_preview_v1:$preview'), isNull);
    expect(await library.checkAndRecover(), (copies: null, found: 0, missing: 0));
    expect(calls, ['copyTo']);
  });

  test('R26.5.2 one conflicting chat or collection reference blocks promotion', () async {
    final preview = await collectedChatPreview();
    Future<void> refused(String table, String id, Map<String, Object?> change) async {
      final old = (await sql.query(table, where: 'id=?', whereArgs: [id])).single;
      await sql.update(table, change, where: 'id=?', whereArgs: [id]);
      expect((await library.checkAndRecover()).missing, 1, reason: '$table $change');
      expect(await db.getSetting('generated_preview_v1:$preview'), original);
      await sql.update(table, {for (final key in change.keys) key: old[key]},
          where: 'id=?', whereArgs: [id]);
    }
    await refused('messages', 'msg-camera', {'role': 'assistant'});
    await refused('message_attachments', 'photo-camera', {'source': 'file'});
    await refused('message_attachments', 'photo-camera', {'kind': 'video'});
    await refused('message_attachments', 'photo-camera', {'width': 512});
    await refused('message_attachments', 'photo-camera', {'mime_type': 'image/jpeg'});
    await refused('message_attachments', 'photo-camera', {'byte_size': 1});
    await refused('companion_album_candidates', preview, {'source_id': 'unrelated'});
    await refused('companion_album_candidates', preview, {'original_byte_size': 1});
    expect(calls, isNot(contains('copyTo')));

    // A new owner may have appeared while Android was reading the file.
    beforeCopy = () async {
      await db.setSetting('creative_media_v1:work:$preview', preview);
    };
    expect((await library.checkAndRecover()).missing, 1);
    expect(calls, contains('copyTo'));
    expect(await db.getSetting('generated_preview_v1:$preview'), original);
    expect(await db.mediaBlobById(original), isNull);
    expect((await sql.query('companion_album_candidates')).single['blob_id'], preview);
    expect((await sql.query('message_attachments')).map((r) => r['blob_id']), [preview, preview]);
  });

  test('manual recovery is read-only when publishing is off and updates all references', () async {
    final preview = await previewOnly();
    await message(preview);
    await db.setSetting('illustration_diary_media:1', preview);
    await db.setSetting('illustration_job:2', jsonEncode({'blob_id': preview, 'other': 3}));
    expect(await library.enabled, isFalse);
    expect((await library.checkAndRecover()).missing, 1);
    copies[original] = [1,2,3];
    expect((await library.checkAndRecover()).missing, 1);
    expect(await db.getSetting('generated_preview_v1:$preview'), original);
    expect(await db.mediaBlobById(original), isNull);
    copies[original] = originalPng;
    expect(await library.pickDirectory(), isTrue);
    expect(await library.checkAndRecover(), (copies: null, found: 1, missing: 0));
    expect(await library.enabled, isFalse);
    expect(calls, isNot(contains('ensure')));
    expect(calls, isNot(contains('repair')));
    final restored = (await db.mediaBlobById(original))!;
    expect(restored.width, 512);
    expect(restored.height, 2);
    expect(restored.albumRefCount, 1);
    expect(restored.messageRefCount, 1);
    expect(restored.thumbnailSha256, preview);
    expect(await db.mediaBlobById(preview), isNull);
    expect(await db.getSetting('generated_preview_v1:$preview'), isNull);
    expect(await db.getSetting('illustration_diary_media:1'), original);
    expect(jsonDecode((await db.getSetting('illustration_job:2'))!),
        {'blob_id': original, 'other': 3});
    final item = (await sql.query('companion_album_candidates')).single;
    expect(item['user_comment'], 'keep');
    expect(item['content_sha256'], preview);
    expect(item['original_content_sha256'], original);
    expect(item['original_path'], 'media/originals/$original.png');
    final attachment = (await sql.query('message_attachments')).single;
    expect(attachment['blob_id'], original);
    expect(attachment['thumbnail_path'], 'media/thumbnails/$preview.png');
    expect(await library.checkAndRecover(), (copies: null, found: 0, missing: 0));
    expect(copies.keys, [original]);
  });

  test('preview recovery refuses suppressed or newly protected images', () async {
    final preview = await previewOnly();
    copies[original] = originalPng;
    await library.setEnabled(true);
    await sql.insert('device_generated_library_v1', {'sha': original, 'uri': ''});
    final skipped = await library.checkAndRecover();
    expect(skipped.found, 0);
    expect(skipped.missing, 1);
    expect(calls, isNot(contains('copyTo')));
    expect(calls, isNot(contains('repair')));
    await sql.delete('device_generated_library_v1', where: 'sha=?', whereArgs: [original]);
    await db.setSetting('creative_media_v1:work:$preview', preview);
    expect((await library.checkAndRecover()).found, 0);
    expect(calls, isNot(contains('copyTo')));
    expect(await db.getSetting('generated_preview_v1:$preview'), original);
    expect(await db.mediaBlobById(original), isNull);
    expect((await sql.query('companion_album_candidates')).single['blob_id'], preview);
    expect(copies, {original: originalPng});
  });

  test('save changes and failed transactions leave previews retriable', () async {
    final preview = await previewOnly(source: 'generated_illustration');
    await message(preview);
    copies[original] = originalPng;
    switchOnCopy = true;
    await expectLater(library.checkAndRecover(), throwsA(isA<BrainWorkInvalidated>()));
    expect(await db.mediaBlobById(original), isNull);
    expect(await db.getSetting('generated_preview_v1:$preview'), original);
    switchOnCopy = false;
    await sql.execute('''CREATE TRIGGER fail_promotion BEFORE UPDATE OF blob_id
      ON companion_album_candidates BEGIN SELECT RAISE(ABORT, 'interrupted'); END''');
    expect((await library.checkAndRecover()).missing, 1);
    expect(await db.mediaBlobById(original), isNull);
    expect((await sql.query('message_attachments')).single['blob_id'], preview);
    expect(await db.getSetting('generated_preview_v1:$preview'), original);
    await sql.execute('DROP TRIGGER fail_promotion');
    await library.setEnabled(true);
    final result = await library.checkAndRecover();
    expect(result.found, 1);
    expect(result.copies, (total: 1, saved: 1, repaired: 0, failed: 0));
    expect(await library.verifyCopy(original), isTrue);
  });

  test('a verified original already in another message is reused exactly once', () async {
    final preview = await previewOnly();
    final path = 'originals/$original.png';
    await File('${root.path}/media_blobs/$path').writeAsBytes(originalPng);
    await sql.insert('media_blobs', {
      'id': original, 'original_path': path, 'thumbnail_path': path,
      'original_sha256': original, 'thumbnail_sha256': original, 'mime_type': 'image/png',
      'byte_size': originalPng.length, 'width': 512, 'height': 2, 'created_at': 2,
    });
    await message(original);
    expect((await library.checkAndRecover()).found, 1);
    expect(calls, isNot(contains('copyTo')));
    expect(await db.mediaBlobById(preview), isNull);
    final shared = (await db.allMediaBlobs()).single;
    expect(shared.id, original);
    expect(shared.albumRefCount, 1);
    expect(shared.messageRefCount, 1);
    expect((await sql.query('companion_album_candidates')).single['blob_id'], original);
  });

  test('one switch backs up generated and collected originals once per digest', () async {
    final generated = await blob(20);
    await album(generated);
    final expected = <String>[generated];
    for (final kind in ['user_message', 'public_web', 'user_requested_web', 'fisharchive']) {
      final id = await blob(20 + expected.length);
      expected.add(id);
      await album(id, source: kind);
    }
    await message(expected[1], role: 'user');
    await message(await blob(25), role: 'user');
    await album(await blob(26), source: 'fishbowl_photo');
    await album(await blob(27), source: 'public_web', state: 'soft_deleted');
    await album(await blob(28), source: 'user_message', state: 'rejected');
    await album(await blob(29), source: 'user_message', nsfw: 1);
    final preview = await blob(30);
    await album(preview, source: 'public_web');
    await db.setSetting('generated_preview_v1:$preview', expected[2]);
    final mismatch = await blob(31);
    await album(mismatch, source: 'user_message');
    await sql.update('companion_album_candidates', {'original_content_sha256': expected[3]},
        where: 'id=?', whereArgs: [mismatch]);
    await library.resumeBackfill();
    expect(copies, isEmpty);
    await library.setEnabled(true);
    fail.add(expected[2]);
    await library.resumeBackfill();
    expect(copies.keys, unorderedEquals(expected.where((id) => !fail.contains(id))));
    fail.clear();
    switchOnCopy = false;
    await db.setSetting('illustration_diary_media:also', expected[3]);
    expect(await library.sync(verify: true), (total: 5, saved: 5, repaired: 1, failed: 0));
    expect(copies.keys, unorderedEquals(expected));
    expect(calls.where((c) => c == 'ensure'), hasLength(5));
    expect(calls.where((c) => c == 'repair'), hasLength(5));
    await library.setEnabled(false);
    expect((await library.sync()).total, 0);
    await library.resumeBackfill();
    expect(copies, hasLength(5));
    await library.setEnabled(true);
    await library.resumeBackfill();
    expect(calls.where((c) => c == 'ensure'), hasLength(5));
  });

  test('a +624 installation with one enabled row also backfills older collections', () async {
    final drawing = await blob(35);
    final photo = await blob(36);
    await album(drawing);
    await album(photo, source: 'user_message');
    await db.setSetting('runtime_state_epoch_v1', 'old-save');
    await sql.execute('CREATE TABLE IF NOT EXISTS device_generated_library_v1 '
        '(sha TEXT PRIMARY KEY, uri TEXT NOT NULL)');
    await sql.insert('device_generated_library_v1', {'sha': 'enabled', 'uri': 'old-save'});
    await library.resumeBackfill();
    expect(copies.keys, unorderedEquals([drawing, photo]));
    expect((await library.sync(verify: true)).saved, 2);
    await library.setEnabled(false);
    await album(await blob(37), source: 'public_web');
    await library.resumeBackfill();
    expect(copies.keys, unorderedEquals([drawing, photo]));
    expect(await library.enabled, isFalse);
  });

  test('a restore cannot auto-publish history from a different save', () async {
    await library.setEnabled(true);
    await db.setSetting('runtime_state_epoch_v1', 'another-save');
    final drawing = await blob(32);
    final photo = await blob(33);
    await album(drawing);
    await album(photo, source: 'public_web');
    await library.resumeBackfill();
    expect(copies, isEmpty);
    expect(await library.sync(verify: true), (total: 2, saved: 2, repaired: 2, failed: 0));
    expect(copies.keys, unorderedEquals([photo, drawing]));
  });

  test('legacy album originals use their own directory and keep deletion tombstones', () async {
    final id = await blob(34);
    const relative = 'originals/older_123.gif';
    final file = File('${root.path}/companion_album/$relative');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(originals[id]!);
    await sql.delete('media_blobs');
    await album(id, source: 'user_message', legacy: relative);
    await library.setEnabled(true);
    await library.resumeBackfill();
    copies.remove(id);
    expect((await library.sync(verify: true)).repaired, 1);
    expect(copies[id], originals[id]);
    expect(await library.deleteIfUnreferenced(id), contains('仍在使用'));
    // Legacy chat attachments predate blob IDs. Their source ID survives
    // removing the corresponding album entry.
    await message(id, role: 'user', legacy: true);
    await db.deleteCompanionAlbumItem(id);
    expect(await library.deleteIfUnreferenced(id), contains('仍在使用'));
    expect(copies[id], originals[id]);
    await sql.delete('message_attachments', where: 'id=?', whereArgs: [id]);
    expect(await library.deleteIfUnreferenced(id), contains('已同时删除'));
    await sql.update('companion_album_candidates', {'lifecycle_state': 'saved'});
    expect((await library.sync(verify: true)).total, 0);
    expect(copies, isEmpty);
  });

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
    expect(await library.sync(), (total: 3, saved: 2, repaired: 0, failed: 1));
    expect(copies.keys, unorderedEquals([drawing, diary]));
    fail.clear();
    switchOnCopy = false;
    expect(await library.sync(), (total: 3, saved: 3, repaired: 0, failed: 0));
    expect(copies.keys, unorderedEquals([chat, drawing, diary]));
    expect(calls.where((s) => s == 'ensure'), hasLength(4));
    copies.remove(chat);
    await library.resumeBackfill();
    expect(await library.verifyCopy(chat), isFalse);
    expect(copies, isNot(contains(chat)));
    expect(await library.sync(verify: true), (total: 3, saved: 3, repaired: 1, failed: 0));
    expect(copies[chat], originals[chat]);
    final entry = (await sql.query('device_generated_library_v1',
        where: 'sha=?', whereArgs: [chat])).single;
    expect(entry['uri'], repairedUris[chat]);
    expect(await library.verifyCopy(chat), isTrue);
    expect(calls.where((s) => s == 'ensure'), hasLength(4));
    expect(await library.verifyCopy(drawing), isTrue);
    await library.setEnabled(false);
    expect(await library.verifyCopy(drawing), isFalse);
    expect(copies[drawing], originals[drawing]);
  });

  test('manual scans repair an emptied folder once and isolate unreadable files', () async {
    final generated = await blob(40);
    final collected = await blob(41);
    final web = await blob(42);
    await album(generated);
    await message(generated);
    await album(collected, source: 'user_message');
    await album(web, source: 'public_web');
    await library.setEnabled(true);
    await library.resumeBackfill();
    expect(copies, hasLength(3));
    copies.clear();
    calls.clear();
    await library.resumeBackfill();
    expect(calls, isEmpty);
    fail.add(web);
    expect(await library.sync(verify: true), (total: 3, saved: 2, repaired: 2, failed: 1));
    expect(copies.keys, unorderedEquals([generated, collected]));
    expect(calls, ['repair', 'repair', 'repair']);
    fail.clear();
    switchOnCopy = false;
    expect(await library.sync(verify: true), (total: 3, saved: 3, repaired: 1, failed: 0));
    final firstUris = Map.of(repairedUris);
    expect(await library.sync(verify: true), (total: 3, saved: 3, repaired: 0, failed: 0));
    expect(repairedUris, firstUris);
    expect(copies, originals);
    copies[web] = [9, 9];
    expect(await library.verifyCopy(web), isFalse);
    expect((await library.sync(verify: true)).repaired, 1);
    expect(copies[web], originals[web]);
    expect(repairedUris[web], isNot(firstUris[web]));
  });

  test('a manual pass rechecks 68 old registrations alongside 41 valid copies', () async {
    final old = <String>[];
    for (var i = 1; i <= 68; i++) {
      final id = await blob(i);
      old.add(id);
      await album(id);
    }
    await library.setEnabled(true);
    await library.resumeBackfill();
    expect(copies, hasLength(68));
    copies.clear(); // File-manager deletion leaves the device index in place.
    await album(await blob(69));
    for (var i = 70; i <= 109; i++) {
      await album(await blob(i), source: i <= 92 ? 'user_message' : 'public_web');
    }
    await library.resumeBackfill();
    expect(copies, hasLength(41));
    expect(await library.verifyCopy(old.first), isFalse);
    calls.clear();
    final first = await library.checkAndRecover();
    expect(first.copies, (total: 109, saved: 109, repaired: 68, failed: 0));
    expect(calls, List.filled(109, 'repair'));
    expect(copies, originals);
    expect(repairedUris.keys, unorderedEquals(old));
    final rows = await sql.query('device_generated_library_v1');
    final index = {for (final row in rows) row['sha']: row['uri']};
    for (final id in old) {
      expect(index[id], repairedUris[id]);
    }
    expect(await library.verifyCopy(old.first), isTrue);
    final again = await library.checkAndRecover();
    expect(again.copies, (total: 109, saved: 109, repaired: 0, failed: 0));
  });

  test('manual checks isolate failures by cause and retry only missing copies', () async {
    const codes = {
      'image_library_access': ImageLibraryFailure.access,
      'image_library_unreadable': ImageLibraryFailure.unreadable,
      'image_library_source': ImageLibraryFailure.source,
      'image_library_write': ImageLibraryFailure.write,
      'unexpected_provider_error': ImageLibraryFailure.unknown,
    };
    for (final code in codes.keys) {
      final id = await blob(1 + repairErrors.length);
      await album(id);
      repairErrors[id] = code;
    }
    final ok = await blob(6);
    await album(ok);
    await library.setEnabled(true);
    await library.resumeBackfill();
    copies.clear();
    final failed = <ImageLibraryFailure>[];
    final first = await library.checkAndRecover(onFailure: failed.add);
    expect(first.copies, (total: 6, saved: 1, repaired: 1, failed: 5));
    expect(failed, unorderedEquals(codes.values));
    expect(copies.keys, [ok]);
    expect(await library.verifyCopy(repairErrors.keys.first), isFalse);
    repairErrors.clear();
    failed.clear();
    final retry = await library.checkAndRecover(onFailure: failed.add);
    expect(retry.copies, (total: 6, saved: 6, repaired: 5, failed: 0));
    expect(failed, isEmpty);
    expect(copies, originals);
  });

  test('a missing private original cannot be replaced by a preview', () async {
    final id = await blob(43);
    await album(id);
    await library.setEnabled(true);
    await library.resumeBackfill();
    copies.clear();
    await File('${root.path}/media_blobs/originals/$id.png').delete();
    expect(await library.sync(verify: true), (total: 1, saved: 0, repaired: 0, failed: 1));
    expect(copies, isEmpty);
    await db.setSetting('generated_preview_v1:$id', 'only a preview');
    expect((await library.sync(verify: true)).total, 0);
    expect(copies, isEmpty);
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
