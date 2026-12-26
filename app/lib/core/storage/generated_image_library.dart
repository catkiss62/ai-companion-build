import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../creative/creative_illustration.dart';
import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../illustration/illustration_job.dart';
import '../models/room_background_config.dart';
import 'media_blob_storage.dart';
import 'shared_media_lock.dart';

/// The public library is optional. Its index and permission to publish belong
/// to this installation, never to an imported backup or its settings table.
class GeneratedImageLibrary {
  GeneratedImageLibrary(this._db) : _storage = MediaBlobStorage(db: _db);

  final AppDatabase _db;
  final MediaBlobStorage _storage;
  static const _channel = MethodChannel('ai_companion/generated_library');
  static const _table = 'device_generated_library_v1';
  static const _enabledKey = 'enabled';
  static const _epoch = 'runtime_state_epoch_v1';
  static final _hash = RegExp(r'^[a-f0-9]{64}$');

  // A sha row holds the exact URI returned after read-back, or an empty
  // tombstone. The enabled row holds the last user-approved backfill epoch.
  Future<String?> _entry(String key) async {
    final sql = await _db.database;
    if ((await sql.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [_table],
    )).isEmpty) return null;
    final rows = await sql.query(_table, where: 'sha=?', whereArgs: [key]);
    return rows.isEmpty ? null : rows.single['uri'] as String;
  }

  Future<bool> get supported async {
    try {
      return await _channel.invokeMethod<bool>('supported') == true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> get enabled async => await _entry(_enabledKey) != null;

  Future<void> setEnabled(bool on) async {
    await SharedMediaLock.run(() async {
      final sql = await _db.database;
      await sql.execute('CREATE TABLE IF NOT EXISTS $_table '
          '(sha TEXT PRIMARY KEY, uri TEXT NOT NULL)');
      if (on) {
        await _remember(_enabledKey, await BrainWorkFence.value(sql, _epoch));
      } else {
        await sql.delete(_table, where: 'sha=?', whereArgs: [_enabledKey]);
      }
    }, db: _db);
    if (on) resume(_db);
  }

  Future<void> _remember(String sha, String uri) async {
    await (await _db.database).insert(_table, {'sha': sha, 'uri': uri},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Publication failure never affects delivery or repeats a paid generation.
  /// Do not inherit SharedMediaLock's reentrant zone from a calling worker.
  static void _background(Future<void> Function() work) {
    if (!Platform.isAndroid) return;
    Zone.root.run(() {
      unawaited(Future<void>(work).catchError((Object _) {
        // A missing registration is retried on the next startup/manual pass.
      }));
    });
  }

  static void resume(AppDatabase db) => _background(() async {
    final library = GeneratedImageLibrary(db);
    final requested = await library._entry(_enabledKey);
    // Restoring a different save is not consent to publish its old contents.
    if (requested != null) await library._sync(false, requested);
  });

  static void published(AppDatabase db, String sha, BrainWorkFence fence) {
    if (!_hash.hasMatch(sha)) return;
    _background(() async {
      final library = GeneratedImageLibrary(db);
      if (await library.enabled) {
        await library._save(sha, fence.identity[_epoch] ?? '', false);
      }
    });
  }

  // Use exact provenance, not a user-editable album tag or a job receipt.
  // Never publish room artwork, ordinary uploads, island or browser photos.
  static const _eligible = '''
    b.id = b.original_sha256 AND
    NOT EXISTS (SELECT 1 FROM settings s WHERE s.key='generated_preview_v1:' || b.id)
    AND (
      EXISTS (SELECT 1 FROM companion_album_candidates c
        WHERE c.blob_id=b.id AND c.source_kind='generated_illustration'
        AND c.lifecycle_state='saved' AND c.nsfw=0)
      OR EXISTS (SELECT 1 FROM message_attachments a
        JOIN messages m ON m.id=a.message_id WHERE a.blob_id=b.id
        AND m.role='assistant' AND a.source IN
        ('assistant_illustration:chat','assistant_illustration:proactive'))
      OR EXISTS (SELECT 1 FROM settings d
        WHERE d.key GLOB '${IllustrationJob.diaryMediaPrefix}*' AND d.value=b.id)
    )''';

  Future<({int total, int saved, int failed})> sync({bool verify = false}) async {
    final scope = await BrainWorkFence.value(await _db.database, _epoch);
    return _sync(verify, scope);
  }

  Future<({int total, int saved, int failed})> _sync(bool verify, String scope) async {
    final sql = await _db.database;
    if (!await enabled || !await _current(scope)) {
      return (total: 0, saved: 0, failed: 0);
    }
    final rows = await sql.rawQuery('''
      SELECT b.id, local.uri FROM media_blobs b
      LEFT JOIN $_table local ON local.sha=b.id
      WHERE (local.uri IS NULL OR local.uri!='') AND $_eligible
      ORDER BY b.created_at DESC, b.id
    ''');
    var saved = 0;
    for (final row in rows) {
      // Registered copies are never recreated automatically, even when
      // the owner moved, renamed or removed them in a file manager.
      if (!verify && row['uri'] != null) {
        saved++;
        continue;
      }
      try {
        if (await _save(row['id'] as String, scope, verify)) saved++;
      } catch (_) {
        // One inaccessible image must not block the rest of the collection.
      }
      if (!await enabled || !await _current(scope)) break;
      // Release the shared file lease between items, including during backfill.
      await Future<void>.delayed(Duration.zero);
    }
    return (total: rows.length, saved: saved, failed: rows.length - saved);
  }

  Future<bool> _current(String scope) async =>
      await _db.brainWorkAllowed() &&
      await BrainWorkFence.value(await _db.database, _epoch) == scope;

  Future<bool> _save(String sha, String scope, bool verify) =>
      SharedMediaLock.run(() async {
        if (!_hash.hasMatch(sha) || !await enabled || !await _current(scope)) {
          return false;
        }
        final rows = await (await _db.database).rawQuery(
          'SELECT b.original_path FROM media_blobs b WHERE b.id=? AND $_eligible',
          [sha],
        );
        if (rows.isEmpty) return false;
        final existing = await _entry(sha);
        if (existing != null) {
          return existing.isNotEmpty && (!verify || await verifyCopy(sha));
        }
        final relative = rows.single['original_path'] as String;
        if (!RegExp('^originals/$sha\\.(png|jpe?g|webp)\$').hasMatch(relative)) {
          return false;
        }
        final original = await _storage.fileFor(relative);
        final uri = await _channel.invokeMethod<String>('ensure', {
          'sha256': sha, 'path': original.path,
        });
        // ensure publishes only after an independent native SHA-256 read-back.
        if (uri == null || Uri.tryParse(uri)?.scheme != 'content') return false;
        await _remember(sha, uri);
        return true;
      }, db: _db);

  Future<bool> pickDirectory() async =>
      await _channel.invokeMethod<bool>('pickDirectory') == true;

  Future<bool> hasCopy(String sha) async {
    if (!_hash.hasMatch(sha)) return false;
    final uri = await _entry(sha);
    return uri != null && Uri.tryParse(uri)?.authority == 'media';
  }

  Future<bool> verifyCopy(String sha) async {
    if (!_hash.hasMatch(sha)) return false;
    try {
      if (!await enabled) return false;
      final uri = await _entry(sha);
      if (uri == null || uri.isEmpty) return false;
      return await _verify(sha, uri);
    } catch (_) {
      // A lightweight export must keep the original when in doubt.
      return false;
    }
  }

  Future<bool> _verify(String sha, String? uri) async =>
      await _channel.invokeMethod<bool>('verify', {
        'sha256': sha, if (uri != null) 'uri': uri,
      }) == true;

  // Low-space preflight only. Read access after a reinstall is independent
  // of the publish switch. A provider error cannot authorize a downgrade.
  Future<bool> canReadOriginal(String sha) async {
    if (!_hash.hasMatch(sha)) return false;
    final uri = await _entry(sha);
    return uri != '' && await _verify(sha, uri);
  }

  /// Copy into private staging only. The caller owns snapshot installation.
  /// Old-installation matches may be used for reading, never deleting.
  Future<bool> copyOriginal(String sha, File output) async {
    if (!_hash.hasMatch(sha)) return false;
    File? staged;
    var created = false;
    var done = false;
    try {
      final uri = await _entry(sha);
      if (uri == '' || await output.exists()) return false;
      final root = await getTemporaryDirectory();
      final temp = File(p.join(root.path, 'generated_library', '${const Uuid().v4()}.png'));
      staged = temp;
      await temp.parent.create(recursive: true);
      if (await _channel.invokeMethod<bool>('copyTo', {
          'sha256': sha, 'path': temp.path, if (uri != null) 'uri': uri,
        }) != true || await MediaBlobStorage.contentSha256(temp) != sha) {
        return false;
      }
      await output.parent.create(recursive: true);
      await output.create(exclusive: true);
      created = true;
      await temp.openRead().pipe(output.openWrite());
      done = true;
      return true;
    } catch (_) {
      return false;
    } finally {
      if (created && !done) {
        try { await output.delete(); } catch (_) {}
      }
      if (staged != null) {
        try { await staged.delete(); } catch (_) {}
      }
    }
  }

  /// Called only following a successful user deletion with a separate opt-in.
  Future<String> deleteIfUnreferenced(String sha) async {
    try {
      return await SharedMediaLock.run(() async {
        if (!await hasCopy(sha)) return '没有可删除的本机管理副本。';
        final sql = await _db.database;
        if (!await _db.brainWorkAllowed()) return '本机状态已变化，图片库副本已保留。';
        final refs = await sql.rawQuery('''
          SELECT 1 WHERE EXISTS (SELECT 1 FROM message_attachments WHERE blob_id=?1)
          OR EXISTS (SELECT 1 FROM companion_album_candidates WHERE blob_id=?1
              AND lifecycle_state IN ('saved','soft_deleted'))
          OR EXISTS (SELECT 1 FROM pending_media_owners WHERE blob_id=?1)
          OR EXISTS (SELECT 1 FROM cedar_event_media WHERE blob_id=?1)
          OR EXISTS (SELECT 1 FROM settings WHERE value=?1 AND
            (key='${RoomBackgroundConfig.blobKey}' OR key GLOB 'room_art_media:*'
             OR key GLOB '${IllustrationJob.diaryMediaPrefix}*'
             OR key GLOB '${CreativeIllustration.ownerPrefix}*'
             OR key GLOB 'generated_preview_v1:*'))
        ''', [sha]);
        if (refs.isNotEmpty || (await _storage.stickerFiles.ownedOriginals())
            .any((path) => p.basenameWithoutExtension(path) == sha)) {
          return '其他内容仍在使用这张图，图片库副本已保留。';
        }
        final uri = await _entry(sha);
        if (await _channel.invokeMethod<bool>('remove', {
          'sha256': sha, 'uri': uri,
        }) != true) return '未能确认图片或删除权限，图片库副本已保留。';
        await _remember(sha, '');
        return '已同时删除图片库副本。';
      }, db: _db);
    } catch (_) {
      return '未能确认图片库副本是否删除，请在文件管理器中核对。';
    }
  }
}
