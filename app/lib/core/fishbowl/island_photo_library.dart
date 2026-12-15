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
import 'island_nickname.dart';

class IslandChatPhoto {
  const IslandChatPhoto(this.description, this.load);
  final String description;
  final Future<List<int>> Function() load;
}

/// The source is always revalidated against the current fish by IslandAlbum.
/// Do not substitute a newer album entry for a missing chat attachment.
extension IslandChatReadback on IslandPhotoLibrary {
  Future<
    ({
      String albumId,
      String identity,
      Future<List<int>> Function() read,
      Future<bool> Function() current,
    })
  >
  sentPhotoForVision({
    required DateTime beforeAt,
    required int resetAt,
    String? messageId,
  }) async {
    const prefix = 'assistant_album_image:';
    final sql = await db.database;
    final scope = messageId == null ? '' : 'AND m.id=? ';
    final rows = await sql.rawQuery(
      'SELECT a.* FROM messages m JOIN message_attachments a ON a.message_id=m.id '
      "WHERE m.role='assistant' AND m.created_at>=? AND m.created_at<? "
      "AND a.kind='image' AND a.source GLOB 'assistant_album_image:island-*' "
      '$scope'
      'ORDER BY m.created_at DESC,m.rowid DESC,a.created_at DESC LIMIT 2',
      [
        resetAt,
        beforeAt.millisecondsSinceEpoch,
        if (messageId != null) messageId,
      ],
    );
    if (rows.isEmpty)
      throw const IslandError('这段聊天里没有找到对应的已发岛照。', code: 'photo_selection');
    if (rows.length > 1 &&
        rows.first['message_id'] == rows.last['message_id']) {
      throw const IslandError('那条消息里有多张岛照，需要再指定哪一张。', code: 'photo_selection');
    }
    final photo = MessageAttachment.fromDb(rows.first);
    final album = photo.source.substring(prefix.length);
    final identity = album.substring(
      IslandPhotoLibrary.remote(album)
          ? IslandPhotoLibrary.remotePrefix.length
          : 'island-'.length,
    );
    final hash = RegExp(r'^[0-9a-f]{64}$');
    if (!hash.hasMatch(identity) ||
        !hash.hasMatch(photo.blobId) ||
        !MediaBlobStorage.isMediaReference(photo.originalPath) ||
        photo.byteSize < 12 ||
        photo.byteSize > 8 * 1024 * 1024) {
      throw const IslandError('这张岛照没有可核实的聊天原图。', code: 'photo_selection');
    }
    // Verify the original's ownership and digest; never pass a thumbnail or a
    // path taken verbatim from the transcript to the vision service.
    Future<bool> current() async {
      final found = await (await db.database).rawQuery(
        'SELECT 1 FROM message_attachments a JOIN messages m ON m.id=a.message_id '
        'JOIN media_blobs b ON b.id=a.blob_id '
        "WHERE a.id=? AND a.message_id=? AND a.kind='image' AND m.role='assistant' "
        'AND m.created_at>=? AND m.created_at<? AND a.source=? AND a.blob_id=? '
        'AND a.original_path=? AND b.original_sha256=a.blob_id AND b.message_ref_count>0 '
        'AND b.byte_size=? AND b.original_path=? LIMIT 1',
        [
          photo.id,
          photo.messageId,
          resetAt,
          beforeAt.millisecondsSinceEpoch,
          photo.source,
          photo.blobId,
          photo.originalPath,
          photo.byteSize,
          MediaBlobStorage.requireMediaReferencePath(photo.originalPath),
        ],
      );
      return found.isNotEmpty;
    }

    Future<List<int>> read() async {
      try {
        final file = await MessageAttachmentStorage(
          db: db,
        ).fileFor(photo.originalPath);
        if (await file.length() == photo.byteSize) {
          final bytes = await file.readAsBytes();
          if (bytes.length == photo.byteSize &&
              sha256.convert(bytes).toString() == photo.blobId &&
              IslandPhotoLibrary.mime(bytes) == photo.mimeType) {
            return bytes;
          }
        }
      } catch (_) {
        // Never leak the local file path into model context or a chat.
      }
      throw const IslandError('没有找到完整可读的岛照原图。', code: 'photo_selection');
    }

    return (albumId: album, identity: identity, read: read, current: current);
  }
}

/// An album URL is a capability. Do not put the URL, access code or raw item
/// number in the main DB, conversation, photo caption, or a transferred backup.
class IslandPhotoLibrary {
  IslandPhotoLibrary({AppDatabase? database})
    : db = database ?? AppDatabase.instance;
  final AppDatabase db;
  static const source = 'fishbowl_photo';
  static const tags = ['self_image', 'anime'];

