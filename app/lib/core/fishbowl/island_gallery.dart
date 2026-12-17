part of 'island_service.dart';

// Finish downloading purchases made by older releases. Never order here.
extension IslandGalleryDelivery on IslandService {
  Future<String> _collectGallery(
    String fish,
    String nonce,
    String ref,
    Map file,
    Future<bool> Function() current,
    IslandPhotoLibrary? library,
  ) async {
    final order = file['order'] as String, work = file['work'] as String;
    final index = file['n'] as int;
    final identity = 'paint:$order:$work';
    final photo = library ?? IslandPhotoLibrary();
    bool saved = false;
    try {
      if (!await current() ||
          await _imageVetoed(
            await store.db,
            fish,
            IslandPhotoLibrary.key(fish, identity),
          )) {
        return '已收到成品画回执，本次未保存图片。';
      }
      await photo.importPhoto(
        fish: fish,
        item: {
          'item_id': identity,
          'kind': 'paint',
          'what': '成品画《${file['title']}》',
        },
        current: current,
        download: (_) => _downloadPainting(
          fish,
          nonce,
          {...file, 'order_id': order, 'work_id': work},
          current,
          legacy: true,
        ),
      );
      saved = true;
      if (file['done'] != null) {
        if (!await current()) return '成品画已保存到本机相册，岛服签收状态待核对。';
        final ack = await client.confirmPainting(
          (await _require(nonce, enabled: true))['token'] as String,
          order,
          n: file['done'] == 'POST paint_done {order_id, n}' ? index : null,
        );
        if (ack['ok'] != true || !_galleryLive(ack, fish)) {
          return '成品画已保存到本机相册，岛服签收状态待核对。';
        }
      }
      await (await store.db).update(
        'island_turns',
        {
          'answer': jsonEncode({'paint_buy': work}),
        },
        where: 'fish=? AND turn=? AND done=1',
        whereArgs: [fish, ref],
      );
      return '成品画已保存到本机相册。';
    } catch (_) {
      return saved ? '成品画已保存到本机相册，岛服签收状态待核对。' : '已收到成品画订单回执，原图暂未收齐，没有重复购买。';
    }
  }

  // File recovery is deliberately separate from the order. No path here
  // creates, replays or modifies a purchase. Acquire a single delivery at
  // a time and honour a two-minute lease across workers/process restarts.
  Future<void> recoverGallery({IslandPhotoLibrary? library}) async {
    final b = await _binding();
    if (b == null) return;
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final profile = await store.profile(fish, withBudget: false);
    if (profile['enabled'] != true ||
        profile['autonomous'] != true ||
        profile['websitePaused'] == true) {
      return;
    }
    final epoch = profile['epoch'] as int;
    final now = clock().millisecondsSinceEpoch;
    final db = await store.db;
    final pending = await db.rawQuery(
      "SELECT t.turn,t.answer,t.expires FROM island_turns t JOIN island_coin_orders c "
      "ON c.fish=t.fish AND c.turn=t.turn WHERE t.fish=? AND t.sent=1 AND t.done=1 "
      "AND t.expires<=? AND c.epoch=? AND c.phase IN ('sent','done') "
      "AND t.answer LIKE ? ORDER BY t.expires LIMIT 1",
      [fish, now, epoch, '{"paint_buy":%,"paint_delivery":%'],
    );
    if (pending.isEmpty) return;
    final row = pending.single;
    final ref = row['turn'] as String;
    final raw = jsonDecode(row['answer'] as String) as Map;
    final file = raw['paint_delivery'] as Map;
    final tries = file['attempts'] as int? ?? 0;
    if (tries >= 6 ||
        file['binding'] != IslandPhotoLibrary.key(fish, nonce) ||
        now - (file['at'] as int) > 7 * 86400000) {
      await db.update(
        'island_turns',
        {
          'answer': jsonEncode({'paint_buy': raw['paint_buy']}),
        },
        where: 'fish=? AND turn=? AND expires=?',
        whereArgs: [fish, ref, row['expires']],
      );
      return;
    }
    final leased = await db.update(
      'island_turns',
      {
        'expires': now + (120000 << tries),
        'answer': jsonEncode({
          'paint_buy': raw['paint_buy'],
          'paint_delivery': {...file, 'attempts': tries + 1},
        }),
      },
      where: 'fish=? AND turn=? AND done=1 AND expires=? AND answer=?',
      whereArgs: [fish, ref, row['expires'], row['answer']],
    );
    if (leased != 1) return;
    final response = await _collectGallery(
      fish,
      nonce,
      ref,
      file,
      () async => await sameIslandOwner(nonce, epoch),
      library,
    );
    if (response.startsWith('成品画已保存')) {
      await store.decision(
        fish,
        'act:$ref',
        clock(),
        '购买成品画',
        response,
        state: '已完成',
      );
    }
  }
}

