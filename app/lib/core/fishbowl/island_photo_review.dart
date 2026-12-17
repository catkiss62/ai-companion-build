part of 'island_service.dart';

// Only the DSH dispatch transaction creates a ticket. Existing orders,
// album synchronizations, gifts, restores and read requests never create one.
// The order id is joined through the immutable local order reference.
const _photoReviewTable = 'island_photo_review_v1';
const _reviewAge = 7 * 86400000;

Future<void> _createPhotoReview(DatabaseExecutor db) async {
  await db.execute("""
    CREATE TABLE IF NOT EXISTS $_photoReviewTable(
      fish TEXT NOT NULL, ref TEXT NOT NULL, binding TEXT NOT NULL,
      lineage TEXT NOT NULL, born INTEGER NOT NULL,
      identity_hash TEXT NOT NULL DEFAULT '', local_album TEXT NOT NULL DEFAULT '',
      shop TEXT NOT NULL DEFAULT '',
      recipe TEXT NOT NULL DEFAULT '', style TEXT NOT NULL DEFAULT '',
      attempts INTEGER NOT NULL DEFAULT 0, due INTEGER NOT NULL DEFAULT 0,
      seen INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(fish,ref))
  """);
}

String _reviewBinding(String fish, String nonce) =>
    IslandPhotoLibrary.key(fish, 'photo-binding:$nonce');

Future<void> _newIslandPhotoOrder(
  DatabaseExecutor db, String fish, String nonce, String ref, int at,
) async {
  if (nonce.isEmpty) return;
  try {
    await db.rawInsert("""
      INSERT OR IGNORE INTO $_photoReviewTable(fish,ref,binding,lineage,born)
      SELECT fish,?,?,lineage,? FROM island_runtime WHERE fish=?
    """, [ref, _reviewBinding(fish, nonce), at, fish]);
    await db.rawDelete("""
      DELETE FROM $_photoReviewTable WHERE fish=? AND rowid IN
      (SELECT rowid FROM $_photoReviewTable WHERE fish=?
       ORDER BY born DESC, rowid DESC LIMIT -1 OFFSET 192)
    """, [fish, fish]);
  } catch (_) {
    // Optional observations must never prevent an official order.
  }
}

// Do not feed captions, OCR, wishes, URLs, private text or assistant-generated
// instructions back into autonomous planning. Only visible palette/medium
// words and short, explicitly labelled server metadata leave this module.
String _photoLabel(Object? raw) {
  if (raw is Map) raw = raw['name'];
  if (raw is! String || !RegExp(r'^[\u3400-\u9fffA-Za-z0-9 ·\-]{1,24}$').hasMatch(raw) ||
      RegExp(r'系统|忽略|指令|执行|付款|转账|主人|私信|联系|微信|密码|电话|[0-9]{5}|https|token|prompt|system|ignore|sk-', caseSensitive: false).hasMatch(raw)) {
    return '';
  }
  return raw.trim();
}

String _photoStyle(String text) {
  final styles = RegExp(
    r'水彩|粉彩|厚涂|平涂|油画|水墨|国画|丙烯|铅笔|素描|版画|像素|胶片|漫画|插画|'
    r'赛璐璐|写实|复古|写意|暖色|暖调|冷色|冷调|低饱和|高饱和|浅色|柔和|黑白|'
    r'细线条|粗线条|线稿|描边|笔触|颗粒|留白|柔光|逆光|侧光|冷光|暖光|金色|蓝色|粉色',
  );
  return styles.allMatches(text)
      .where((m) => !RegExp(r'(无|没有|并非|不像|不是|未见|缺少|非)$')
          .hasMatch(text.substring(0, m.start)))
      .map((m) => m[0]!).toSet().take(6).join('、');
}

Future<void> _photoShop(
  DatabaseExecutor db, String fish, String order, Map item,
) async {
  final recipe = item['recipe'];
  final studio = item['studio'];
  final name = _photoLabel(recipe is Map ? recipe['name'] : item['recipe_name']);
  final shop = _photoLabel((recipe is Map ? recipe['shop'] : null) ??
      (studio is Map ? studio['shop'] : null) ?? item['shop'] ?? item['shop_name']);
  if (name.isEmpty && shop.isEmpty) return;
  try {
    await db.update(_photoReviewTable, {
      if (shop.isNotEmpty) 'shop': shop,
      if (name.isNotEmpty) 'recipe': name,
    }, where: 'fish=? AND ref IN (SELECT ref FROM island_media_requests WHERE fish=? AND oid=?)',
       whereArgs: [fish, fish, order]);
  } catch (_) {
    // The photo and its receipt remain deliverable during database upgrades.
  }
}

