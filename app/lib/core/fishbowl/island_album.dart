part of 'island_service.dart';

/// Device-local inbox. Account changes never move a photo to a different fish.
/// The only shared identifier is a hash, not an album download capability.
Future<void> createIslandAlbum(Database db) => db.execute(
  "CREATE TABLE IF NOT EXISTS island_album_inbox("
  "fish TEXT NOT NULL,rid TEXT NOT NULL,at INTEGER NOT NULL,"
  "oid TEXT NOT NULL,identity_hash TEXT NOT NULL,album TEXT NOT NULL DEFAULT '',"
  "commission TEXT NOT NULL DEFAULT '',"
  "attempts INTEGER NOT NULL DEFAULT 0,retry_at INTEGER NOT NULL DEFAULT 0,"
  "PRIMARY KEY(fish,rid))",
);

const _albumReadLimit = 'album:read-limit';
const _islandArtFrames = 4;
bool _temporaryPhotoFailure(IslandError e) =>
    e.retryAfter != null ||
    const {'NETWORK', 'TIMEOUT', 'STALE_ALBUM'}.contains(e.code);

final _islandImageId = RegExp(r'^al_[0-9a-f]{16}$');

Future<void> _enqueueIslandImage(
  DatabaseExecutor txn,
  String fish,
  String rid,
  int at,
  Map data,
) async {
  final order = data['order'] is Map ? data['order'] as Map : const {};
  final id = _islandId(data['item_id'] ?? order['item_id']);
  final oid = _islandId(data['order_id'] ?? order['order_id']);
  final identity = id != null && _islandImageId.hasMatch(id)
      ? IslandPhotoLibrary.key(fish, id)
      : '';
  if (identity.isEmpty && oid == null) return;
  if (oid != null) await _photoShop(txn, fish, oid, {...data, ...order});
  final art = oid != null && _artOrder(data);
  await txn.insert('island_album_inbox', {
    'fish': fish,
    'rid': rid,
    'at': at,
    'oid': oid ?? '',
    'identity_hash': identity,
    // A marker for passive indexing of legacy extras. No follow-up poll.
    if (art) 'art_retry_at': 1,
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
  if (art) {
    await txn.rawUpdate(
      'UPDATE island_album_inbox SET art_retry_at=? WHERE fish=? AND rid=? AND art_retry_at=0',
      [1, fish, rid],
    );
  }
}

List<Map> _islandImages(Map response, String fish) {
  if (response['_staleRead'] == true) {
    throw const IslandError('岛上相册暂时只有缓存，请稍后再试。', code: 'STALE_ALBUM');
  }
  if (response['ok'] == false ||
      (response['fish_id'] != null && response['fish_id'] != fish) ||
      response['items'] is! List) {
    throw const IslandError('这次没能核实岛上相册。');
  }
  return (response['items'] as List)
      .whereType<Map>()
      .where(
        (i) =>
            (i['fish_id'] == null || i['fish_id'] == fish) &&
            i['item_id'] is String &&
            _islandImageId.hasMatch(i['item_id'] as String) &&
            const {'photo', 'paint'}.contains(i['kind']) &&
            (i['state'] == null || i['state'] == 'done') &&
            i['ok'] != false &&
            i['nsfw'] != true &&
            i['private'] != true,
      )
      .toList();
}

/// Only authenticated album entries can supply a file identifier. They stay
/// in memory for this binding and are never forwarded to chat or diagnostics.
final class IslandAlbumSong {
  const IslandAlbumSong._(this._id, this.title);
  final String _id;
  final String title;
}

final _songAlbums = Expando<({String binding, List<IslandAlbumSong> songs})>();

List<IslandAlbumSong> _albumSongs(Map result, String fish) {
  final seen = <String>{};
  final songs = <IslandAlbumSong>[];
  for (final item in (result['items'] as List).whereType<Map>()) {
    final id = item['item_id'];
    if (item['kind'] != 'song' ||
        item['state'] != 'done' ||
        item['ok'] == false ||
        item['private'] == true ||
        item['nsfw'] == true ||
        item['fish_id'] != null && item['fish_id'] != fish ||
        id is! String ||
        !_islandImageId.hasMatch(id)) {
      continue;
    }
    final path = '/town/api/album/$id/file';
    if (item['url'] != path && item['url'] != 'https://fishbowltown.com$path') {
      continue;
    }
    if (!seen.add(id)) continue;
    final raw = islandText(item['what'], 100);
    final title =
        raw.isEmpty ||
            raw.contains(id) ||
            RegExp(
              r'https?://|al_[0-9a-f]{16}',
              caseSensitive: false,
            ).hasMatch(raw)
        ? '岛上的歌 ${songs.length + 1}'
        : raw;
    songs.add(IslandAlbumSong._(id, title));
  }
  return List.unmodifiable(songs);
}

/// Browsing is separate from sharing, paid-order recovery and the local
/// companion album. Only this snapshot knows the authenticated item IDs.
final class IslandOnlinePhoto {
  const IslandOnlinePhoto(this.caption, this.painting, this._load);
  final String caption;
  final bool painting;
  final Future<Uint8List> Function(bool) _load;

  Future<Uint8List> thumbnail() => _load(true);
  Future<Uint8List> original() => _load(false);
}

final class IslandOnlineSong {
  const IslandOnlineSong(this.title, this.load);
  final String title;
  final Future<List<int>> Function() load;
}

final class IslandOnlineAlbum {
  const IslandOnlineAlbum(this.photos, this.current, {
    this.songs = const [], this.loadMore, this.atLimit = false,
  });
  final List<IslandOnlinePhoto> photos;
  final List<IslandOnlineSong> songs;
  final Future<bool> Function() current;
  final Future<IslandOnlineAlbum> Function()? loadMore;
  final bool atLimit;
}

// Only use the selected authenticated item and an exact completed order.
// Titles, names and a missing style do not identify an ordinary photo.
Future<String> _selectedPhotoCategory(
  DatabaseExecutor db,
  String fish,
  Map item,
) async {
  if (!_galleryLive(item, fish) || isGalleryRetail(item)) return '';
  if (item['kind'] == 'paint') return 'paint';
  if (item['kind'] != 'photo') return '';
  final style = switch (item['style']) {
    'plain' => 'photo',
    'art' => 'art',
    _ => '',
  };
  final order = item['order_id'];
  final payer = item['paid_by'];
  if (!_mediaId(order) ||
      payer != null && (payer is! Map || payer['fish_id'] != fish)) {
    return style;
  }
  final rows = await db.query(
    'island_media_requests',
    columns: ['category'],
    where: "fish=? AND oid=? AND phase='done'",
    whereArgs: [fish, order],
  );
  final category = rows.singleOrNull?['category'] as String?;
  if (category == null) return style;
  if (category != 'photo' && category != 'art') return '';
  return style.isEmpty || style == category ? category : '';
}

// Null means that ownership must be rechecked against the album. An empty
// category is still a valid chat original, with no provable order type.
Future<String?> _sharedPhotoCategory(
  DatabaseExecutor db,
  String fish,
  String identity,
  String album,
) async {
  final known = await db.rawQuery("""
    SELECT i.rid,i.oid,i.commission!='' AS painting,m.category
    FROM island_album_inbox i LEFT JOIN island_media_requests m
      ON m.fish=i.fish AND m.oid=i.oid AND m.oid!='' AND m.phase='done'
    WHERE i.fish=? AND i.identity_hash=? AND i.album=?
  """, [fish, identity, album]);
  if (known.isEmpty) return null;
  final categories = <String>{};
  final parts = <String>{};
  for (final row in known) {
    final rid = row['rid'] as String;
    final oid = row['oid'] as String;
    if (oid.isEmpty && rid.startsWith('part:')) {
      parts.add(rid);
      continue;
    }
    if (!_mediaId(oid)) continue;
    final category = row['category'] as String?;
    if (row['painting'] == 1 || category == 'paint' && rid != 'asked:$identity') {
      // A preceding generic receipt can own the same commission manifest.
      final roots = ['event:paint_commission:$oid', 'event:media:$oid'];
      if (!roots.any((root) =>
          rid == root || rid == '${_imagePartPrefix(fish, root)}$identity')) {
        continue;
      }
      categories.add('paint');
    } else if (rid != 'event:media:$oid' && rid != 'asked:$identity') {
      continue;
    }
    if (category != null && const {'photo', 'art', 'paint'}.contains(category)) {
      categories.add(category);
    }
  }
  if (parts.isNotEmpty) {
    // Extra prints have a blank oid. Verify the complete child key against
    // its parent, even when several orders used the same subject or title.
    final parents = await db.rawQuery("""
      SELECT i.rid,m.category FROM island_album_inbox i
      JOIN island_media_requests m ON m.fish=i.fish AND m.oid=i.oid
      WHERE i.fish=? AND i.rid='event:media:'||m.oid AND m.phase='done'
        AND m.category IN ('photo','art','paint')
    """, [fish]);
    for (final parent in parents) {
      final prefix = _imagePartPrefix(fish, parent['rid'] as String);
      if (parts.contains('$prefix$identity')) {
        categories.add(parent['category'] as String);
      }
    }
  }
  final category = categories.singleOrNull ?? '';
  return category == 'paint' && IslandPhotoLibrary.remote(album) ? '' : category;
}

extension IslandAlbum on IslandService {
  Future<IslandOnlineAlbum> browseIslandAlbum(String nonce) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    final epoch = (await store.profile(fish, withBudget: false))['epoch'];
    Future<bool> current() async =>
        await activeBinding(nonce) &&
        (await store.profile(fish, withBudget: false))['epoch'] == epoch;
    Future<void> check() async {
      if (!await current()) throw const IslandError('岛上账号或同步状态已变化。');
    }

    // A newer verified window may withdraw media. Recheck references that
    // were already handed to a tile, including after an in-flight transfer.
    var visible = <String, String>{};
    Future<void> authorized(String id, String kind) async {
      await check();
      if (visible[id] != kind) throw const IslandError('相册记录已变化，请重新选择。');
    }

    Future<Uint8List> picture(String id, bool thumb) async {
      await authorized(id, 'image');
      final bytes = await _readIslandFile(fish, id, thumb: thumb);
      await authorized(id, 'image');
      IslandPhotoLibrary.mime(bytes);
      return bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    }

    Future<IslandOnlineAlbum> window(
      int step, Map<String, IslandOnlinePhoto> previous, Set<String> priorIds,
    ) async {
      await check();
      final binding = await _require(nonce, enabled: true);
      if (binding['id'] != fish) throw const IslandError('岛上账号已变化。');
      final limit = IslandClient.albumWindows[step];
      final response = await _readIslandAlbum(fish, binding['token'] as String,
          index: false, window: limit);
      await check();
      // Re-authorize every entry from the newer list. Don't union with old
      // entries: a private or removed item must disappear on the next read.
      final raw = response['items'];
      final page = <String, dynamic>{
        ...response, if (raw is List) 'items': raw.take(limit).toList(),
      };
      final ids = <String>{};
      final items = _islandImages(page, fish)
          .where((m) => ids.add(m['item_id'] as String)).toList();
      int time(Map m) => islandEpoch(m['ts'] ?? m['created_at']) ?? 0;
      final order = List<int>.generate(items.length, (i) => i)
        ..sort((a, b) {
          final byTime = time(items[b]).compareTo(time(items[a]));
          return byTime == 0 ? a.compareTo(b) : byTime;
        });
      final photos = <String, IslandOnlinePhoto>{};
      for (final index in order) {
        final item = items[index];
        final id = item['item_id'] as String;
        final caption = IslandPhotoLibrary.caption(item);
        final painting = item['kind'] == 'paint';
        final old = previous[id];
        photos[id] = old != null && old.caption == caption && old.painting == painting
            ? old : IslandOnlinePhoto(caption, painting, (thumb) => picture(id, thumb));
      }
      final songs = <IslandOnlineSong>[];
      final scopes = {for (final id in photos.keys) id: 'image'};
      for (final song in _albumSongs(page, fish)) {
        if (!ids.add(song._id)) continue;
        scopes[song._id] = 'song';
        songs.add(IslandOnlineSong(song.title, () async {
          Future<void> allowed() => authorized(song._id, 'song');
          await allowed();
          return _readAlbumAudio(fish, song._id, allowed);
        }));
      }
      visible = scopes;
      // Count the mixed list, not just the visible photo/song subset.
      final full = raw is List && raw.length >= limit;
      final grew = step == 0 || ids.difference(priorIds).isNotEmpty;
      final last = step == IslandClient.albumWindows.length - 1;
      return IslandOnlineAlbum(List.unmodifiable(photos.values), current,
          songs: List.unmodifiable(songs), atLimit: full && grew && last,
          loadMore: full && grew && !last ? () => window(step + 1, photos, ids) : null);
    }

    return window(0, const {}, const {});
  }

  List<IslandAlbumSong> albumSongs(String nonce) {
    final cache = _songAlbums[this];
    return cache != null && cache.binding == nonce ? cache.songs : const [];
  }

  Future<List<int>> readAlbumSong(String nonce, IslandAlbumSong song) async {
    final binding = await _require(nonce, enabled: true);
    final fish = binding['id'] as String;
    if (!albumSongs(nonce).any((it) => it._id == song._id)) {
      throw const IslandError('请刷新相册后再选择歌曲。');
    }
    return _readAlbumAudio(fish, song._id, () async {
      if (!await activeBinding(nonce) ||
          !albumSongs(nonce).any((it) => it._id == song._id)) {
        throw const IslandError('绑定或相册已变化，已停止加载。');
      }
    });
  }

  Future<List<int>> _readAlbumAudio(
      String fish, String id, Future<void> Function() check) async {
    await _readReady(fish, _albumReadLimit);
    try {
      final bytes = await client.albumSongFile(id);
      await check();
      return bytes;
    } on IslandError catch (e) {
      await _readFailure(fish, _albumReadLimit, e);
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _readIslandAlbum(
    String fish,
    String token, {
    bool index = true,
    int? window,
  }) async {
    await _readReady(fish, _albumReadLimit);
    try {
      final b = await _binding();
      final result = window == null
          ? await client.read(IslandRead.album, token)
          : await client.readAlbumWindow(token, window);
      if (index && window == null &&
          b != null &&
          b['id'] == fish &&
          b['token'] == token &&
          result['_staleRead'] != true &&
          result['items'] is List &&
          await activeBinding(b['nonce'] as String)) {
        final images = _islandImages(result, fish);
        _songAlbums[this] = (
          binding: b['nonce'] as String,
          songs: _albumSongs(result, fish),
        );
        await _discoverArtPrints(fish, images);
      }
      return result;
    } on IslandError catch (e) {
      await _readFailure(fish, _albumReadLimit, e);
      rethrow;
    }
  }

  Future<List<int>> _readIslandFile(String fish, String id, {bool thumb = false}) async {
    await _readReady(fish, _albumReadLimit);
    try {
      return await client.albumFile(id, thumb: thumb);
    } on IslandError catch (e) {
      await _readFailure(fish, _albumReadLimit, e);
      rethrow;
    }
  }

  IslandChatPhoto _photoSource(
    String fish,
    Map item,
    Future<bool> Function() current,
  ) => IslandChatPhoto(IslandPhotoLibrary.caption(item), () async {
    if (!await current()) throw const IslandError('照片分享已停止。');
    final bytes = await _readIslandFile(fish, item['item_id'] as String);
    if (!await current()) throw const IslandError('照片分享已停止。');
    return bytes;
  });

  /// Resolve the opaque receipt against this binding's current island album.
  /// Only a selected chat share needs the original, never a sync or a restore.
  Future<IslandChatPhoto> resolveChatPhoto(String albumId) async {
    final b = await _binding();
    if (b == null || !IslandPhotoLibrary.remote(albumId)) {
      throw const IslandError('岛照分享已停止。');
    }
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final epoch = (await store.profile(fish, withBudget: false))['epoch'];
    final identity = albumId.substring(IslandPhotoLibrary.remotePrefix.length);
    Future<bool> valid() async =>
        await activeBinding(nonce) &&
        (await store.profile(fish, withBudget: false))['epoch'] == epoch &&
        !await _imageVetoed(await store.db, fish, identity) &&
        (await (await store.db).query(
          'island_album_inbox',
          columns: ['rid'],
          where: 'fish=? AND identity_hash=? AND album=?',
          whereArgs: [fish, identity, albumId],
          limit: 1,
        )).isNotEmpty;
    if (!await valid()) throw const IslandError('岛照已经切换。');
    final items = _islandImages(
      await _readIslandAlbum(fish, b['token'] as String),
      fish,
    );
    final item = items
        .where(
          (row) =>
              row['kind'] == 'photo' &&
              IslandPhotoLibrary.key(fish, row['item_id'] as String) ==
                  identity,
        )
        .firstOrNull;
    if (item == null) throw const IslandError('暂时没能找到对应的岛照。');
    return _photoSource(fish, item, valid);
  }

  /// Read-only access for an explicit visual question. Do not import, attach,
  /// generate a story or create an order. Never trust a tool-supplied file ID.
  Future<IslandPhotoOriginal> photoForVision(
    String nonce,
    String query, {
    required String ownerRequest,
    required IslandPhotoLibrary library,
    required DateTime beforeAt,
    required bool fromChat,
    String? messageId,
    Future<bool> Function()? cancelled,
  }) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    final epoch = (await store.profile(fish, withBudget: false))['epoch'];
    const stopped = IslandError('这次查看岛照已停止，或照片已不可用。');
    const reset = 'conversation_context_reset_at';
    final fence = await library.db.captureBrainWorkFence(
      settingKeys: const [reset, 'conversation_context_reset_count'],
    );
    if (fence == null) throw stopped;
    Future<bool> valid() async =>
        !(await cancelled?.call() ?? false) &&
        await activeBinding(nonce) &&
        (await store.profile(fish, withBudget: false))['epoch'] == epoch &&
        await library.db.brainWorkFenceCurrent(fence);
    List<Map> making = const [];
    Future<List<Map>> album() async {
      if (!await valid()) throw stopped;
      final response = await _readIslandAlbum(
        fish,
        b['token'] as String,
        index: false,
      );
      if (!await valid()) throw stopped;
      if (response['making'] is List) {
        making = (response['making'] as List).whereType<Map>().where((m) =>
            (m['fish_id'] == null || m['fish_id'] == fish) &&
            m['private'] != true && m['nsfw'] != true &&
            const {'photo', 'paint'}.contains(m['kind'])).toList();
      }
      return _islandImages(response, fish);
    }

    late final String identity;
    late final String albumId;
    late final String description;
    late final String category;
    late final Future<List<int>> Function() load;
    Future<bool> Function()? shared;
    if (fromChat) {
      final photo = await library.sentPhotoForVision(
        messageId: messageId,
        beforeAt: beforeAt,
        resetAt: int.tryParse(fence.expectedSettings[reset] ?? '') ?? 0,
      );
      identity = photo.identity;
      albumId = photo.albumId;
      description = '聊天中已分享的岛照';
      load = photo.read;
      shared = photo.current;
      // The inbox expires after seven days and is local to this installation.
      // If absent, re-establish ownership from this fish's authenticated page,
      // never from the caption, the latest item or an arbitrary URL.
      if (!await valid() ||
          !await shared() ||
          await _imageVetoed(await store.db, fish, identity))
        throw stopped;
      final db = await store.db;
      final known = await _sharedPhotoCategory(db, fish, identity, albumId);
      if (known != null) {
        category = known;
      } else {
        final matches = (await album()).where((row) =>
            IslandPhotoLibrary.key(fish, row['item_id'] as String) == identity);
        if (matches.isEmpty) throw const IslandError('当前鱼缸岛账号下无法核实这张照片。');
        final item = matches.singleOrNull;
        category = item == null ? '' : await _selectedPhotoCategory(db, fish, item);
      }
    } else {
      final item = IslandPhotoLibrary.selectForVision(
        await album(),
        query,
        ownerRequest,
        reference: beforeAt,
      );
      if (item == null) {
        final id = RegExp(r'al_[0-9a-f]{16}(?![0-9a-zA-Z_])').firstMatch(ownerRequest)?[0];
        final pending = id != null && making.any((row) => row['item_id'] == id);
        throw IslandError(pending ? '岛服确认指定编号的图片正在制作。'
            : '相册没有匹配到指定的成片，不能据此推断还没出片。', code: 'photo_selection');
      }
      final id = item['item_id'] as String;
      identity = IslandPhotoLibrary.key(fish, id);
      albumId = '${IslandPhotoLibrary.remotePrefix}$identity';
      description = IslandPhotoLibrary.caption(item);
      category = await _selectedPhotoCategory(await store.db, fish, item);
      load = () => _readIslandFile(fish, id);
    }
    Future<bool> current() async {
      if (!await valid() ||
          await _imageVetoed(await store.db, fish, identity) ||
          (shared != null && !await shared()))
        return false;
      final local = await library.db.companionAlbumItemForSource(
        IslandPhotoLibrary.source,
        identity,
      );
      return local == null || IslandPhotoLibrary.restorable(local);
    }

    if (!await current()) throw stopped;
    late final List<int> bytes;
    try {
      bytes = await load();
      IslandPhotoLibrary.mime(bytes);
    } catch (_) {
      if (!await current()) throw stopped;
      throw const IslandError('已找到照片，但原图未能读取。', code: 'photo_load');
    }
    if (!await current()) throw stopped;
    return (
      fish: fish,
      albumId: albumId,
      identity: identity,
      description: description,
      category: category,
      bytes: bytes,
      current: current,
    );
  }

  Future<String> queueIslandPhoto(
    String nonce,
    String query, {
    String ownerRequest = '',
    Future<void> Function(String albumId)? attach,
    Future<bool> Function()? cancelled,
    IslandPhotoLibrary? library,
    Future<IslandPhotoOriginal> Function()? original,
  }) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    final epoch = (await store.profile(fish, withBudget: false))['epoch'];
    Future<bool> current() async =>
        !(await cancelled?.call() ?? false) &&
        await activeBinding(nonce) &&
        (await store.profile(fish, withBudget: false))['epoch'] == epoch;
    if (!await current()) throw const IslandError('本次照片分享已停止。');
    final chat = IslandPhotoLibrary.chatPointer(ownerRequest, send: true);
    if (original != null || chat) {
      // A missing or ambiguous chat attachment must never fall through to
      // the first image on the server. A tool's query cannot replace it.
      if (library == null || attach == null) return '这次没有可核实的聊天原图。';
      final source = original != null
          ? await original()
          : await photoForVision(
              nonce,
              '',
              ownerRequest: ownerRequest,
              library: library,
              beforeAt: clock(),
              fromChat: true,
              cancelled: cancelled,
            );
      Future<void> validate() async {
        if (source.fish != fish ||
            !await current() ||
            !await source.current()) {
          throw const IslandError('这张岛照当前无法核实。', code: 'photo_selection');
        }
      }

      await validate();
      await library.attachPhoto(
        source.albumId,
        IslandChatPhoto(source.description, () async {
          await validate();
          return source.bytes;
        }),
        attach,
      );
      return '给你看，${source.description}。';
    }
    final specific = IslandPhotoLibrary.hasPhotoTarget(ownerRequest);
    if (specific)
      ownerRequest = IslandPhotoLibrary.photoSelection(ownerRequest);
    final paintings = await _commissionIndex(fish, ownerRequest, query);
    Map? select(List<Map> items) => IslandPhotoLibrary.selectExisting(
      items,
      query,
      ownerRequest: ownerRequest,
      requireUnique: specific && !RegExp('最新|最近').hasMatch(ownerRequest),
      reference: clock(),
    );
    Map? item = select(paintings.keys.toList());
    Map result = const {};
    if (item == null || !'$ownerRequest $query'.contains('定制')) {
      try {
        result = await _readIslandAlbum(fish, b['token'] as String);
        final items = _islandImages(result, fish);
        for (final entry in paintings.entries.toList().reversed) {
          final at = entry.value['at'] as int;
          final i = items.indexWhere(
            (e) => (islandEpoch(e['ts'] ?? e['created_at']) ?? 0) <= at,
          );
          items.insert(i < 0 ? items.length : i, entry.key);
        }
        item = select(items);
      } on IslandError {
        if (item == null) rethrow;
      }
    }
    if (item == null) {
      final pending = result['making'];
      if (pending is List &&
          pending.whereType<Map>().any(
            (row) => ['photo', 'paint'].contains(row['kind']),
          )) {
        return '这次还没在岛上相册找到对应的成片，另有照片或画正在制作。';
      }
      return '岛上相册最近的记录里还没找到对应的照片或画。';
    }
    if (!await current()) throw const IslandError('本次照片分享已停止。');
    final photos = library ?? IslandPhotoLibrary();
    final identity = IslandPhotoLibrary.key(fish, item['item_id'] as String);
    if (await _imageVetoed(await store.db, fish, identity)) {
      return '这张照片在本机不可用，未自动取回。';
    }
    String albumId;
    final commission = paintings[item];
    Future<bool> valid() async =>
        await current() &&
        (commission == null ||
            (await (await store.db).query(
              'island_album_inbox',
              columns: ['rid'],
              where: 'fish=? AND rid=? AND identity_hash=?',
              whereArgs: [fish, commission['rid'], identity],
            )).isNotEmpty);
    try {
      if (commission != null) {
        albumId = await _commissionAlbumId(fish, commission, photos, valid);
        if (albumId.isEmpty) return '画已完成，原图暂时还没收齐。';
      } else if (item['kind'] == 'photo') {
        albumId = await photos.photoId(identity);
      } else {
        albumId = await photos.importPhoto(
          fish: fish,
          item: item,
          download: (id) => _readIslandFile(fish, id),
          current: current,
        );
      }
    } catch (_) {
      return '岛上有这份作品，这次没能取到可发送的原图。';
    }
    if (!await valid()) throw const IslandError('本次照片分享已停止。');
    if (commission == null) {
      await _indexRequestedOriginal(fish, nonce, identity, albumId, photos);
      await _indexRequestedOrder(fish, nonce, identity, albumId, item);
    }
    if (!await valid()) throw const IslandError('本次照片分享已停止。');
    if (attach == null) return '岛上有这份作品，这次没有附上原图。';
    try {
      if (IslandPhotoLibrary.remote(albumId)) {
        await photos.attachPhoto(
          albumId,
          _photoSource(fish, item, current),
          attach,
        );
      } else {
        await attach(albumId);
      }
    } catch (_) {
      return '岛上有这份作品，这次没能把图片附到消息里。';
    }
    return '给你看，${IslandPhotoLibrary.caption(item)}。';
  }

  // Completed inbox rows need no download capability. Temporarily scope
  // their content identity to a single binding and target snapshot. Only a
  // committed snapshot can reopen the task, even after a process restart.
  String _photoScope(String nonce, String epoch) =>
      'restore:${IslandPhotoLibrary.key(nonce, epoch)}:';

  Future<void> preparePhotoRestore(
    String fish,
    String nonce,
    String current,
    String target,
    IslandPhotoLibrary photos, {
    Future<void> Function(String)? trace,
  }) async {
    await trace?.call('island_inbox');
    final db = await store.db;
    final from = _photoScope(nonce, current);
    final to = _photoScope(nonce, target);
    final rows = await db.query(
      'island_album_inbox',
      where:
          "fish=? AND (album!='' OR identity_hash LIKE ? OR restore_fallback LIKE ?)",
      whereArgs: [fish, '$from%', '$from%'],
    );
    await trace?.call('island_photos');
    final batch = db.batch();
    var staged = false;
    for (final row in rows) {
      final hash = row['identity_hash'] as String;
      final album = row['album'] as String;
      // Remote references have no album ownership to re-create or veto.
      if (IslandPhotoLibrary.remote(album)) continue;
      final oldScope = hash.startsWith(from)
          ? hash
          : row['restore_fallback'] as String;
      final pending = current.isNotEmpty && oldScope.startsWith(from);
      final id = pending
          ? oldScope.substring(from.length)
          : hash.split(':').last;
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id)) continue;
      final saved = await photos.restoreItem(id, album);
      final eligible = saved == null
          ? pending
          : IslandPhotoLibrary.restorable(saved);
      staged = true;
      if (!eligible) _rememberVeto(batch, fish, id);
      // Retain the deduplication key after deletion, without advertising
      // a saved photo or letting a replay automatically download it again.
      batch.update(
        'island_album_inbox',
        eligible
            ? {
                'identity_hash': '$to$id',
                'restore_fallback': pending ? oldScope : '',
              }
            : {
                'identity_hash': id,
                'album': '',
                'attempts': 6,
                'restore_fallback': '',
              },
        where: 'fish=? AND rid=? AND album=? AND identity_hash=?',
        whereArgs: [fish, row['rid'], album, hash],
      );
    }
    if (!staged) return;
    await trace?.call('island_recheck');
    if (!await sameRestoreBinding(fish, nonce)) return;
    await trace?.call('island_stage');
    await batch.commit(noResult: true);
  }

  /// On a newly completed image order, import actual matching originals only.
  /// Partial exports and missing events are recoverable via an explicit query.
  /// No network requests for fish without pending image orders.
  Future<void> syncIslandPhotos({IslandPhotoLibrary? library}) async {
    final ready = <String, Map>{};
    try {
      await _syncIslandAlbumImages(library: library, ready: ready);
    } finally {
      // A missing or rate-limited gallery file cannot block album delivery.
      try {
        await recoverGallery(library: library);
      } catch (_) {
        // Recovery runs on its own bounded retry schedule.
      }
    }
    // The review uses the same verified page, without blocking delivery,
    // clock ticks or processing of other orders.
    unawaited(_reviewIslandPhoto(library: library, ready: ready));
  }

  Future<void> _syncIslandAlbumImages({
    IslandPhotoLibrary? library,
    Map<String, Map>? ready,
    String? commissionRid,
    Future<bool> Function()? allow,
  }) async {
    final b = await _binding();
    if (b == null) return;
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final profile = await store.profile(fish, withBudget: false);
    if (profile['enabled'] != true) return;
    final db = await store.db;
    final now = clock().millisecondsSinceEpoch;
    await db.delete(
      'island_album_inbox',
      where: 'fish=? AND at<?',
      whereArgs: [fish, now - 7 * 86400000],
    );
    final photos = library ?? IslandPhotoLibrary();
    final staged = await db.query(
      'island_album_inbox',
      where: "fish=? AND identity_hash LIKE 'restore:%'",
      whereArgs: [fish],
    );
    final epoch = staged.isEmpty
        ? ''
        : await photos.db.getSetting('runtime_state_epoch_v1') ?? '';
    final scope = _photoScope(nonce, epoch);
    for (final task in staged) {
      final original = task['identity_hash'] as String;
      final hash = original.startsWith(scope)
          ? original
          : task['restore_fallback'] as String;
      if (epoch.isEmpty || !hash.startsWith(scope)) continue;
      if (task['album'] == '') {
        if (original != hash && await activeBinding(nonce)) {
          await db.update(
            'island_album_inbox',
            {'identity_hash': hash, 'restore_fallback': ''},
            where:
                "fish=? AND rid=? AND album='' AND identity_hash=? AND restore_fallback=?",
            whereArgs: [fish, task['rid'], original, hash],
          );
        }
        continue;
      }
      final id = hash.substring(scope.length);
      final saved = await photos.restoreItem(id, task['album'] as String);
      final usable = saved != null && IslandPhotoLibrary.restorable(saved);
      if (!await activeBinding(nonce)) return;
      final batch = db.batch();
      if (saved != null && !usable) _rememberVeto(batch, fish, id);
      batch.update(
        'island_album_inbox',
        {
          'identity_hash': saved != null ? id : hash,
          'restore_fallback': '',
          if (usable) 'album': saved.id,
          if (!usable) ...{
            'album': '',
            'attempts': saved == null ? 0 : 6,
            'retry_at': 0,
          },
        },
        where: 'fish=? AND rid=? AND album=? AND identity_hash=?',
        whereArgs: [fish, task['rid'], task['album'], original],
      );
      await batch.commit(noResult: true);
    }
    List<Map>? page;
    final row = await db.query(
      'island_album_inbox',
      where:
          "fish=? AND album='' AND attempts<6 AND retry_at<=? "
          "AND (identity_hash NOT LIKE 'restore:%' OR identity_hash LIKE ?) "
          "${commissionRid == null ? '' : "AND rid=? AND commission!=''"}",
      whereArgs: [fish, now, '$scope%', ?commissionRid],
      orderBy: 'at ASC,rid ASC',
      limit: 1,
    );
    if (row.isEmpty) return;
    final firstTask = row.single;
    final firstRid = firstTask['rid'] as String;
    final partPrefix = firstRid.startsWith('part:')
        ? firstRid.substring(0, firstRid.lastIndexOf(':') + 1)
        : _imagePartPrefix(fish, firstRid);
    final basket = <Map<String, Object?>>[firstTask];
    // Several prints from one order use one album read, but never share a
    // deletion decision, repair identity, attempt count or file ownership.
    final siblings = await db.query(
      'island_album_inbox',
      where:
          "fish=? AND rid GLOB ? AND rid!=? AND album='' AND attempts<6 AND retry_at<=? "
          "AND (identity_hash NOT LIKE 'restore:%' OR identity_hash LIKE ?)",
      whereArgs: [fish, '$partPrefix*', firstRid, now, '$scope%'],
      limit: _islandArtFrames - 1,
    );
    basket.addAll(siblings);
    for (var n = 0; n < basket.length; n++) {
      final task = basket[n];
      final rid = task['rid'] as String;
      final tries = task['attempts'] as int;
      var hash = task['identity_hash'] as String;
      final repair = hash.startsWith(scope);
      final identity = repair ? hash.substring(scope.length) : hash;
      // Newly appended album siblings need not have any manifest at all.
      final isCommission = (task['commission'] as String?)?.isNotEmpty == true;
      final deadline = now + (60000 << tries);
      final claimed = await db.rawUpdate(
        "UPDATE island_album_inbox SET retry_at=?,attempts=attempts+1 "
        "WHERE fish=? AND rid=? AND retry_at<=? AND attempts=? AND album='' AND identity_hash=? "
        "AND (commission!='' OR NOT EXISTS(SELECT 1 FROM island_report_attempts "
        "WHERE fish=? AND ref=? AND retry_at>?))",
        [
          deadline,
          fish,
          task['rid'],
          now,
          tries,
          hash,
          fish,
          _albumReadLimit,
          now,
        ],
      );
      if (claimed != 1) continue;
      Future<bool> current() async =>
          (allow == null || await allow()) &&
          await activeBinding(nonce) &&
          (await store.profile(fish, withBudget: false))['epoch'] == profile['epoch'] &&
          (!repair ||
              await photos.db.getSetting('runtime_state_epoch_v1') == epoch) &&
          (await db.query(
            'island_album_inbox',
            columns: ['rid'],
            where:
                "fish=? AND rid=? AND album='' AND identity_hash=? AND attempts=? AND retry_at=?",
            whereArgs: [fish, task['rid'], hash, tries + 1, deadline],
            limit: 1,
          )).isNotEmpty;
      String? selected;
      try {
        if (!await current()) return;
        final items = isCommission
            ? [jsonDecode(task['commission'] as String) as Map]
            : page ??= _islandImages(
                await _readIslandAlbum(fish, b['token'] as String),
                fish,
              );
        final oid = task['oid'] as String;
        final matching = <String, Map>{};
        for (final item in items) {
          final key = IslandPhotoLibrary.key(fish, item['item_id'] as String);
          final order = item['order_id'];
          if (order != null &&
              (oid.isNotEmpty && order != oid ||
                  !isCommission &&
                      rid.startsWith('part:') &&
                      _imagePartPrefix(fish, 'event:media:$order') !=
                          partPrefix)) {
            continue;
          }
          if (identity == key) {
            // An explicit notification can include item_id as well as
            // order_id. The requested original remains the lead print.
            matching[key] = item;
          } else if (!repair &&
              oid.isNotEmpty &&
              item['order_id'] == oid &&
              matching.length < _islandArtFrames) {
            matching[key] = item;
          }
        }
        final lead = identity.isNotEmpty ? identity : matching.keys.firstOrNull;
        if (lead == null || !matching.containsKey(lead)) {
          throw const IslandError('岛上相册尚未更新。');
        }
        selected = lead;
        final first = matching.remove(lead)!;
        if (matching.isNotEmpty) {
          // Pin the lead too. A retry may return the same order in a
          // different order after a partially successful download.
          final additions = await db.transaction((txn) async {
            final existing = await txn.update(
              'island_album_inbox',
              {'identity_hash': lead},
              where:
                  "fish=? AND rid=? AND identity_hash=? AND album='' AND attempts=? AND retry_at=?",
              whereArgs: [fish, rid, hash, tries + 1, deadline],
            );
            if (existing != 1) return <Map<String, Object?>>[];
            final parts = await _appendArtPrints(
              txn,
              fish,
              task,
              lead,
              matching.keys,
            );
            return parts;
          });
          hash = lead;
          basket.addAll(additions);
        }
        if (!await current()) return;
        if (await _imageVetoed(db, fish, lead)) {
          await db.update(
            'island_album_inbox',
            {'identity_hash': lead, 'attempts': 6},
            where:
                "fish=? AND rid=? AND identity_hash=? AND album='' AND attempts=?",
            whereArgs: [fish, task['rid'], hash, tries + 1],
          );
          continue;
        }
        // A restore marker is possible only for a previously saved legacy
        // original. Purchased paintings use their own delivery protocol.
        final album = !repair && first['kind'] == 'photo'
            ? await photos.photoId(lead)
            : await photos.importPhoto(
                fish: fish,
                item: first,
                download: (id) => isCommission
                    ? _downloadPainting(fish, nonce, first, current)
                    : _readIslandFile(fish, id),
                current: current,
              );
        if (!await current()) return;
        final indexed = await db.transaction((txn) async {
          final changed = await txn.update(
            'island_album_inbox',
            {
              'album': album,
              'identity_hash': lead,
              'restore_fallback': '',
              if (oid.isNotEmpty && !repair && _artOrder(first) && task['art_retry_at'] == 0)
                'art_retry_at': 1,
            },
            where:
                "fish=? AND rid=? AND album='' AND identity_hash=? AND attempts=?",
            whereArgs: [fish, task['rid'], hash, tries + 1],
          );
          if (changed != 1) return false;
          if (!repair) {
            if (rid.startsWith('part:')) {
              await _registerReviewPart(txn, fish, rid, oid, lead, album);
            } else if (oid.isNotEmpty) {
              await _photoShop(txn, fish, oid, first);
            }
          }
          if (!rid.startsWith('event:media:')) return true;
          // A friend's order often supplies the peer only in /album. Merge
          // the authenticated lead once, atomically with its ready state.
          final peer = first['kind'] == 'photo' && first['order_id'] == oid
              ? _photoPeer(fish, [first['with']])
              : '!';
          final visit = _islandId(first['visit_id']) ?? '';
          await txn.rawUpdate(
            """
            UPDATE island_story_photos SET
              peer=CASE WHEN peer='' THEN ? WHEN ?='' OR peer=? THEN peer ELSE '!' END,
              visit=CASE WHEN visit='' THEN ? WHEN ?='' OR visit=? THEN visit ELSE '!' END
            WHERE fish=? AND rid=? AND oid=? AND parent=''
          """,
            [peer, peer, peer, visit, visit, visit, fish, rid, oid],
          );
          return true;
        });
        // Hand off each authenticated print only after its inbox commit.
        if (indexed && !repair) ready?[lead] = first;
      } catch (e) {
        if (e is IslandError &&
            e.code == 'LOCAL_PHOTO_UNAVAILABLE' &&
            selected != null &&
            await current()) {
          final batch = db.batch();
          _rememberVeto(batch, fish, selected);
          batch.update(
            'island_album_inbox',
            {'identity_hash': selected, 'attempts': 6},
            where:
                "fish=? AND rid=? AND identity_hash=? AND album='' AND attempts=?",
            whereArgs: [fish, task['rid'], hash, tries + 1],
          );
          await batch.commit(noResult: true);
          continue;
        }
        if (e is IslandError && _temporaryPhotoFailure(e)) {
          // The server could not serve this original. Wait for its next
          // time slot without exhausting the six permanent-failure retries.
          await db.rawUpdate(
            "UPDATE island_album_inbox SET attempts=? WHERE fish=? AND rid=? "
            "AND album='' AND attempts=? AND identity_hash=?",
            [
              tries == 0 && e.retryAfter != null ? 1 : tries,
              fish,
              task['rid'],
              tries + 1,
              hash,
            ],
          );
          return;
        }
        if (tries == 5 && await current()) {
          await store.decision(
            fish,
            'album:${task['rid']}',
            clock(),
            '取回岛上照片',
            '暂时没取到这笔订单的图片，可以在私聊里再问。',
            state: '未办成',
          );
        }
        if (!isCommission && page == null) return;
      }
    }
  }
}

