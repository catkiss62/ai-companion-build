part of 'generated_image_library.dart';

/// A light archive may have been restored before the Downloads grant existed.
/// Its marker maps the private PNG preview to the expected original digest.
/// Never enumerate the shared directory to create new album or chat entries.
class _PreviewRecovery {
  _PreviewRecovery(this.library, this.fence);

  final GeneratedImageLibrary library;
  final BrainWorkFence fence;
  static const _marker = 'generated_preview_v1:';
  AppDatabase get _db => library._db;
  MediaBlobStorage get _storage => library._storage;

  Future<({int found, int missing})> run() async {
    final sql = await _db.database;
    final rows = await sql.rawQuery('''
      SELECT b.id, s.value FROM settings s
      JOIN media_blobs b ON b.id=substr(s.key, ?)
      WHERE s.key GLOB '$_marker*'
    ''', [_marker.length + 1]);
    var found = 0;
    for (final row in rows) {
      if (!await fence.matches(sql)) throw const BrainWorkInvalidated();
      final preview = row['id'] as String;
      final sha = row['value'];
      if (sha is! String || sha == preview ||
          !GeneratedImageLibrary._hash.hasMatch(preview) ||
          !GeneratedImageLibrary._hash.hasMatch(sha)) continue;
      try {
        if (await SharedMediaLock.run(
          () => _recover(sql, preview, sha), db: _db,
        )) found++;
      } on BrainWorkInvalidated {
        rethrow;
      } catch (_) {
        // A denied, damaged or conflicting file must leave the old preview
        // usable, with the marker intact for a later attempt.
      }
      await Future<void>.delayed(Duration.zero);
    }
    return (found: found, missing: rows.length - found);
  }