  // The island inbox holds a stable opaque key. There is no app album row
  // for this image. A capability is live only during this attachment call.
  static const remotePrefix = 'island-photo-';
  static bool remote(String id) => id.startsWith(remotePrefix);

  Future<String> photoId(String identity) async {
    final legacy = await db.companionAlbumItemForSource(source, identity);
    if (legacy != null) {
      _check(legacy);
      return legacy.id;
    }
    return '$remotePrefix$identity';
  }

  final _sources = <String, IslandChatPhoto>{};

  Future<void> attachPhoto(
    String id,
    IslandChatPhoto photo,
    Future<void> Function(String) attach,
  ) async {
    _sources[id] = photo;
    try {
      await attach(id);
    } finally {
      _sources.remove(id);
    }
  }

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

  /// [items] is the verified album page, newest first. A model can shorten
  /// a request for a photo, but never discard a condition from the owner.
  static Map? selectExisting(
    List<Map> items,
    String query, {
    String ownerRequest = '',
    bool requireUnique = false,
  }) {
    if (items.isEmpty) return null;
    final owner = islandNameMentions(islandText(ownerRequest, 2000));
    final plan = islandNameMentions(islandText(query, 120));
    final text = '$owner $plan';
    final ids = _itemId.allMatches(text).map((m) => m[0]!).toSet();
    if (ids.length > 1 || text.replaceAll(_itemId, '').contains('al_')) {
      return null;
    }
    final ordinals = _ordinal.allMatches(text).map((m) {
      final value = m[1]!;
      return int.tryParse(value) ?? '一二三四五六七八九十'.indexOf(value) + 1;
    }).toSet();
    if (ordinals.length > 1 ||
        RegExp(r'第[^，。！？!?]{0,16}张').hasMatch(text.replaceAll(_ordinal, ''))) {
      return null;
    }
    final group = _group.hasMatch(text);
    final solo = RegExp('单人照|自拍|独照|个人照|单独照').hasMatch(text);
    final art = RegExp('艺术照|写真').hasMatch(text);
    final plain = text.contains('普通照');
    final painting = _painting.hasMatch(text) || plan == '画' || owner == '画';
    final photo = group || solo || art || plain || text.contains('照片');
    if (painting && photo || group && solo || art && plain) return null;
    final anyKind = ids.isNotEmpty || RegExp('图片|原图').hasMatch(text);
    final terms = <String>{};
    final named = <String>{};
    // Resolve full names before removing request verbs (e.g. 张 in 张三).
    // Longest first keeps an overlapping 阿鲸鱼 distinct from 阿鲸.
    final roster =
        {
            for (final item in items)
              if (item['kind'] == 'photo') ..._people(item),
          }.where((name) => name.runes.length > 1).toList()
          ..sort((a, b) => b.length.compareTo(a.length));
    for (var input in [owner, plan]) {
      if (group) {
        for (final name in roster) {
          if (input.contains(name)) {
            named.add(name);
            input = input.replaceAll(name, ' ');
          }
        }
      }
      final stripped = input
          .replaceAll(_itemId, '')
          .replaceAll(_ordinal, '')
          .replaceAll(_painting, '')
          .replaceAll(_group, '')
          .replaceAll(_filler, ' ');
      for (final part in stripped.split(
        RegExp(r'[\s，。！？?!、,；;“”「」《》]+|以及|跟|与|和'),
      )) {
        if (part.isNotEmpty && part != '画') terms.add(part);
      }
    }
    final matches = items.where((item) {
      if (painting
          ? item['kind'] != 'paint'
          : (photo || !anyKind) && item['kind'] != 'photo') {
        return false;
      }
      final names = _people(item);
      final title = safeText(item['what']);
      final together = names.isNotEmpty || _group.hasMatch(title);
      if (group && !together || solo && together) return false;
      if (named.isNotEmpty &&
          (names.isNotEmpty
              ? !names.containsAll(named)
              : !named.every(title.contains))) {
        return false;
      }
      final isArt = item['style'] == 'art' || RegExp('艺术照|写真').hasMatch(title);
      if (art && !isArt || plain && isArt) return false;
      final occasion = safeText(item['occasion']);
      for (final term in terms) {
        if (names.contains(term)) continue;
        // A partial match of 阿鲸 in the participant 阿鲸鱼 is not evidence.
        if (!title.contains(term) && !occasion.contains(term)) return false;
      }
      return true;
    });
    if (ordinals.isNotEmpty) {
      final selected = matches.elementAtOrNull(ordinals.single - 1);
      if (ids.isNotEmpty && selected?['item_id'] != ids.single) return null;
      return selected;
    }
    if (ids.isNotEmpty) {
      return matches.where((item) => item['item_id'] == ids.single).firstOrNull;
    }
    if (requireUnique && matches.skip(1).isNotEmpty) {
      throw const IslandError(
        '找到了多张符合条件的岛照，需要再指定第几张或哪一张。',
        code: 'photo_selection',
      );
    }
    return matches.firstOrNull;
  }