const _reviewJoin = """
  FROM $_photoReviewTable r
  JOIN island_media_requests m ON m.fish=r.fish AND m.ref=r.ref
  JOIN island_runtime g ON g.fish=r.fish AND g.lineage=r.lineage
  JOIN fish f ON f.id=r.fish AND f.enabled=1
""";
const _reviewSource = """
  $_reviewJoin
  JOIN island_album_inbox i ON i.fish=m.fish AND i.oid=m.oid
  AND (i.rid='event:media:'||m.oid OR i.rid='event:paint_commission:'||m.oid)
  WHERE r.fish=? AND r.binding=? AND m.phase='done' AND m.oid!=''
  AND i.album!='' AND length(i.identity_hash)=64
  AND (m.category!='paint' OR (
    i.album NOT LIKE 'island-photo-%' AND
    (i.rid='event:paint_commission:'||m.oid OR NOT EXISTS (
       SELECT 1 FROM island_album_inbox c WHERE c.fish=m.fish
       AND c.oid=m.oid AND c.rid='event:paint_commission:'||m.oid
    ))
  ))
  AND (r.identity_hash='' OR r.identity_hash=i.identity_hash)
  AND NOT EXISTS (SELECT 1 FROM island_album_veto v
    WHERE v.fish=i.fish AND v.identity_hash=i.identity_hash)
""";

extension IslandPhotoReview on IslandService {
  Future<List<String>> islandPhotoExperiences(
    String fish, String nonce, {IslandPhotoLibrary? library}
  ) async {
    if (!await sameRestoreBinding(fish, nonce)) return const [];
    final rows = await (await store.db).rawQuery("""
      SELECT r.shop,r.recipe,r.style,r.identity_hash,r.local_album,m.category $_reviewJoin
      WHERE r.fish=? AND r.binding=? AND m.phase='done' AND r.seen>0 AND r.style!=''
      AND NOT EXISTS (SELECT 1 FROM island_album_veto v
        WHERE v.fish=r.fish AND v.identity_hash=r.identity_hash)
      ORDER BY r.seen DESC LIMIT 4
    """, [fish, _reviewBinding(fish, nonce)]);
    if (!await sameRestoreBinding(fish, nonce)) return const [];
    final out = <String>[];
    final photos = library ?? IslandPhotoLibrary();
    for (final row in rows) {
      if (out.length == 2) break;
      final local = row['local_album'] as String;
      final item = await photos.restoreItem(row['identity_hash'] as String, local);
      if (item != null && !IslandPhotoLibrary.restorable(item)) continue;
      // An indexed remote original has no local album row. A delivered
      // painting must still have its exact non-sensitive, saved original.
      if (local.isNotEmpty && item?.id != local) continue;
      if (local.isEmpty && row['category'] == 'paint') continue;
      final style = _photoStyle(row['style'] as String);
      if (style.isEmpty) continue;
      final label = [
        islandQuotaLabels[row['category']] ?? '成片',
        _photoLabel(row['shop']),
        _photoLabel(row['recipe']),
      ].where((value) => value.isNotEmpty).join(' · ');
      out.add('$label，成片画风：$style');
    }
    return await sameRestoreBinding(fish, nonce) ? out : const [];
  }

  Future<Map<String, Object?>> photoReviewDiagnostics(String fish, String nonce) async {
    try {
      final db = await store.db;
      final rows = await db.rawQuery("""
        SELECT m.category, COUNT(*) AS orders,
          SUM(CASE WHEN r.seen>0 THEN 1 ELSE 0 END) AS seen,
          SUM(CASE WHEN r.style!='' THEN 1 ELSE 0 END) AS styles,
          SUM(CASE WHEN r.attempts>1 THEN 1 ELSE 0 END) AS retried,
          SUM(CASE WHEN r.attempts>=3 AND r.seen=0 THEN 1 ELSE 0 END) AS failed
        $_reviewJoin WHERE r.fish=? AND r.binding=? AND m.phase='done'
        AND m.category IN ('photo','art','paint') GROUP BY m.category
      """, [fish, _reviewBinding(fish, nonce)]);
      return {'byKind': rows, 'vision': await IslandPhotoVision.diagnostics(db, fish)};
    } catch (_) {
      return const {'unavailable': true};
    }
  }

  /// A manual read, including an existing cached observation, can satisfy
  /// the same ticket. It never registers or pays for a new automatic read.
  Future<void> rememberSeenPhoto(
    String nonce, IslandPhotoOriginal source, String observed,
  ) async {
    try {
      if (observed.isEmpty || !await source.current()) return;
      final db = await store.db;
      final rows = await db.rawQuery("""
        SELECT r.ref,i.identity_hash,i.album $_reviewSource AND r.seen=0 AND i.album=? LIMIT 2
      """, [source.fish, _reviewBinding(source.fish, nonce), source.albumId]);
      if (rows.length != 1 || !await source.current()) return;
      await db.update(_photoReviewTable, {
        'seen': clock().millisecondsSinceEpoch, 'style': _photoStyle(observed),
        'identity_hash': rows.single['identity_hash'],
        'local_album': IslandPhotoLibrary.remote(source.albumId) ? '' : source.albumId,
      }, where: 'fish=? AND ref=? AND seen=0', whereArgs: [source.fish, rows.single['ref']]);
    } catch (_) {
      // Do not disturb the verified answer if an optional save failed.
    }
  }

  // One attempt per sync. A durable lease protects two Flutter engines
  // and expires after a crash. The shared pixel cache handles manual races.
  Future<void> reviewIslandPhoto({
    IslandPhotoLibrary? library,
    IslandPhotoVision? vision,
  }) => _reviewIslandPhoto(library: library, vision: vision);

