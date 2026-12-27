import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../creative/creative_illustration.dart';
import '../database/cedar_media_schema.dart';
import '../illustration/illustration_job.dart';
import '../models/companion_album.dart';
import '../models/room_background_config.dart';
import '../storage/collected_chat_image.dart';
import '../storage/generated_image_library.dart';
import '../storage/media_blob_storage.dart';
import 'snapshot_space_guard.dart';

/// The ZIP always contains a complete, hash-addressed media graph. A light
/// backup uses actual small images, never missing files or fake SHA-256s.
/// Only the in-memory export and isolated import tree are rewritten.
class GeneratedImageSnapshot {
  GeneratedImageSnapshot(this.library, this.storage, this.space);
  final GeneratedImageLibrary library;
  final MediaBlobStorage storage;
  final SnapshotSpaceGuard space;

  static const indexKey = 'generated_image_originals_v1';
  static const marker = 'generated_preview_v1:';
  static const _extensions = {
    'image/png': 'png', 'image/jpeg': 'jpg', 'image/webp': 'webp',
  };
  static final _sha = RegExp(r'^[0-9a-f]{64}$');
  static const _limit = 64 * 1024 * 1024;
  static Iterable<Map> _rows(Map tables, String table) =>
      (tables[table] as List? ?? const []).whereType<Map>();

  static int previewCount(Map tables) {
    final missing = {
      for (final r in _rows(tables, 'settings'))
        if (r['key'].toString().startsWith(marker))
          r['key'].toString().substring(marker.length),
    };
    if (missing.isEmpty) return 0;
    return _rows(tables, 'media_blobs').where((b) => missing.contains(b['id'])).length;
  }

  // If any owner requires the exact bytes, keep the entire blob in the ZIP.
  // Never decide from an editable album category, a caption, or the filename.
  static Set<String> _eligible(Map tables, {Set<String>? chatIds, Set<String>? albumIds}) {
    final selected = <String>{}, protected = <String>{};
    final chatAlbums = <String, Map>{};
    final chatRefs = <String, List<Map>>{};
    final blobs = {for (final row in _rows(tables, 'media_blobs')) row['id']: row};
    bool matches(Map row, String id) {
      final blob = blobs[id];
      return blob != null &&
          row['original_path'] == 'media/${blob['original_path']}' &&
          row['thumbnail_path'] == 'media/${blob['thumbnail_path']}';
    }
    for (final a in _rows(tables, 'companion_album_candidates')) {
      if (a['lifecycle_state'] != 'saved' && a['lifecycle_state'] != 'soft_deleted') continue;
      final id = a['blob_id'];
      if (id is! String || id.isEmpty) continue;
      if (a['lifecycle_state'] == 'saved' && a['original_status'] == 'stored' &&
          a['original_content_sha256'] == id && blobs[id]?['original_sha256'] == id &&
          a['original_path'] == 'media/${blobs[id]?['original_path']}') {
        albumIds?.add(id);
      }
      final generated = a['source_kind'] == 'generated_illustration' && a['nsfw'] != 1;
      final collected = companionAlbumLibrarySources.contains(a['source_kind']) &&
          a['nsfw'] == 0 && a['original_status'] == 'stored' &&
          a['original_content_sha256'] == id &&
          a['content_sha256'] == blobs[id]?['thumbnail_sha256'];
      if (a['lifecycle_state'] == 'saved' && (generated || collected) && matches(a, id)) {
        selected.add(id);
        if (chatIds != null && collected && a['source_kind'] == 'user_message') {
          chatAlbums[id] = a;
        }
      } else {
        protected.add(id);
      }
    }
    for (final a in _rows(tables, 'message_attachments')) {
      final id = a['blob_id'];
      if (id is! String || id.isEmpty) continue;
      if (chatAlbums.containsKey(id)) (chatRefs[id] ??= <Map>[]).add(a);
      if (!matches(a, id)) {
        protected.add(id);
      } else if (const {'assistant_illustration:chat', 'assistant_illustration:proactive'}.contains(a['source'])) {
        selected.add(id);
      } else if (a['source'] != 'assistant_illustration:album' &&
          !(chatAlbums.containsKey(id) && isChatPhotoSource(a['source']))) {
        protected.add(id);
      }
    }
    if (chatIds != null && chatRefs.isNotEmpty) {
      // Scan the message table once, without indexing an entire chat history.
      final referenced = {for (final refs in chatRefs.values) for (final a in refs) a['message_id']};
      final users = <Object?>{
        for (final r in _rows(tables, 'messages'))
          if (r['role'] == 'user' && referenced.contains(r['id'])) r['id'],
      };
      for (final entry in chatRefs.entries) {
        final id = entry.key;
        // Preserve the pre-existing rules for assistant-only illustrations.
        if (!entry.value.any((a) => isChatPhotoSource(a['source']))) continue;
        if (canShareChatPreview(blob: blobs[id]!, album: chatAlbums[id]!,
            attachments: entry.value, userMessageIds: users)) {
          chatIds.add(id);
        } else {
          protected.add(id);
        }
      }
    }
    for (final r in _rows(tables, CedarMediaSchema.table)) {
      protected.add(r['blob_id'].toString());
    }
    for (final r in _rows(tables, 'settings')) {
      final key = r['key'].toString();
      final id = r['value'].toString();
      if (key.startsWith(IllustrationJob.diaryMediaPrefix)) selected.add(id);
      if (key == RoomBackgroundConfig.blobKey || key.startsWith('room_art_media:') ||
          key.startsWith(CreativeIllustration.ownerPrefix)) protected.add(id);
      if (key.startsWith(marker)) {
        final preview = key.substring(marker.length);
        protected.add(preview);
        albumIds?.remove(preview);
      }
    }
    chatIds?.removeAll(protected);
    return selected..removeAll(protected);
  }