  /// Never use an extension, path or dimensions supplied by a settings row.
  /// Decode only the descriptor so even a large original need not be rendered.
  Future<({String mime, int width, int height})?> _describe(File file) async {
    if (await file.length() > 64 * 1024 * 1024) return null;
    final head = await file.openRead(0, 12).first;
    if (head.length < 12) return null;
    final String mime;
    if (head[0] == 137 && head[1] == 80 && head[2] == 78 && head[3] == 71) {
      mime = 'image/png';
    } else if (head[0] == 255 && head[1] == 216 && head[2] == 255) {
      mime = 'image/jpeg';
    } else if (String.fromCharCodes(head, 0, 4) == 'RIFF' &&
        String.fromCharCodes(head, 8, 12) == 'WEBP') {
      mime = 'image/webp';
    } else {
      return null;
    }
    final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
    ui.ImageDescriptor? descriptor;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width, h = descriptor.height;
      if (w <= 0 || h <= 0 || w * h > 64000000) return null;
      return (mime: mime, width: w, height: h);
    } finally {
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  Future<bool> _recover(Database sql, String preview, String sha) async {
    if (!await fence.matches(sql)) throw const BrainWorkInvalidated();
    final old = await _db.mediaBlobById(preview);
    if (old == null || old.originalPath != 'originals/$preview.png' ||
        old.thumbnailPath != old.originalPath || old.originalSha256 != preview ||
        old.thumbnailSha256 != preview || old.mimeType != 'image/png' ||
        old.width <= 0 || old.height <= 0 || old.width > 256 || old.height > 256 ||
        old.byteSize <= 0 || old.byteSize > 1024 * 1024 ||
        await library._entry(sha) == '' ||
        await BrainWorkFence.value(sql, '$_marker$preview') != sha ||
        !await _canReplace(sql, preview)) return false;
    final small = await _storage.fileFor(old.originalPath);
    if (await small.length() != old.byteSize ||
        await MediaBlobStorage.contentSha256(small) != preview) return false;
    final existing = await _db.mediaBlobById(sha);
    late final MediaBlob original;
    if (existing != null) {
      // The same original may already have been imported for another owner.
      final file = await _storage.fileFor(existing.originalPath);
      final thumb = await _storage.fileFor(existing.thumbnailPath);
      if (existing.originalSha256 != sha || await file.length() != existing.byteSize ||
          await MediaBlobStorage.contentSha256(file) != sha ||
          await MediaBlobStorage.contentSha256(thumb) != existing.thumbnailSha256) {
        return false;
      }
      original = existing;
    } else {
      final temp = await (await getTemporaryDirectory()).createTemp('album_recover_');
      try {
        final file = File(p.join(temp.path, 'original'));
        if (!await library.copyOriginal(sha, file)) return false;
        final info = await _describe(file);
        if (info == null || !await fence.matches(sql)) return false;
        original = await _storage.storeSharedImage(
          original: file, thumbnail: await small.readAsBytes(), mimeType: info.mime,
          width: info.width, height: info.height, createdAt: old.createdAt,
        );
        if (original.id != sha || original.thumbnailSha256 != preview) return false;
      } finally {
        try { await temp.delete(recursive: true); } on FileSystemException {}
      }
    }
    // All files are verified and durable before switching any live references.
    // Content-addressed files left after a crash are safe for normal pruning.
    final replaced = await sql.transaction((txn) async {
      if (!await fence.matches(txn)) throw const BrainWorkInvalidated();
      if (await BrainWorkFence.value(txn, '$_marker$preview') != sha ||
          await BrainWorkFence.value(txn, '$_marker$sha') != '' ||
          !await _canReplace(txn, preview)) return false;
      await _replace(txn, preview, original, existing == null);
      return true;
    });
    if (replaced) {
      try { await _storage.deleteBlobFiles(old); } catch (_) {}
    }
    return replaced;
  }

  /// Reject extra owners acquired after import whose exact bytes must survive.
  Future<bool> _canReplace(DatabaseExecutor txn, String id) async {
    final protected = await txn.rawQuery('''
      SELECT 1 WHERE EXISTS (SELECT 1 FROM pending_media_owners WHERE blob_id=?1)
        OR EXISTS (SELECT 1 FROM cedar_event_media WHERE blob_id=?1)
        OR EXISTS (SELECT 1 FROM settings WHERE value=?1 AND
          (key=?2 OR key GLOB 'room_art_media:*' OR key GLOB ?3))
    ''', [id, RoomBackgroundConfig.blobKey, '${CreativeIllustration.ownerPrefix}*']);
    if (protected.isNotEmpty) return false;
    final path = 'media/originals/$id.png';
    bool matches(Map row) => row['original_path'] == path && row['thumbnail_path'] == path;
    var bound = false;
    Map? chatAlbum;
    for (final row in await txn.query('companion_album_candidates',
        columns: ['blob_id', 'source_id', 'original_mime_type', 'original_byte_size',
          'width', 'height', 'original_path', 'thumbnail_path', 'source_kind', 'lifecycle_state',
          'nsfw', 'original_status', 'original_content_sha256', 'content_sha256'],
        where: "blob_id=? AND lifecycle_state IN ('saved','soft_deleted')", whereArgs: [id])) {
      if (!matches(row) || row['lifecycle_state'] != 'saved' || row['nsfw'] != 0) return false;
      if (row['source_kind'] != 'generated_illustration' &&
          !(companionAlbumLibrarySources.contains(row['source_kind']) &&
            row['original_status'] == 'stored' && row['original_content_sha256'] == id &&
            row['content_sha256'] == id)) return false;
      if (row['source_kind'] == 'user_message') chatAlbum = row;
      bound = true;
    }
    final attachments = await txn.rawQuery('''
      SELECT a.id, a.message_id, a.blob_id, a.kind, a.source, a.mime_type,
             a.width, a.height, a.byte_size, a.original_path, a.thumbnail_path,
             m.role AS owner_role
      FROM message_attachments a LEFT JOIN messages m ON m.id=a.message_id
      WHERE a.blob_id=?
    ''', [id]);
    if (chatAlbum != null && attachments.any((a) => isChatPhotoSource(a['source']))) {
      final blobs = await txn.query('media_blobs', where: 'id=?', whereArgs: [id]);
      return blobs.length == 1 && canShareChatPreview(
        blob: blobs.single, album: chatAlbum, attachments: attachments,
        userMessageIds: {for (final a in attachments) if (a['owner_role'] == 'user') a['message_id']},
      );
    }
    for (final row in attachments) {
      if (!matches(row)) return false;
      if (row['source'] == 'assistant_illustration:album') continue;
      if (!const {'assistant_illustration:chat', 'assistant_illustration:proactive'}
          .contains(row['source'])) return false;
      bound = true;
    }
    return bound || (await txn.rawQuery(
      'SELECT 1 FROM settings WHERE key GLOB ? AND value=? LIMIT 1',
      ['${IllustrationJob.diaryMediaPrefix}*', id],
    )).isNotEmpty;
  }

  Future<void> _replace(
    Transaction txn, String old, MediaBlob blob, bool insert,
  ) async {
    if (insert) await txn.insert('media_blobs', blob.toDb());
    final refs = {
      'blob_id': blob.id, 'width': blob.width, 'height': blob.height,
      'original_path': MediaBlobStorage.toReferencePath(blob.originalPath),
      'thumbnail_path': MediaBlobStorage.toReferencePath(blob.thumbnailPath),
    };
    await txn.update('message_attachments', {
      ...refs, 'mime_type': blob.mimeType, 'byte_size': blob.byteSize,
    }, where: 'blob_id=?', whereArgs: [old]);
    // A duplicate saved album digest violates its unique index. Abort the
    // entire transaction rather than discard a user-edited saved entry.
    await txn.update('companion_album_candidates', {
      ...refs, 'content_sha256': blob.thumbnailSha256, 'original_content_sha256': blob.id,
      'original_status': 'stored', 'original_mime_type': blob.mimeType,
      'original_byte_size': blob.byteSize,
    }, where: "blob_id=? AND lifecycle_state='saved'", whereArgs: [old]);
    await txn.rawUpdate('UPDATE settings SET value=? WHERE key GLOB ? AND value=?',
      [blob.id, '${IllustrationJob.diaryMediaPrefix}*', old]);
    for (final row in await txn.query('settings',
        where: 'key GLOB ? AND instr(value, ?) > 0',
        whereArgs: ['${IllustrationJob.keyPrefix}*', old])) {
      final job = IllustrationJob.decode(row['value'] as String?);
      if (job != null && job['blob_id'] == old) {
        await txn.update('settings', {'value': jsonEncode({...job, 'blob_id': blob.id})},
            where: 'key=?', whereArgs: [row['key']]);
      }
    }
    await txn.rawUpdate('''
      UPDATE media_blobs SET
        message_ref_count=(SELECT COUNT(*) FROM message_attachments WHERE blob_id=?1),
        album_ref_count=(SELECT COUNT(*) FROM companion_album_candidates
          WHERE blob_id=?1 AND lifecycle_state IN ('saved','soft_deleted'))
        WHERE id=?1
    ''', [blob.id]);
    await txn.delete('settings', where: 'key=?', whereArgs: ['$_marker$old']);
    if (await txn.delete('media_blobs', where: 'id=?', whereArgs: [old]) != 1) {
      throw StateError('预览图状态发生变化');
    }
  }
}