  /// Strip the question about pixels only for readback. Both the owner's
  /// identifying terms and the tool query must still match the same item.
  static Map? selectForVision(List<Map> items, String query, String owner) {
    String selection(String text) {
      final value = text
          .trim()
          .replaceAll(RegExp(r'(?:鱼缸岛|鲸鱼岛)(?:里|上|内)'), ' ')
          .replaceFirst(RegExp(r'吗[？?。!！]*$'), '')
          .replaceAll(
            RegExp(
              r'(?:能不能|可不可以|可以|你能|请|帮我|麻烦你|你)?(?:去|再)?'
              r'(?:看一下|看一看|看看|瞧瞧|读一下|识别|分析|描述|评价|欣赏)(?:一下|下)?'
              r'|(?:照片|图片)?(?:编号|ID)[：:\s]*(?=al_)',
              caseSensitive: false,
            ),
            ' ',
          );
      // Keep the named subject, kind and ordinal. A question about clothing
      // or scenery after “照片里” is not another title filter.
      final end = RegExp(
        r'(?:(?:照片|合影|合照|原图|图片|艺术照|普通照|自拍|画像|画作|那张|这张)'
        r'(?=里|中|上|[，,。！？!?]|好看|好不好看|怎么样|的内容|的画面)'
        r'|al_[0-9a-f]{16}(?=[^0-9a-zA-Z_]|$))',
      ).firstMatch(value);
      if (end != null) {
        final tail = value.substring(end.end);
        if (!_itemId.hasMatch(tail) && !_ordinal.hasMatch(tail)) {
          return value.substring(0, end.end);
        }
      }
      return value;
    }

    final requested = selection(owner);
    final plan = selection(query);
    final latest = RegExp('最新|最近|刚刚|刚才').hasMatch(requested);
    return selectExisting(
      items,
      plan,
      ownerRequest: requested,
      requireUnique: !latest,
    );
  }

  static Set<String> _people(Map item) {
    final who = item['with'];
    return who is List
        ? who
              .map(
                (p) => islandNickname(safeText(p is Map ? p['name'] : p, 64)),
              )
              .where((name) => name.isNotEmpty)
              .toSet()
        : const <String>{};
  }

  static final _itemId = RegExp(r'al_[0-9a-f]{16}(?![0-9a-zA-Z_])');
  static final _ordinal = RegExp(r'第\s*([1-9][0-9]?|[一二三四五六七八九十])\s*张');
  static final _group = RegExp('合照|合影|同框');
  static final _painting = RegExp(
    '定制绘画|定制的?那幅画|定制的?画|画的画|绘画|画作|画像|画的|张画|那幅画|这幅画|幅画|的画',
  );
  static final _filler = RegExp(
    r'鱼缸岛|鲸鱼岛|岛上|岛里|相册里|相册|里面|里的|最新|最近|刚才|刚刚|之前|上次|'
    r'给我看看|发给我|发过来|传过来|拿来|发我|给我|给你|给他|分享|看一下|看一看|看看|看下|一下|一张|那张|这张|'
    r'拍摄|拍过|拍下|拍的|照片|图片|原图|普通照|艺术照|写真|单人照|个人照|单独照|独照|自拍|'
    r'小鲸鱼|麻烦|请你|帮我|来张|那幅|一幅|这幅|一起|一块|[在把将你我的发传给请呢呀吧啊哦嘛来张拍晒看]',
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
      'category': tags.first,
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
    PendingMediaOwner pending, {
    Future<IslandChatPhoto> Function(String)? resolve,
  }) async {
    if (remote(albumId)) {
      final photo = _sources[albumId] ?? await resolve?.call(albumId);
      if (photo == null) throw const IslandError('这张岛照的分享已结束。');
      final bytes = await photo.load();
      final storage = MessageAttachmentStorage(db: db);
      final draft = await storage.prepareImageBytes(
        bytes: bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
        source: 'assistant_album_image:$albumId',
        mimeType: mime(bytes),
        previewFromOriginal: true,
      );
      final attachment = await storage.commitDraft(
        draft,
        messageId: messageId,
        pendingOwner: pending,
      );
      return attachment.copyWith(
        visionStatus: MessageAttachment.visionCompletedStatus,
        visionSummary: '岛上相册说明（未识图）· ${safeText(photo.description)}',
        visionModel: 'album_index',
        visionUpdatedAt: DateTime.now(),
      );
    }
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
