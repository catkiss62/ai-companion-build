part of 'island_service.dart';

/// Only retain a local, per-fish hash. An event id can change even when the
/// island publishes a second notification about the same original.
Future<void> createIslandAlbumRecovery(DatabaseExecutor db) async {
  await db.execute(
    'CREATE TABLE IF NOT EXISTS island_album_veto('
    'fish TEXT NOT NULL, identity_hash TEXT NOT NULL, PRIMARY KEY(fish,identity_hash))',
  );
  final rows = await db.rawQuery('PRAGMA table_info(island_album_inbox)');
  for (final column in ['art_retry_at', 'art_checks']) {
    if (rows.isNotEmpty && !rows.any((row) => row['name'] == column)) {
      await db.execute(
        'ALTER TABLE island_album_inbox ADD COLUMN $column INTEGER NOT NULL DEFAULT 0',
      );
    }
  }
  if (rows.isNotEmpty && !rows.any((row) => row['name'] == 'art_retry_at')) {
    // v10 stored a deletion and an exhausted permanent failure the same way.
    // Never assume permission to bring back an original in that ambiguous case.
    await db.execute(
      "INSERT OR IGNORE INTO island_album_veto(fish,identity_hash) "
      "SELECT fish,identity_hash FROM island_album_inbox WHERE album='' "
      "AND attempts>=6 AND length(identity_hash)=64",
    );
    // An unresolved order with no image key cannot be one of those deletion
    // markers. Retry its read once after upgrade, subject to normal expiry.
    await db.execute(
      "UPDATE island_album_inbox SET attempts=0,retry_at=0 "
      "WHERE album='' AND attempts>=6 AND identity_hash='' AND oid!=''",
    );
  }
}

Future<bool> _imageVetoed(
  DatabaseExecutor db,
  String fish,
  String identity,
) async => (await db.query(
  'island_album_veto',
  columns: ['identity_hash'],
  where: 'fish=? AND identity_hash=?',
  whereArgs: [fish, identity],
  limit: 1,
)).isNotEmpty;

