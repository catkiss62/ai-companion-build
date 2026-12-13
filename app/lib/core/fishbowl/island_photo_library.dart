import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../database/app_database.dart';
import '../models/companion_album.dart';
import '../models/media_blob.dart';
import '../models/message_attachment.dart';
import '../storage/companion_album_storage.dart';
import '../storage/media_blob_storage.dart';
import '../storage/message_attachment_storage.dart';
import '../storage/pending_media_owner.dart';
import '../storage/shared_media_lock.dart';
import 'island_client.dart';

/// An album URL is a capability. Do not put the URL, access code or raw item
/// number in the main DB, conversation, photo caption, or a transferred backup.
class IslandPhotoLibrary {
  IslandPhotoLibrary({AppDatabase? database})
    : db = database ?? AppDatabase.instance;
  final AppDatabase db;
  static const source = 'fishbowl_photo';
  static const tags = ['fishbowl', 'self_image', 'anime'];

  static String key(String fish, String item) =>
      sha256.convert(utf8.encode('$fish/$item')).toString();

  static String safeText(Object? text, [int length = 200]) =>
      String.fromCharCodes(
        islandText(text, length * 2)
            .replaceAll(
              RegExp(
                r'https?://[^\s]+|al_[0-9a-fA-F]{16}',
                caseSensitive: false,
              ),
              '',
            )
            .replaceAll(RegExp(r'[<>{}]'), ' ')
            .trim()
            .replaceAll(RegExp(r'\s+'), ' ')
            .runes
            .take(length),
      );

  static String caption(Map item) {
    final people = item['with'];
    final who = people is List
        ? people
              .whereType<Map>()
              .take(5)
              .map((p) => safeText(p['name'], 16))
              .where((e) => e.isNotEmpty)
              .join('、')
        : '';
    final name = safeText(item['what'], 66);
    final occasion = safeText(item['occasion'], 48);
    final type = item['kind'] == 'paint' ? '绘画' : '照片';
    return [
      '鱼缸岛 · ${name.isEmpty ? type : name}',
      if (who.isNotEmpty) '和$who',
      if (occasion.isNotEmpty) occasion,
    ].join(' · ');
  }

  static String mime(List<int> raw) {
    if (raw.length < 12 || raw.length > 8 * 1024 * 1024) {
      throw const IslandError('岛上图片大小不合适。');
    }
    bool starts(List<int> bytes, [int index = 0]) {
      for (int j = 0; j < bytes.length; j++) {
        if (raw[index + j] != bytes[j]) return false;
      }
      return true;
    }

    if (starts([137, 80, 78, 71, 13, 10, 26, 10])) return 'image/png';
    if (starts([255, 216, 255])) return 'image/jpeg';
    if (starts([82, 73, 70, 70]) && starts([87, 69, 66, 80], 8)) {
      return 'image/webp';
    }
    throw const IslandError('岛上返回的文件不是可用的照片。');
  }

  /// Deduplication can give two island originals a single album row. The
  /// stored row ID is a local file reference, never the other fish's key.
  Future<CompanionAlbumItem?> restoreItem(String identity, String album) async {
    final exact = await db.companionAlbumItemForSource(source, identity);
    if (exact != null || album.isEmpty || album == 'island-$identity') {
      return exact;
    }
    final rows = await (await db.database).query(
      'companion_album_candidates',
      where: 'id=?',
      whereArgs: [album],
      limit: 1,
    );
    return rows.isEmpty ? null : CompanionAlbumItem.fromDb(rows.single);
  }

  static bool restorable(CompanionAlbumItem item) =>
      !item.nsfw &&
      item.lifecycle == CompanionAlbumItem.saved &&
      item.hasOriginal &&
      item.blobId.isNotEmpty;

  static void _check(CompanionAlbumItem item) {
    if (!restorable(item)) {
      throw const IslandError('这张照片在本机已不可用。', code: 'LOCAL_PHOTO_UNAVAILABLE');
    }
  }

  Future<String> importPhoto({
    required String fish,
    required Map item,
    required Future<List<int>> Function(String id) download,
    required Future<bool> Function() current,
  }) async {
    final id = item['item_id'] as String;
    final identity = key(fish, id);
    final fence = await db.captureBrainWorkFence();
    if (fence == null) throw const IslandError('设备暂停中。');
    if (!await current() || !await fence.matches(await db.database)) {
      throw const IslandError('同步已暂停。');
    }
    final saved = await db.companionAlbumItemForSource(source, identity);
    if (saved != null) {
      _check(saved);
      final original = await CompanionAlbumStorage(
        db: db,
      ).fileFor(saved.originalPath);
      if (await original.exists() &&
          await MediaBlobStorage.contentSha256(original) ==
              saved.originalContentSha256) {
        return saved.id;
      }
    }
    final bytes = await download(id);
    if (!await current()) throw const IslandError('同步已暂停。');
    final storage = MessageAttachmentStorage(db: db);
    final draft = await storage.prepareImageBytes(
      bytes: Uint8List.fromList(bytes),
      source: source,
      mimeType: mime(bytes),
    );
    try {
      return await SharedMediaLock.run(() async {
        if (!await current() || !await fence.matches(await db.database)) {
          throw const IslandError('同步已暂停。');
        }
        final stored = await storage.blobStorage.store(
          original: draft.originalFile,
          thumbnail: draft.thumbnailFile,
          mimeType: draft.mimeType,
          width: draft.width,
          height: draft.height,
          createdAt: draft.createdAt,
        );
        await db.registerMediaBlob(stored);
        try {
          final blob = await db.mediaBlobById(stored.id);
          if (blob == null || !await current()) {
            throw const IslandError('照片还未完成保存。');
          }
          return await (await db.database).transaction((txn) async {
            if (!await fence.matches(txn)) {
              throw const IslandError('设备状态已改变，暂停保存。');
            }
            return publish(txn, blob, identity, caption(item), DateTime.now());
          });
        } finally {
          final unused = await db.removeUnreferencedMediaBlob(stored.id);
          if (unused != null) await storage.blobStorage.deleteBlobFiles(unused);
        }
      }, db: db);
    } finally {
      await storage.discardDraft(draft);
    }
  }