/// A second snapshot can be abandoned between prepareRestore and importAll.
/// Keep exactly one fallback for the last committed, outstanding repair.
Future<void> createIslandRestoreFallbacks(DatabaseExecutor db) async {
  for (final (table, column) in const [
    ('island_stories', 'memory_fallback'),
    ('island_album_inbox', 'restore_fallback'),
  ]) {
    final columns = await db.rawQuery('PRAGMA table_info($table)');
    if (columns.isNotEmpty && !columns.any((row) => row['name'] == column)) {
      await db.execute(
        "ALTER TABLE $table ADD COLUMN $column TEXT NOT NULL DEFAULT ''",
      );
    }
  }
}

/// Only an authenticated settlement for a recent local order may recover a
/// missing notification. Scanning the server album must not reimport history.
Future<void> _enqueueSettledIslandImage(
  DatabaseExecutor db,
  String fish,
  String ref,
  String oid,
  String phase,
) async {
  if (oid.isEmpty || _islandId(oid) == null) return;
  final rid = 'event:media:$oid';
  if (phase == 'refunded' || phase == 'refused') {
    await _cancelImage(db, fish, rid);
    await _cancelImage(db, fish, 'event:paint_commission:$oid');
    await db.update(
      'receipts',
      {
        'label': '没办成',
        'spent': '',
        'detail': phase == 'refunded' ? '这笔岛上订单已退款。' : '这笔岛上订单没办成。',
      },
      where: 'fish=? AND rid=?',
      whereArgs: [fish, rid],
    );
    return;
  }
  if (phase != 'done') return;
  final local = await db.query(
    'island_media_requests',
    where: 'fish=? AND ref=? AND oid=?',
    whereArgs: [fish, ref, oid],
    limit: 1,
  );
  if (local.isEmpty ||
      !const {'photo', 'paint', 'art'}.contains(local.single['category'])) {
    return;
  }
  // Commission originals are assembled by the paint-file worker, never by
  // requesting an identically numbered object from the ordinary album.
  if (local.single['category'] == 'paint' &&
      (await db.query(
        'island_album_inbox',
        columns: ['rid'],
        where: 'fish=? AND rid=?',
        whereArgs: [fish, 'event:paint_commission:$oid'],
        limit: 1,
      )).isNotEmpty) {
    return;
  }
  final until = local.single['reserved_until'] as int? ?? 0;
  final at = until > 60000
      ? until - 60000
      : (await db.query(
              'island_media_reports',
              columns: ['born'],
              where: 'fish=? AND ref=?',
              whereArgs: [fish, ref],
              limit: 1,
            )).firstOrNull?['born']
            as int?;
  if (at == null || at <= 0) return;
  // Resolve this order once against the verified page. Extra legacy
  // attachments can still be indexed when the page is already available.
  await _enqueueIslandImage(db, fish, rid, at, {
    'order_id': oid,
    if (local.single['category'] == 'art') 'style': 'art',
  });
}