void _rememberVeto(Batch batch, String fish, String identity) {
  batch.insert('island_album_veto', {
    'fish': fish,
    'identity_hash': identity,
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
}

bool _artOrder(Map data) {
  final order = data['order'] is Map ? data['order'] as Map : const {};
  return data['style'] == 'art' ||
      order['style'] == 'art' ||
      [
        data['what'],
        order['what'],
      ].whereType<String>().any((name) => name.contains('艺术照'));
}

/// Same order only. A second page can expose additional prints after the
/// lead has already been saved. Child rows never generate notifications.
Future<List<Map<String, Object?>>> _appendArtPrints(
  DatabaseExecutor txn,
  String fish,
  Map parent,
  String lead,
  Iterable<String> keys,
) async {
  final prefix = _imagePartPrefix(fish, parent['rid'] as String);
  final known = await txn.query(
    'island_album_inbox',
    columns: ['rid'],
    where: 'fish=? AND rid GLOB ?',
    whereArgs: [fish, '$prefix*'],
  );
  final seen = {
    lead,
    for (final part in known) (part['rid'] as String).substring(prefix.length),
  };
  final parts = <Map<String, Object?>>[];
  for (final key in keys) {
    if (seen.length >= _islandArtFrames) break;
    if (!seen.add(key) || await _imageVetoed(txn, fish, key)) continue;
    final extra = <String, Object?>{
      'fish': fish,
      'rid': '$prefix$key',
      'oid': '',
      'identity_hash': key,
      'at': parent['at'],
      'attempts': 0,
      'retry_at': 0,
    };
    await txn.insert(
      'island_album_inbox',
      extra,
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    parts.add(extra);
  }
  if (seen.length >= _islandArtFrames) {
    await txn.update(
      'island_album_inbox',
      {'art_retry_at': -1},
      where: 'fish=? AND rid=?',
      whereArgs: [fish, parent['rid']],
    );
  }
  return parts;
}

extension IslandAlbumRecovery on IslandService {
  // Restore runs with the media lock held. Read only the binding here,
  // never the live wallet, held funds, order counts or allowance window.
  Future<({String fish, String nonce})?> restoreBinding() async {
    final binding = await _binding();
    final fish = binding?['id'];
    final nonce = binding?['nonce'];
    if (fish is! String || fish.isEmpty || fish.contains(':') ||
        nonce is! String || nonce.isEmpty) return null;
    return (fish: fish, nonce: nonce);
  }

  // A disabled but still bound fish can stage device-local restore markers.
  // This check grants no network or chat privileges.
  Future<bool> sameRestoreBinding(String fish, String nonce) async {
    final binding = await _binding();
    return binding != null &&
        binding['id'] == fish &&
        binding['nonce'] == nonce;
  }

  Future<void> _indexRequestedOriginal(
    String fish,
    String nonce,
    String identity,
    String albumId,
    IslandPhotoLibrary photos,
  ) async {
    if (!IslandPhotoLibrary.remote(albumId)) {
      final saved = await photos.restoreItem(identity, albumId);
      if (saved == null ||
          saved.id != albumId ||
          !IslandPhotoLibrary.restorable(saved)) {
        return;
      }
    }
    if (!await activeBinding(nonce)) return;
    final db = await store.db;
    await db.transaction((txn) async {
      if (await _imageVetoed(txn, fish, identity)) return;
      final rows = await txn.query(
        'island_album_inbox',
        columns: ['rid'],
        where: 'fish=? AND identity_hash=? AND album=?',
        whereArgs: [fish, identity, albumId],
        limit: 1,
      );
      if (rows.isNotEmpty) return;
      // No order ID or story: an explicit retrieval cannot be re-shared as
      // a new completion and carries no authority to submit another order.
      await txn.insert('island_album_inbox', {
        'fish': fish,
        'rid': 'asked:$identity',
        'at': clock().millisecondsSinceEpoch,
        'oid': '',
        'identity_hash': identity,
        'album': albumId,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    });
  }

  /// One fresh account-wide read can check all outstanding art orders.
  /// After three attempts, only an ordinary refresh can reveal later prints.
  Future<bool> _claimArtCheck(String fish, int now) async {
    final db = await store.db;
    return (await db.rawUpdate(
          "UPDATE island_album_inbox SET art_retry_at=?,art_checks=art_checks+1 "
          "WHERE fish=? AND album!='' AND identity_hash NOT LIKE 'restore:%' "
          "AND art_retry_at>0 AND art_retry_at<=? AND art_checks<3 "
          "AND NOT EXISTS(SELECT 1 FROM island_report_attempts WHERE fish=? AND ref=? AND retry_at>?)",
          [now + 300000, fish, now, fish, _albumReadLimit, now],
        )) >
        0;
  }

  Future<void> _discoverArtPrints(String fish, List<Map> items) async {
    final byOrder = <String, List<Map>>{};
    for (final item in items) {
      final oid = _islandId(item['order_id']);
      if (oid != null && item['kind'] == 'photo') {
        (byOrder[oid] ??= []).add(item);
      }
    }
    if (byOrder.isEmpty) return;
    final db = await store.db;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'island_album_inbox',
        where:
            "fish=? AND oid!='' AND album!='' AND identity_hash NOT LIKE 'restore:%' AND art_retry_at>=0 AND at>=?",
        whereArgs: [fish, clock().millisecondsSinceEpoch - 7 * 86400000],
      );
      for (final parent in rows) {
        final prints = byOrder[parent['oid']];
        if (prints == null ||
            parent['art_retry_at'] == 0 && !prints.any(_artOrder)) {
          continue;
        }
        await _appendArtPrints(
          txn,
          fish,
          parent,
          parent['identity_hash'] as String,
          prints.map(
            (item) => IslandPhotoLibrary.key(fish, item['item_id'] as String),
          ),
        );
      }
    });
  }
}