  static Future<({File file, int width, int height, String id})?> _preview(
    File source, Directory out, String id,
  ) async {
    // Original bytes must still match the owner. An external copy does not
    // excuse a corrupt local file when making a new backup.
    if (await MediaBlobStorage.contentSha256(source) != id) {
      throw const FormatException('原图校验失败，已停止备份。');
    }
    final buffer = await ui.ImmutableBuffer.fromFilePath(source.path);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width, h = descriptor.height;
      if (w <= 0 || h <= 0 || w * h > 64000000 || w <= 256 && h <= 256) return null;
      codec = w >= h
          ? await descriptor.instantiateCodec(targetWidth: 256)
          : await descriptor.instantiateCodec(targetHeight: 256);
      image = (await codec.getNextFrame()).image;
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      if (png == null || png.lengthInBytes >= buffer.length) return null;
      final data = png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
      final hash = sha256.convert(data).toString();
      final file = File(p.join(out.path, '$id.png'));
      await file.writeAsBytes(data, flush: true);
      return (file: file, width: image.width, height: image.height, id: hash);
    } on FileSystemException {
      rethrow;
    } on Exception {
      // If this platform cannot decode or rescale the image, keep the
      // verified original and its existing preview in the normal file set.
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  Set<String>? _candidates;
  final _verified = <String>{};
  final _chatIds = <String>{};
  final _albumIds = <String>{};
  int get albumOriginalCount => _albumIds.length;
  int get fixedAlbumImageCount => _albumIds.where((id) => !(_candidates?.contains(id) ?? false)).length;
  int _chatPreviewCount = 0;
  int get chatPreviewCount => _chatPreviewCount;
  int get eligibleCount => _candidates?.length ?? 0;
  int get verifiedCount => _verified.length;

  // This object is scoped to one frozen export. Do not carry verification
  // results, including successful ones, between two saves.
  Future<void> verifyLibrary(Map tables) async {
    _verified.clear();
    _chatIds.clear();
    _albumIds.clear();
    _chatPreviewCount = 0;
    final candidates = _eligible(tables, chatIds: _chatIds, albumIds: _albumIds);
    _candidates = candidates;
    if (candidates.isEmpty) return;
    try {
      if (!await library.enabled) return;
    } catch (_) {
      return;
    }
    for (final hash in candidates) {
      try {
        if (await library.verifyCopy(hash)) _verified.add(hash);
      } catch (_) {
        // Keep the private original if external access cannot be confirmed.
      }
    }
  }

  Future<Map<String, File>> compact(Map<String, dynamic> backup, Directory work) async {
    final tables = backup['tables'] as Map;
    if (_candidates == null) await verifyLibrary(tables);
    final eligible = _verified;
    if (eligible.isEmpty) return {};
    final blobs = _rows(tables, 'media_blobs');
    final occupied = {for (final b in blobs) b['id']};
    // Re-export after a restore may produce exactly this blob's own
    // thumbnail. Only a different owner or an original is a collision.
    final owners = <String, String>{};
    void own(Object? digest, Object? id) {
      if (digest is! String || digest.isEmpty) return;
      final owner = id is String ? id : '';
      owners.update(digest, (prior) => prior == owner ? owner : '', ifAbsent: () => owner);
    }
    for (final b in blobs) {
      own(b['thumbnail_sha256'], b['id']);
    }
    for (final a in _rows(tables, 'companion_album_candidates')) {
      own(a['content_sha256'], a['blob_id']);
    }
    final replacements = <String, Map<String, Object?>>{};
    final index = <String, Map<String, Object?>>{};
    final files = <String, File>{};
    final temp = await Directory(p.join(work.path, 'previews')).create();
    for (final b in blobs) {
      final id = b['id'], mime = b['mime_type'];
      final size = b['byte_size'];
      if (id is! String || !_sha.hasMatch(id) || !eligible.contains(id) ||
          id != b['original_sha256'] || !_extensions.containsKey(mime) ||
          b['original_path'] != 'originals/$id.${_extensions[mime]}' ||
          size is! int || size <= 0 || size > _limit ||
          !_validSize(b['width'], b['height'])) continue;
      final source = await storage.fileFor(b['original_path'] as String);
      if (await source.length() != size) continue;
      // Light export must not conceal a missing or mismatched shared preview
      // that normal validation would have rejected.
      final oldThumb = b['thumbnail_path'];
      if (oldThumb != b['original_path']) {
        if (oldThumb != 'thumbnails/${b['thumbnail_sha256']}.png') continue;
        final file = await storage.fileFor(oldThumb as String);
        if (!await file.exists() ||
            await MediaBlobStorage.contentSha256(file) != b['thumbnail_sha256']) continue;
      } else if (b['thumbnail_sha256'] != id) {
        continue;
      }
      final thumb = await _preview(source, temp, id);
      if (thumb == null || (owners[thumb.id] ?? id) != id || !occupied.add(thumb.id)) continue;
      final path = 'originals/${thumb.id}.png';
      final bytes = await thumb.file.length();
      files[path] = thumb.file;
      index[thumb.id] = {
        'sha256': id, 'mime': mime, 'bytes': size,
        'width': b['width'], 'height': b['height'],
      };
      replacements[id] = {
        'id': thumb.id, 'original_sha256': thumb.id, 'original_path': path,
        'thumbnail_sha256': thumb.id, 'thumbnail_path': path,
        'thumbnail_byte_size': 0, 'mime_type': 'image/png', 'byte_size': bytes,
        'width': thumb.width, 'height': thumb.height,
      };
    }
    if (index.isNotEmpty) {
      _chatPreviewCount = replacements.keys.where(_chatIds.contains).length;
      backup[indexKey] = index;
      _replace(tables, replacements);
    }
    return files;
  }

  // The on-disk graph remains complete even for older readers: use the
  // validated original as its own preview, exactly like island photos.
  // Only change the private export projection. Never drop a light preview,
  // a shared/protected owner's image, or the sole surviving copy.
  static const thumbnailKey = 'rebuild_album_thumbnails_v1';

  Future<void> omitRebuildable(Map backup) async {
    final tables = backup['tables'] as Map;
    final candidates = _candidates;
    if (candidates == null || candidates.isEmpty) return;
    final used = {for (final a in _rows(tables, 'companion_album_candidates'))
      a['content_sha256']};
    final rebuild = <String>[];
    final changes = <String, Map<String, Object?>>{};
    for (final b in _rows(tables, 'media_blobs')) {
      final id = b['id'], mime = b['mime_type'];
      // Keep existing thumbnails for full saves and uncompacted shared chat
      // images. Earlier readers cannot rebuild this type of shared thumbnail.
      if (id is! String || !candidates.contains(id) || _chatIds.contains(id) || !_sha.hasMatch(id) ||
          (used.contains(id) && b['thumbnail_sha256'] != id) ||
          !_extensions.containsKey(mime) ||
          b['original_path'] != 'originals/$id.${_extensions[mime]}' ||
          b['original_sha256'] != id || !_validSize(b['width'], b['height']) ||
          b['byte_size'] is! int || (b['byte_size'] as int) > _limit ||
          b['thumbnail_path'] != 'thumbnails/${b['thumbnail_sha256']}.png') continue;
      final old = await storage.fileFor(b['thumbnail_path'] as String);
      if (!await old.exists() ||
          await MediaBlobStorage.contentSha256(old) != b['thumbnail_sha256']) {
        throw const FormatException('图片预览校验失败，请先检查原存档');
      }
      // Two paths can hold identical PNG bytes. Aliasing those preserves the
      // album digest and the exact preview, with no decode during recovery.
      if (id != b['thumbnail_sha256']) rebuild.add(id);
      changes[id] = {...Map<String, Object?>.from(b),
        'thumbnail_path': b['original_path'], 'thumbnail_sha256': id,
        'thumbnail_byte_size': 0};
    }
    if (changes.isEmpty) return;
    _replace(tables, changes);
    if (rebuild.isNotEmpty) backup[thumbnailKey] = rebuild;
  }

  /// Rebuild one small PNG at a time in the isolated, validated import tree.
  /// A decoder that cannot resize, or a digest shared with a different owner,
  /// leaves the original-as-preview representation intact.
  static Future<({int bytes, int files})> rebuild(
      Map backup, Directory root, Map<String, String> hashes,
      {required int maxBytes, required int maxFiles}) async {
    final ids = backup.remove(thumbnailKey);
    if (ids is! List || ids.isEmpty) return (bytes: 0, files: 0);
    final tables = backup['tables'] as Map;
    final wanted = ids.whereType<String>().toSet().intersection(_eligible(tables));
    final blobs = _rows(tables, 'media_blobs');
    final used = <Object?>{
      for (final b in blobs) ...[b['id'], b['thumbnail_sha256']],
      for (final a in _rows(tables, 'companion_album_candidates')) a['content_sha256'],
    };
    final changes = <String, Map<String, Object?>>{};
    final out = await Directory(p.join(root.path, 'derived')).create();
    var extra = 0;
    for (final b in blobs) {
      if (changes.length >= maxFiles || extra >= maxBytes) break;
      final id = b['id'], original = b['original_path'], mime = b['mime_type'];
      if (id is! String || !wanted.contains(id) || !_sha.hasMatch(id) ||
          !_extensions.containsKey(mime) ||
          original != 'originals/$id.${_extensions[mime]}' ||
          b['thumbnail_path'] != original || hashes[original] != id ||
          !_validSize(b['width'], b['height'])) continue;
      final file = File(p.join(root.path, 'media', original as String));
      if (await file.length() > _limit) continue;
      final result = await _preview(file, out, id);
      if (result == null || !used.add(result.id)) continue;
      final bytes = await result.file.length();
      final path = 'thumbnails/${result.id}.png';
      if (extra + bytes > maxBytes || hashes.containsKey(path)) continue;
      final dest = File(p.join(root.path, 'media', path));
      await dest.parent.create(recursive: true);
      await result.file.rename(dest.path);
      hashes[path] = result.id;
      changes[id] = {...Map<String, Object?>.from(b),
        'thumbnail_path': path, 'thumbnail_sha256': result.id, 'thumbnail_byte_size': bytes};
      extra += bytes;
    }
    _replace(tables, changes);
    return (bytes: extra, files: changes.length);
  }

  static bool _validSize(Object? w, Object? h) =>
      w is int && h is int && w > 0 && h > 0 && w <= 64000000 &&
      h <= 64000000 && w * h <= 64000000;

  // Only these references can be changed. Retain unrelated rows and avoid
  // mutating sqflite's immutable query results or the live database.
  static void _replace(Map tables, Map<String, Map<String, Object?>> changes) {
    if (changes.isEmpty) return;
    void rewrite(String table, Map Function(Map) update) {
      tables[table] = [for (final row in (tables[table] as List)) update(row as Map)];
    }
    rewrite('media_blobs', (r) {
      final b = changes[r['id']];
      return b == null ? r : {...Map<String, Object?>.from(r), ...b};
    });
    for (final table in ['message_attachments', 'companion_album_candidates']) {
      final album = table == 'companion_album_candidates';
      rewrite(table, (r) {
        final b = changes[r['blob_id']];
        if (b == null || album && r['lifecycle_state'] != 'saved') return r;
        return {
          ...Map<String, Object?>.from(r),
          'blob_id': b['id'], 'width': b['width'], 'height': b['height'],
          'original_path': 'media/${b['original_path']}',
          'thumbnail_path': 'media/${b['thumbnail_path']}',
          if (album) ...{
            'original_content_sha256': b['id'], 'content_sha256': b['thumbnail_sha256'],
            'original_mime_type': b['mime_type'], 'original_byte_size': b['byte_size'],
          } else ...{'mime_type': b['mime_type'], 'byte_size': b['byte_size']},
        };
      });
    }
    rewrite('settings', (r) {
      final key = r['key'].toString();
      if (key.startsWith(IllustrationJob.diaryMediaPrefix)) {
        final b = changes[r['value']];
        if (b != null) return {...Map<String, Object?>.from(r), 'value': b['id']};
      } else if (key.startsWith(IllustrationJob.keyPrefix)) {
        final job = IllustrationJob.decode(r['value']?.toString());
        final b = changes[job?['blob_id']];
        if (job != null && b != null) {
          return {...Map<String, Object?>.from(r), 'value': jsonEncode({...job, 'blob_id': b['id']})};
        }
      }
      return r;
    });
  }

  /// Validate the entire index before looking up any local data. The archive
  /// cannot supply a filesystem path, document URI or requested destination.
  static Map<String, Map> validate(Map backup) {
    final raw = backup[indexKey];
    if (raw is! Map || raw.isEmpty) throw const FormatException('轻量备份未提供图片索引');
    final tables = backup['tables'] as Map;
    final blobs = {for (final row in _rows(tables, 'media_blobs')) row['id']: row};
    // A previous export can be read after reinstall or after opting out.
    // Restore does not publish files or change this device's preferences.
    final eligible = _eligible(tables, chatIds: <String>{});
    final occupied = <Object?>{
      ...blobs.keys,
      for (final row in blobs.values) row['thumbnail_sha256'],
      for (final row in _rows(tables, 'companion_album_candidates')) row['content_sha256'],
    };
    final index = <String, Map>{};
    for (final e in raw.entries) {
      final preview = e.key, item = e.value;
      final b = blobs[preview];
      if (preview is! String || !_sha.hasMatch(preview) || !eligible.contains(preview) ||
          b == null || b['original_path'] != 'originals/$preview.png' ||
          b['thumbnail_path'] != b['original_path'] || b['mime_type'] != 'image/png' ||
          !_validSize(b['width'], b['height']) ||
          (b['width'] as int) > 256 || (b['height'] as int) > 256 ||
          item is! Map || item.length != 5 || item['sha256'] is! String ||
          !_sha.hasMatch(item['sha256'] as String) || !occupied.add(item['sha256']) ||
          !_extensions.containsKey(item['mime']) || item['bytes'] is! int ||
          (item['bytes'] as int) <= 0 || (item['bytes'] as int) > _limit ||
          !_validSize(item['width'], item['height'])) {
        throw const FormatException('轻量备份的图片引用无效');
      }
      index[preview] = item;
    }
    return index;
  }

  // Resolve to a file owned by the *staging* directory. Never edit live
  // blobs or the user's public library, even when the user cancels later.
  Future<({int bytes, int unresolved})> expand({
    required Map backup,
    required Map<String, Map> index,
    required Directory media,
    required Map<String, String> hashes,
    required int maxExtraBytes,
  }) async {
    final tables = backup['tables'] as Map;
    final replacements = <String, Map<String, Object?>>{};
    final missing = <Map<String, Object?>>[];
    var extra = 0;
    for (final entry in index.entries) {
      final preview = entry.key, info = entry.value;
      final sha = info['sha256'] as String;
      final path = 'originals/$sha.${_extensions[info['mime']]}';
      final original = File(p.join(media.path, path));
      final small = 'originals/$preview.png';
      final thumb = 'thumbnails/$preview.png';
      if (hashes.containsKey(path) || hashes.containsKey(thumb) ||
          hashes[small] != preview || await original.exists()) {
        throw const FormatException('轻量备份的图片文件冲突');
      }
      final size = info['bytes'] as int;
      if (extra + size > maxExtraBytes) throw const FormatException('本机图片总量超过恢复上限');
      // An intact private original wins on same-device rollback even if the
      // public copy was moved. Never overwrite it with a smaller preview.
      final local = await storage.fileFor(path);
      final localReady =
          await FileSystemEntity.type(local.path, followLinks: false) == FileSystemEntityType.file &&
          await local.length() == size && await MediaBlobStorage.contentSha256(local) == sha;
      try {
        await space.requireRoom('恢复原图', localReady ? size : size * 2, files: localReady ? 1 : 2);
      } on FileSystemException {
        // A missing image needs no extra storage. Only probe on a shortage,
        // never silently lose an available original just to make it fit.
        if (localReady || await library.canReadOriginal(sha)) rethrow;
        missing.add({'key': '$marker$preview', 'value': sha});
        continue;
      }
      if (localReady) {
        await local.copy(original.path);
      } else {
        await library.copyOriginal(sha, original);
      }
      if (!await original.exists() || await original.length() != size ||
          await MediaBlobStorage.contentSha256(original) != sha) {
        if (await original.exists()) await original.delete();
        missing.add({'key': '$marker$preview', 'value': sha});
        continue;
      }
      // Retain the small preview for rendering; account for the extra original
      // in the swap's free-space preflight just like a normal complete backup.
      final file = File(p.join(media.path, small));
      final target = File(p.join(media.path, thumb));
      await target.parent.create(recursive: true);
      await file.rename(target.path);
      hashes.remove(small);
      hashes[thumb] = preview;
      hashes[path] = sha;
      replacements[preview] = {
        'id': sha, 'original_sha256': sha, 'original_path': path,
        'thumbnail_path': thumb, 'thumbnail_sha256': preview,
        'thumbnail_byte_size': await target.length(),
        'width': info['width'], 'height': info['height'],
        'byte_size': size, 'mime_type': info['mime'],
      };
      extra += size;
    }
    _replace(tables, replacements);
    if (missing.isNotEmpty) {
      tables['settings'] = [...tables['settings'] as List, ...missing];
    }
    return (bytes: extra, unresolved: missing.length);
  }
}