bool isGalleryRetail(Map row) => ['action', 'do', 'kind', 'what'].any(
  (key) => const {
    'paint_buy',
    'paint_bought',
    'gallery_bought',
    'isle:gallery_buy',
  }.contains(row[key]),
);
bool _galleryLive(Map row, String fish) =>
    row['_staleRead'] != true &&
    row['stale'] != true &&
    row['ok'] != false &&
    (row['fish_id'] == null || row['fish_id'] == fish);

/// A commission is delivered by order and picture number instead of through
/// the public album. Keep its tiny manifest in the same private queue so a
/// cursor acknowledgement, restart or restore cannot lose the download.
Future<void> createIslandCommissions(DatabaseExecutor db) async {
  await _createPhotoReview(db);
  final cols = await db.rawQuery('PRAGMA table_info(island_album_inbox)');
  if (cols.isNotEmpty && !cols.any((c) => c['name'] == 'commission')) {
    await db.execute(
      "ALTER TABLE island_album_inbox ADD COLUMN commission TEXT NOT NULL DEFAULT ''",
    );
  }
}

const _maxPaintingBytes = 8 * 1024 * 1024;

Future<void> _stageCommission(
  DatabaseExecutor txn,
  String fish,
  String rid,
  String order,
  int at,
  Map data,
) async {
  final pictures = data['pictures'];
  if (pictures is! List ||
      !_galleryLive(data, fish) ||
      data['nsfw'] == true ||
      data['private'] == true) {
    return;
  }
  final known = await txn.query(
    'island_album_inbox',
    columns: ['identity_hash'],
    where: "fish=? AND oid=? AND commission!=''",
    whereArgs: [fish, order],
  );
  final keys = {
    for (final r in known) (r['identity_hash'] as String).split(':').last,
  };
  final prefix = _imagePartPrefix(fish, rid);
  final shop = _noticeName(data['shop']);
  for (final pic in pictures.take(_islandArtFrames)) {
    if (pic is! Map ||
        !_galleryLive(pic, fish) ||
        pic['order_id'] != null && pic['order_id'] != order ||
        pic['nsfw'] == true ||
        pic['private'] == true) {
      continue;
    }
    final n = int.tryParse('${pic['n'] ?? 0}');
    final parts = int.tryParse('${pic['parts'] ?? 1}');
    final bytes = int.tryParse('${pic['bytes']}');
    if (n == null ||
        n < 0 ||
        parts == null ||
        parts < 1 ||
        parts > 64 ||
        pic['bytes'] != null &&
            (bytes == null || bytes < 12 || bytes > _maxPaintingBytes)) {
      continue;
    }
    final identity = IslandPhotoLibrary.key(fish, 'commission:$order:$n');
    if (keys.length >= _islandArtFrames ||
        keys.contains(identity) ||
        await _imageVetoed(txn, fish, identity)) {
      continue;
    }
    final title = IslandPhotoLibrary.safeText(
      pic['title'] ?? data['title'],
      48,
    );
    final item = {
      'item_id': 'commission:$order:$n',
      if (shop.isNotEmpty) 'shop': shop,
      'kind': 'paint',
      'order_id': order,
      'n': n,
      'parts': parts,
      'bytes': ?bytes,
      'work_id': ?_islandId(pic['work_id']),
      'what': [
        '定制画',
        if (shop.isNotEmpty) shop,
        if (title.isNotEmpty) title,
      ].join(' · '),
    };
    if (keys.isEmpty) {
      // The order may already have a provisional ordinary-album job.
      await txn.delete(
        'island_album_inbox',
        where: "fish=? AND rid=? AND album=''",
        whereArgs: [fish, 'event:media:$order'],
      );
    }
    await txn.insert('island_album_inbox', {
      'fish': fish,
      'rid': keys.isEmpty ? rid : '$prefix$identity',
      'at': at,
      'oid': order,
      'identity_hash': identity,
      'commission': jsonEncode(item),
      'art_retry_at': -1,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    keys.add(identity);
  }
}

extension _IslandPaintFiles on IslandService {
  /// Only the authenticated account's local manifests are candidates. An
  /// album response from the server cannot opt itself into paint_file.
  Future<Map<Map, Map<String, Object?>>> _commissionIndex(
    String fish,
    String owner,
    String query,
  ) async {
    if (!RegExp('画|绘|原图|图片').hasMatch('$owner $query')) return {};
    final rows = await (await store.db).query(
      'island_album_inbox',
      where:
          "fish=? AND commission!='' AND identity_hash NOT LIKE 'restore:%' AND at>=?",
      whereArgs: [fish, clock().millisecondsSinceEpoch - 7 * 86400000],
      orderBy: 'at DESC,rowid ASC',
    );
    return {
      for (final row in rows)
        (jsonDecode(row['commission'] as String) as Map): row,
    };
  }

  Future<String> _commissionAlbumId(
    String fish,
    Map row,
    IslandPhotoLibrary photos,
    Future<bool> Function() valid,
  ) async {
    if (!await valid()) return '';
    final db = await store.db;
    final rid = row['rid'] as String;
    if (row['album'] == '') {
      // Share the worker's claim and durable delivery. An explicit request
      // may resume a failed read, never a deleted or cancelled image.
      await db.rawUpdate(
        "UPDATE island_album_inbox SET attempts=0,retry_at=0 "
        "WHERE fish=? AND rid=? AND attempts>=6 AND retry_at<=? AND album='' "
        "AND NOT EXISTS(SELECT 1 FROM island_album_veto WHERE fish=? AND identity_hash=?)",
        [fish, rid, clock().millisecondsSinceEpoch, fish, row['identity_hash']],
      );
      await _syncIslandAlbumImages(
        library: photos,
        commissionRid: rid,
        allow: valid,
      );
    }
    final saved = await db.query(
      'island_album_inbox',
      columns: ['album'],
      where: 'fish=? AND rid=? AND identity_hash=?',
      whereArgs: [fish, rid, row['identity_hash']],
    );
    final id = saved.firstOrNull?['album'] as String? ?? '';
    if (id.isEmpty || !await valid()) return '';
    final item = await photos.restoreItem(row['identity_hash'] as String, id);
    if (item == null || !IslandPhotoLibrary.restorable(item)) {
      throw const IslandError('这张画在本机不可用。');
    }
    return item.id;
  }

  // All reads go through the official client's paintFile. A completed
  // paint_commission event is sufficient, even with the runner in sync mode.
  Future<List<int>> _downloadPainting(
    String fish,
    String nonce,
    Map item,
    Future<bool> Function() current, {
    bool legacy = false,
  }) async {
    final order = item['order_id'] as String;
    final n = item['n'] as int;
    final parts = item['parts'] as int;
    int? bytes = item['bytes'] as int?;
    final raw = BytesBuilder(copy: false);
    final call = await _dshStart(nonce, () async => !await current());
    call.owner = true;
    for (var i = 0; i < parts; i++) {
      if (!await current()) throw const IslandError('取画暂停。');
      final part = _dshMap(
        await call.send('paintFile', {
          'orderId': order,
          'n': n,
          'part': i,
          'context': {'owner': true},
        }),
      );
      bytes ??= part['bytes'] as int?;
      if (!_galleryLive(part, fish) ||
          part['data'] is! String ||
          (legacy || part['part'] != null) && part['part'] != i ||
          (legacy || part['total'] != null) && part['total'] != parts ||
          (legacy || part['bytes'] != null) && part['bytes'] != bytes ||
          part['order_id'] != null && part['order_id'] != order ||
          part['work_id'] != null &&
              item['work_id'] != null &&
              part['work_id'] != item['work_id'] ||
          part['n'] != null && part['n'] != n) {
        throw const IslandError('画作分片不符。');
      }
      final chunk = base64Decode(part['data'] as String);
      if (chunk.isEmpty ||
          raw.length + chunk.length > _maxPaintingBytes ||
          bytes != null && raw.length + chunk.length > bytes) {
        throw const IslandError('画作分片大小不符。');
      }
      raw.add(chunk);
    }
    if (bytes != null && raw.length != bytes) throw const IslandError('未收齐画作。');
    final result = raw.takeBytes();
    IslandPhotoLibrary.mime(result);
    return result;
  }
}