  static Future<String> publish(
    DatabaseExecutor txn,
    MediaBlob blob,
    String identity,
    String description,
    DateTime at,
  ) async {
    final rows = await txn.query(
      'companion_album_candidates',
      where: 'source_kind=? AND source_id=?',
      whereArgs: [source, identity],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final saved = CompanionAlbumItem.fromDb(rows.single);
      _check(saved);
      if (saved.originalContentSha256 != blob.originalSha256) {
        throw const IslandError('同一张岛上照片的内容发生了变化。');
      }
      return saved.id;
    }
    // A thumbnail collision cannot justify sending a different original.
    final existing = await txn.query(
      'companion_album_candidates',
      where: "content_sha256=? AND lifecycle_state IN ('saved','soft_deleted')",
      whereArgs: [blob.thumbnailSha256],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      final saved = CompanionAlbumItem.fromDb(existing.single);
      _check(saved);
      if (saved.originalContentSha256 != blob.originalSha256) {
        throw const IslandError('岛上照片暂时无法与相册原图核对。');
      }
      if (saved.categorySource != 'user' && !tags.every(saved.tags.contains)) {
        await txn.update(
          'companion_album_candidates',
          {
            'user_tags_json': jsonEncode(
              normalizeAlbumTags([...saved.tags, ...tags]),
            ),
            'updated_at': at.millisecondsSinceEpoch,
          },
          where: 'id=?',
          whereArgs: [saved.id],
        );
      }
      return saved.id;
    }
    final now = at.millisecondsSinceEpoch;
    final localId = 'island-$identity';
    await txn.insert('companion_album_candidates', {
      'id': localId,
      'source_kind': source,
      'source_id': identity,
      'title': safeText(description, 100),
      'vision_summary': '岛上相册说明（未识图）· ${safeText(description)}',
      'vision_model': '',
      'ai_reason': '鱼缸岛相册中已完成的作品。',
      'category': 'fishbowl',
      'user_tags_json': jsonEncode(normalizeAlbumTags(tags)),
      'category_source': 'fishbowl',
      'lifecycle_state': 'saved',
      'thumbnail_path': MediaBlobStorage.toReferencePath(blob.thumbnailPath),
      'content_sha256': blob.thumbnailSha256,
      'original_path': MediaBlobStorage.toReferencePath(blob.originalPath),
      'original_content_sha256': blob.originalSha256,
      'original_mime_type': blob.mimeType,
      'original_byte_size': blob.byteSize,
      'original_status': 'stored',
      'blob_id': blob.id,
      'width': blob.width,
      'height': blob.height,
      'created_at': now,
      'updated_at': now,
      'saved_at': now,
      'unread': 1,
    });
    if (await txn.rawUpdate(
          'UPDATE media_blobs SET album_ref_count=album_ref_count+1 WHERE id=?',
          [blob.id],
        ) !=
        1) {
      throw const IslandError('照片文件尚未保存。');
    }
    return localId;
  }

  Future<MessageAttachment> prepare(
    String albumId,
    String messageId,
    PendingMediaOwner pending,
  ) async {
    final rows = await (await db.database).query(
      'companion_album_candidates',
      where: 'id=?',
      whereArgs: [albumId],
      limit: 1,
    );
    if (rows.isEmpty) throw const IslandError('本机相册里找不到这张照片了。');
    final item = CompanionAlbumItem.fromDb(rows.single);
    _check(item);
    final file = await CompanionAlbumStorage(db: db).fileFor(item.originalPath);
    if (await MediaBlobStorage.contentSha256(file) !=
        item.originalContentSha256) {
      throw const IslandError('暂时核对不了照片原图。');
    }
    final ref = await MessageAttachmentStorage(db: db).referenceSharedImage(
      file,
      messageId: messageId,
      source: 'assistant_album_image:${item.id}',
      database: db,
      pendingOwner: pending,
    );
    return ref.copyWith(
      visionStatus: MessageAttachment.visionCompletedStatus,
      visionSummary: item.summary,
      visionModel: 'album_index',
      visionUpdatedAt: DateTime.now(),
    );
  }
}