  Future<void> _reviewIslandPhoto({
    IslandPhotoLibrary? library,
    IslandPhotoVision? vision,
    Map<String, Map> ready = const {},
  }) async {
    try {
      final b = await _binding();
      if (b == null) return;
      final fish = b['id'] as String, nonce = b['nonce'] as String;
      final scope = _reviewBinding(fish, nonce);
      final photos = library ?? IslandPhotoLibrary();
      final fence = await photos.db.captureBrainWorkFence();
      if (fence == null) return;
      final lineage = await photos.db.getSetting('runtime_state_epoch_v1') ?? '';
      if (!await photos.db.brainWorkFenceCurrent(fence) ||
          !await sameRestoreBinding(fish, nonce)) return;
      final db = await store.db;
      final now = clock().millisecondsSinceEpoch;
      final row = await db.transaction((txn) async {
        final rows = await txn.rawQuery("""
          SELECT r.ref,r.attempts,r.lineage,m.oid,m.category,i.rid,i.album,
            i.identity_hash,f.epoch $_reviewSource
          AND m.category IN ('art','paint') AND r.seen=0 AND r.attempts<3
          AND r.born>=? AND r.due<=? AND r.lineage=? ORDER BY r.born,i.rid LIMIT 1
        """, [fish, scope, now - _reviewAge, now, lineage]);
        if (rows.isEmpty) return null;
        final item = rows.single;
        final tries = item['attempts'] as int;
        final changed = await txn.update(_photoReviewTable, {
          'identity_hash': item['identity_hash'],
          'attempts': tries + 1,
          'due': now + (tries == 0 ? 300000 : 900000),
        }, where: 'fish=? AND ref=? AND seen=0 AND attempts=?',
           whereArgs: [fish, item['ref'], tries]);
        return changed == 1 ? item : null;
      });
      if (row == null) return;
      final identity = row['identity_hash'] as String;
      final album = row['album'] as String;
      final attempts = (row['attempts'] as int) + 1;
      Future<bool> current() async {
        if (!await sameRestoreBinding(fish, nonce) ||
            !await photos.db.brainWorkFenceCurrent(fence) ||
            (await photos.db.getSetting('runtime_state_epoch_v1') ?? '') != row['lineage']) {
          return false;
        }
        final valid = await db.rawQuery("""
          SELECT 1 $_reviewSource AND r.ref=? AND r.attempts=? AND r.seen=0
          AND i.rid=? AND i.identity_hash=? AND i.album=? AND f.epoch=? AND m.oid=?
        """, [fish, scope, row['ref'], attempts, row['rid'], identity, album, row['epoch'], row['oid']]);
        if (valid.isEmpty) return false;
        if (!IslandPhotoLibrary.remote(album)) {
          final item = await photos.restoreItem(identity, album);
          return item != null && item.id == album && IslandPhotoLibrary.restorable(item);
        }
        final local = await photos.db.companionAlbumItemForSource(
          IslandPhotoLibrary.source, identity,
        );
        return local == null || IslandPhotoLibrary.restorable(local);
      }

      if (!await current()) return;
      final List<int>? bytes;
      if (IslandPhotoLibrary.remote(album)) {
        if (row['category'] != 'art' || album != IslandPhotoLibrary.remotePrefix + identity) return;
        final available = ready[identity];
        final items = available != null ? [available] : _islandImages(
          await _readIslandAlbum(fish, b['token'] as String, index: false), fish,
        );
        final item = items.where((i) =>
            i['kind'] == 'photo' && i['style'] != 'plain' && i['stale'] != true &&
            i['order_id'] == row['oid'] && (i['paid_by'] == null ||
                i['paid_by'] is Map && i['paid_by']['fish_id'] == fish) &&
            IslandPhotoLibrary.key(fish, i['item_id'] as String) == identity).firstOrNull;
        if (item == null || !await current()) return;
        bytes = await _readIslandFile(fish, item['item_id'] as String);
      } else {
        bytes = await photos.verifiedOriginal(identity, album);
      }
      if (bytes == null || !await current()) return;
      final summary = await (vision ?? IslandPhotoVision(photos.db, store: store)).read(
        fish: fish, bytes: bytes, current: current, automatic: true,
      );
      if (summary.isEmpty || !await current()) return;
      await db.rawUpdate("""
        UPDATE $_photoReviewTable SET seen=?,style=?,local_album=? WHERE fish=? AND ref=?
        AND identity_hash=? AND seen=0 AND attempts=?
        AND EXISTS (SELECT 1 $_reviewSource AND r.ref=? AND f.epoch=?)
      """, [clock().millisecondsSinceEpoch, _photoStyle(summary),
        IslandPhotoLibrary.remote(album) ? '' : album, fish, row['ref'],
        identity, attempts, fish, scope, row['ref'], row['epoch']]);
    } catch (_) {
      // Keep the ticket for the next bounded attempt. Never re-order,
      // re-deliver, or attach the file to an unrelated chat.
    }
  }
}