extension _RequestedIslandOrder on IslandService {
  // The owner can ask for a finished picture before the background worker
  // has indexed it. Keep the typed order id on that exact original. Download
  // alone never acknowledges a chat reply; only a committed attachment does.
  Future<void> _indexRequestedOrder(
    String fish,
    String nonce,
    String identity,
    String albumId,
    Map item,
  ) async {
    final oid = item['order_id'];
    if (!_mediaId(oid) ||
        albumId.isEmpty ||
        item['fish_id'] != null && item['fish_id'] != fish ||
        !await activeBinding(nonce)) {
      return;
    }
    await (await store.db).rawUpdate(
      "UPDATE island_album_inbox SET oid=? WHERE fish=? AND rid=? AND "
      "identity_hash=? AND album=? AND oid='' AND EXISTS ("
      "SELECT 1 FROM island_media_requests m JOIN island_media_reports r "
      "ON r.fish=m.fish AND r.ref=m.ref JOIN fish f ON f.id=m.fish "
      "WHERE m.fish=? AND m.oid=? AND r.binding=? AND f.enabled=1 "
      "AND f.epoch=r.epoch AND r.report='pending')",
      [oid, fish, 'asked:$identity', identity, albumId, fish, oid, nonce],
    );
  }
}

String _imagePartPrefix(String fish, String rid) =>
    'part:${IslandPhotoLibrary.key(fish, rid)}:';

Future<void> _cancelImage(DatabaseExecutor db, String fish, String rid) async {
  await db.delete(
    'island_album_inbox',
    where: 'fish=? AND (rid=? OR rid GLOB ?)',
    whereArgs: [fish, rid, '${_imagePartPrefix(fish, rid)}*'],
  );
  await db.update(
    'island_stories',
    {'shared': -1},
    where: 'fish=? AND rid=? AND shared=0',
    whereArgs: [fish, rid],
  );
  await db.update(
    'island_stories',
    {'memory': -1, 'memory_restore': '', 'memory_fallback': ''},
    where: 'fish=? AND rid=? AND memory>=0',
    whereArgs: [fish, rid],
  );
}
