part of 'island_service.dart';

/// Device-local inbox. Account changes never move a photo to a different fish.
/// The only shared identifier is a hash, not an album download capability.
Future<void> createIslandAlbum(Database db) => db.execute(
  "CREATE TABLE IF NOT EXISTS island_album_inbox("
  "fish TEXT NOT NULL,rid TEXT NOT NULL,at INTEGER NOT NULL,"
  "oid TEXT NOT NULL,identity_hash TEXT NOT NULL,album TEXT NOT NULL DEFAULT '',"
  "attempts INTEGER NOT NULL DEFAULT 0,retry_at INTEGER NOT NULL DEFAULT 0,"
  "PRIMARY KEY(fish,rid))",
);

const _albumReadLimit = 'album:read-limit';
const _islandArtFrames = 4;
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
  await txn.insert('island_album_inbox', {
    'fish': fish,
    'rid': rid,
    'at': at,
    'oid': oid ?? '',
    'identity_hash': identity,
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
}

List<Map> _islandImages(Map response, String fish) {
  if (response['ok'] == false ||
      response['_staleRead'] == true ||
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

Map? _selectIslandPhoto(List<Map> items, String query) {
  final q = islandText(query, 120).trim();
  if (items.isEmpty) return null;
  final id = RegExp(r'al_[0-9a-f]{16}(?![0-9a-zA-Z_])').firstMatch(q)?.group(0);
  if (id != null) {
    return items.where((item) => item['item_id'] == id).firstOrNull;
  }
  if (q.contains('al_')) return null;
  final order = RegExp(
    r'第([1-9][0-9]?|一|二|三|四|五|六|七|八|九|十)张',
  ).firstMatch(q)?.group(1);
  final number = order == null
      ? 1
      : int.tryParse(order) ?? ('一二三四五六七八九十'.indexOf(order) + 1);
  if (order == null && RegExp(r'第.+张').hasMatch(q)) return null;
  final painting = RegExp(r'定制画|定制绘画|绘画|画作|画像|画的|张画|^画$').hasMatch(q);
  final name = q.replaceAll(
    RegExp(
      r'鱼缸岛|鲸鱼岛|岛上|最新|最近|刚才|刚刚|相册|里的|第一张|第[一二三四五六七八九十0-9]+张|拍的|发给我|发我|分享|给我|看看|一下|一张|照片|图片|定制绘画|定制画|绘画|画作|画像|画的|的|[ ，。！？?！~]',
    ),
    '',
  );
  final selected = items.where((item) {
    final caption = IslandPhotoLibrary.caption(item);
    if (painting && item['kind'] != 'paint') return false;
    if (!painting && !q.contains('图片') && item['kind'] != 'photo') {
      return false;
    }
    if (name == '合照' || name == '合影') {
      return RegExp(r'合照|合影').hasMatch(caption) ||
          (item['with'] is List && (item['with'] as List).isNotEmpty);
    }
    if (['画', '绘画', '定制画'].contains(name)) return true;
    return name.isEmpty || caption.contains(name);
  }).toList();
  return number > 0 && selected.length >= number ? selected[number - 1] : null;
}

extension IslandAlbum on IslandService {
  Future<void> _albumReady(String fish) async {
    final rows = await (await store.db).query(
      'island_report_attempts',
      columns: ['retry_at'],
      where: 'fish=? AND ref=?',
      whereArgs: [fish, _albumReadLimit],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final ms =
        (rows.single['retry_at'] as int) - clock().millisecondsSinceEpoch;
    if (ms > 0) {
      throw IslandError(
        '岛上相册暂时限流，请稍后再看。',
        code: 'album_cooldown',
        status: 429,
        retryAfter: Duration(milliseconds: ms),
      );
    }
  }

  Future<void> _albumFailure(String fish, IslandError error) async {
    final retry = error.retryAfter;
    if (retry == null || error.code == 'album_cooldown') return;
    final deadline = clock().add(retry).millisecondsSinceEpoch;
    await (await store.db).transaction((txn) async {
      await txn.insert('island_report_attempts', {
        'fish': fish,
        'ref': _albumReadLimit,
        'n': 0,
        'retry_at': deadline,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await txn.rawUpdate(
        'UPDATE island_report_attempts SET retry_at=MAX(retry_at,?) '
        'WHERE fish=? AND ref=?',
        [deadline, fish, _albumReadLimit],
      );
      await txn.rawUpdate(
        "UPDATE island_album_inbox SET retry_at=MAX(retry_at,?) "
        "WHERE fish=? AND album='' AND attempts<6",
        [deadline, fish],
      );
    });
  }

  Future<Map<String, dynamic>> _readIslandAlbum(
    String fish,
    String token,
  ) async {
    await _albumReady(fish);
    try {
      return await client.read(IslandRead.album, token);
    } on IslandError catch (e) {
      await _albumFailure(fish, e);
      rethrow;
    }
  }

  Future<List<int>> _readIslandFile(String fish, String id) async {
    await _albumReady(fish);
    try {
      return await client.albumFile(id);
    } on IslandError catch (e) {
      await _albumFailure(fish, e);
      rethrow;
    }
  }

  Future<String> queueIslandPhoto(
    String nonce,
    String query, {
    Future<void> Function(String albumId)? attach,
    Future<bool> Function()? cancelled,
    IslandPhotoLibrary? library,
  }) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    final epoch = (await store.profile(fish))['epoch'];
    Future<bool> current() async =>
        !(await cancelled?.call() ?? false) &&
        await activeBinding(nonce) &&
        (await store.profile(fish))['epoch'] == epoch;
    if (!await current()) throw const IslandError('本次照片分享已停止。');
    final result = await _readIslandAlbum(fish, b['token'] as String);
    final items = _islandImages(result, fish);
    final item = _selectIslandPhoto(items, query);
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
    String albumId;
    try {
      albumId = await (library ?? IslandPhotoLibrary()).importPhoto(
        fish: fish,
        item: item,
        download: (id) => _readIslandFile(fish, id),
        current: current,
      );
    } catch (_) {
      return '岛上有这份作品，这次没能取到可发送的原图。';
    }
    if (!await current()) throw const IslandError('本次照片分享已停止。');
    if (attach == null) return '已保存到手机相册，这里还没有附上原图。';
    try {
      await attach(albumId);
    } catch (_) {
      return '已经放进相册了，这次没能把图片附到消息里。';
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
    IslandPhotoLibrary photos,
  ) async {
    final db = await store.db;
    final from = _photoScope(nonce, current);
    final to = _photoScope(nonce, target);
    final rows = await db.query(
      'island_album_inbox',
      where:
          "fish=? AND (album LIKE 'island-%' OR identity_hash LIKE ? OR restore_fallback LIKE ?)",
      whereArgs: [fish, '$from%', '$from%'],
    );
    final batch = db.batch();
    for (final row in rows) {
      final hash = row['identity_hash'] as String;
      final album = row['album'] as String;
      final oldScope = hash.startsWith(from)
          ? hash
          : row['restore_fallback'] as String;
      final pending = current.isNotEmpty && oldScope.startsWith(from);
      final id = album.isEmpty && pending
          ? oldScope.substring(from.length)
          : album.replaceFirst('island-', '');
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id)) continue;
      final saved = await photos.db.companionAlbumItemForSource(
        IslandPhotoLibrary.source,
        id,
      );
      final eligible = saved == null
          ? pending
          : saved.id == 'island-$id' &&
                saved.lifecycle == 'saved' &&
                !saved.nsfw &&
                saved.hasOriginal &&
                saved.blobId.isNotEmpty;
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
    if (rows.isNotEmpty && await activeBinding(nonce)) {
      await batch.commit(noResult: true);
    }
  }

  /// On a newly completed image order, import actual matching originals only.
  /// Partial exports and missing events are recoverable via an explicit query.
  /// No network requests for fish without pending image orders.
  Future<void> syncIslandPhotos({IslandPhotoLibrary? library}) async {
    final b = await _binding();
    if (b == null) return;
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final profile = await store.profile(fish);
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
      final saved = await photos.db.companionAlbumItemForSource(
        IslandPhotoLibrary.source,
        id,
      );
      // Missing after a verified restore is recoverable. A tombstone or
      // other user decision in the restored album must not be overwritten.
      final usable =
          saved != null &&
          saved.id == task['album'] &&
          saved.lifecycle == 'saved' &&
          !saved.nsfw &&
          saved.hasOriginal &&
          saved.blobId.isNotEmpty;
      if (!await activeBinding(nonce)) return;
      await db.update(
        'island_album_inbox',
        {
          'identity_hash': saved != null ? id : hash,
          'restore_fallback': '',
          if (!usable) ...{
            'album': '',
            'attempts': saved == null ? 0 : 6,
            'retry_at': 0,
          },
        },
        where: 'fish=? AND rid=? AND album=? AND identity_hash=?',
        whereArgs: [fish, task['rid'], task['album'], original],
      );
    }
    final row = await db.query(
      'island_album_inbox',
      where:
          "fish=? AND album='' AND attempts<6 AND retry_at<=? "
          "AND (identity_hash NOT LIKE 'restore:%' OR identity_hash LIKE ?)",
      whereArgs: [fish, now, '$scope%'],
      orderBy: 'at ASC,rid ASC',
      limit: 1,
    );
    if (row.isEmpty) return;
    final firstTask = row.single;
    final rid = firstTask['rid'] as String;
    final partPrefix = rid.startsWith('part:')
        ? rid.substring(0, rid.lastIndexOf(':') + 1)
        : _imagePartPrefix(fish, rid);
    final basket = <Map<String, Object?>>[firstTask];
    // Several prints from one order use one album read, but never share a
    // deletion decision, repair identity, attempt count or file ownership.
    final siblings = await db.query(
      'island_album_inbox',
      where:
          "fish=? AND rid GLOB ? AND rid!=? AND album='' AND attempts<6 AND retry_at<=? "
          "AND (identity_hash NOT LIKE 'restore:%' OR identity_hash LIKE ?)",
      whereArgs: [fish, '$partPrefix*', rid, now, '$scope%'],
      limit: _islandArtFrames - 1,
    );
    basket.addAll(siblings);
    List<Map>? page;
    for (var n = 0; n < basket.length; n++) {
      final task = basket[n];
      final tries = task['attempts'] as int;
      var hash = task['identity_hash'] as String;
      final repair = hash.startsWith(scope);
      final identity = repair ? hash.substring(scope.length) : hash;
      final deadline = now + (60000 << tries);
      final claimed = await db.rawUpdate(
        "UPDATE island_album_inbox SET retry_at=?,attempts=attempts+1 "
        "WHERE fish=? AND rid=? AND retry_at<=? AND attempts=? AND album='' AND identity_hash=? "
        "AND NOT EXISTS(SELECT 1 FROM island_report_attempts "
        "WHERE fish=? AND ref=? AND retry_at>?)",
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
          await activeBinding(nonce) &&
          (await store.profile(fish))['epoch'] == profile['epoch'] &&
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
      try {
        if (!await current()) return;
        page ??= _islandImages(
          await _readIslandAlbum(fish, b['token'] as String),
          fish,
        );
        final oid = task['oid'] as String;
        final matching = <String, Map>{};
        for (final item in page) {
          final key = IslandPhotoLibrary.key(fish, item['item_id'] as String);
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
            final parts = <Map<String, Object?>>[];
            for (final key in matching.keys.take(_islandArtFrames - 1)) {
              final extra = <String, Object?>{
                'fish': fish,
                'rid': '$partPrefix$key',
                'oid': '',
                'identity_hash': key,
                'at': task['at'],
                'attempts': 0,
                'retry_at': 0,
              };
              await txn.insert(
                'island_album_inbox',
                extra,
                conflictAlgorithm: ConflictAlgorithm.ignore,
              );
              if (!basket.any((row) => row['rid'] == extra['rid'])) {
                parts.add(extra);
              }
            }
            return parts;
          });
          hash = lead;
          basket.addAll(additions);
        }
        if (!await current()) return;
        final album = await photos.importPhoto(
          fish: fish,
          item: first,
          download: (id) => _readIslandFile(fish, id),
          current: current,
        );
        if (!await current()) return;
        await db.update(
          'island_album_inbox',
          {'album': album, 'identity_hash': lead, 'restore_fallback': ''},
          where:
              "fish=? AND rid=? AND album='' AND identity_hash=? AND attempts=?",
          whereArgs: [fish, task['rid'], hash, tries + 1],
        );
      } catch (e) {
        if (e is IslandError && e.retryAfter != null) {
          // The server could not serve this original. Wait for its next
          // time slot without exhausting the six permanent-failure retries.
          await db.rawUpdate(
            "UPDATE island_album_inbox SET attempts=? WHERE fish=? AND rid=? "
            "AND album='' AND attempts=? AND identity_hash=?",
            [tries == 0 ? 1 : tries, fish, task['rid'], tries + 1, hash],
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
        if (page == null) return;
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
  // Use the order, not this one item from GET album. An art order can carry
  // up to four images with different IDs.
  await _enqueueIslandImage(db, fish, rid, at, {'order_id': oid});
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
