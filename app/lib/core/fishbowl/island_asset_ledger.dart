part of 'island_coin_ledger.dart';

typedef _AssetId = (String, String);

/// Asset principal and the initial registration have their own journal. A
/// statement can precede the ACK that identifies the order. In that case it
/// stays in ordinary spending until one of its exact, fish-scoped identifiers
/// is bound. No amount, label, car name or time-window matching.
abstract final class _AssetLedger {
  static Future<void> create(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS island_asset_refs(
        fish TEXT NOT NULL, scope TEXT NOT NULL, value TEXT NOT NULL,
        asset TEXT NOT NULL, request TEXT NOT NULL,
        phase TEXT, refund_id TEXT,
        PRIMARY KEY(fish,scope,value,asset,request))
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS island_asset_request
      ON island_asset_refs(fish,asset,request)
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS island_asset_moves(
        fish TEXT NOT NULL, request TEXT NOT NULL, asset TEXT NOT NULL,
        phase TEXT NOT NULL, slot TEXT NOT NULL,
        day TEXT NOT NULL, stamp INTEGER NOT NULL, coins INTEGER NOT NULL,
        PRIMARY KEY(fish,request,phase,slot))
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS island_asset_day
      ON island_asset_moves(fish,day)
    ''');
  }

  static Future<List<Map<String, Object?>>> _lookup(
    DatabaseExecutor db,
    String fish,
    Set<_AssetId> ids,
  ) => db.rawQuery(
    'SELECT DISTINCT asset,request,phase,refund_id FROM island_asset_refs WHERE fish=? AND ('
    '${ids.map((_) => "(scope=? AND value=?)").join(" OR ")})',
    [
      fish,
      for (final (scope, value) in ids) ...[scope, value],
    ],
  );

  static Future<void> _index(
    DatabaseExecutor db,
    String fish,
    String request,
    String asset,
    Set<_AssetId> ids, {
    String? phase,
    String? refundId,
  }) async {
    for (final (scope, value) in ids) {
      await db.rawInsert(
        'INSERT OR IGNORE INTO island_asset_refs(fish,scope,value,asset,request,phase,refund_id) '
        'VALUES (?,?,?,?,?,?,?)',
        [fish, scope, value, asset, request, phase, refundId],
      );
    }
  }

  static Future<void> ownerBid(
    DatabaseExecutor db,
    String fish,
    String id,
  ) async {
    final ids = {('auction', id)};
    final matches = await _lookup(db, fish, ids);
    if (matches.any((r) => r['asset'] != 'candidate')) return;
    await _bind(db, fish, 'auction:id:$id', 'auction', ids);
  }

  static Future<void> link(
    DatabaseExecutor db,
    String fish,
    String request,
    DateTime now, {
    String? kind,
  }) async {
    final ids = <_AssetId>{('turn', request)};
    final saved = (await _lookup(
      db,
      fish,
      ids,
    )).where((r) => r['asset'] == 'car' || r['asset'] == 'plate').firstOrNull;
    if (saved == null && kind == null) return;
    if (saved != null && kind != null && saved['asset'] != kind) {
      throw StateError('Conflicting asset dispatch');
    }
    final asset = kind ?? saved!['asset'] as String;
    // The normal ledger resolves official wire refs to the *current* DSH
    // request. Do not copy a wire ref that a refused retry could reuse.
    final official = await db.rawQuery(
      'SELECT scope,value FROM island_dsh_ids WHERE fish=? AND request=? '
      "AND scope IN ('receipt','order')",
      [fish, request],
    );
    for (final row in official) {
      ids.add((row['scope'] as String, row['value'] as String));
    }
    await _bind(db, fish, request, asset, ids);
  }

  static Future<void> _bind(
    DatabaseExecutor db,
    String fish,
    String request,
    String asset,
    Set<_AssetId> ids,
  ) async {
    final matches = await _lookup(db, fish, ids);
    if (matches.any(
      (r) =>
          r['asset'] != 'candidate' &&
          (r['request'] != request || r['asset'] != asset),
    )) {
      return;
    }
    await _index(db, fish, request, asset, ids);
    // Only loose, individually indexed statement entries are eligible for
    // reclassification. Never touch ordinary orders, seat fees or routes.
    final waiting = matches.where((r) => r['asset'] == 'candidate').toList();
    final seen = <String>{};
    while (waiting.isNotEmpty) {
      final match = waiting.removeLast();
      final entry = match['request'] as String;
      if (!seen.add(entry)) continue;
      final early = await db.rawQuery(
        "SELECT * FROM island_coin_entries WHERE fish=? AND entry=? "
        "AND kind IN ('bill','receipt','credit')",
        [fish, entry],
      );
      if (early.isEmpty) continue;
      final aliases = await db.rawQuery(
        "SELECT scope,value FROM island_asset_refs WHERE fish=? AND asset='candidate' AND request=?",
        [fish, entry],
      );
      final more = {
        for (final row in aliases)
          (row['scope'] as String, row['value'] as String),
      };
      if (more.isEmpty ||
          asset != 'auction' &&
              more.any((id) => id.$1 == 'turn' && id.$2 != request)) {
        continue;
      }
      final related = await _lookup(db, fish, more);
      if (related.any(
        (r) => r['asset'] != 'candidate' && r['request'] != request,
      )) {
        continue;
      }
      // A receipt-only event and an order-only bill can be joined by a
      // third line that arrived before the ACK. Reconcile both in one write.
      waiting.addAll(
        related.where(
          (r) => r['asset'] == 'candidate' && !seen.contains(r['request']),
        ),
      );
      await _index(db, fish, request, asset, more);
      final row = early.single;
      await _book(
        db,
        fish,
        request,
        asset,
        match['phase'] as String,
        row['day'] as String,
        row['stamp'] as int,
        row['coins'] as int,
        refundId: match['refund_id'] as String?,
      );
      await db.delete(
        'island_coin_entries',
        where: 'fish=? AND entry=?',
        whereArgs: [fish, entry],
      );
      await db.delete(
        'island_asset_refs',
        where: "fish=? AND asset='candidate' AND request=?",
        whereArgs: [fish, entry],
      );
    }
  }

  static Future<bool> observe(
    DatabaseExecutor db,
    String fish,
    Map move,
    String? turn,
    String? receipt,
    String? entryId, {
    required bool statement,
    required String day,
    required int stamp,
    required int? coins,
    required bool credit,
    required String entry,
  }) async {
    final owner =
        move['ownerAuction'] == true && (statement || move['fish_id'] == fish);
    final ids = <_AssetId>{
      if (turn != null) ('turn', turn),
      if (receipt != null) ('receipt', receipt),
      if (IslandCoinLedger._id(move['orderId']) case final String id)
        ('order', id),
      if (IslandCoinLedger._id(move['auctionId']) case final String id)
        ('auction', id),
      if (credit)
        if (IslandCoinLedger._id(move['originalReceipt']) case final String id)
          ('receipt', id),
      if (credit)
        if (IslandCoinLedger._id(move['originalOrder']) case final String id)
          ('order', id),
      if (statement && entryId != null) ('entry', entryId),
    };
    if (ids.isEmpty && !owner) return false;
    final bound = ids.isEmpty
        ? <Map<String, Object?>>[]
        : (await _lookup(
            db,
            fish,
            ids,
          )).where((r) => r['asset'] != 'candidate').toList();
    if (bound.length > 1) return false;
    final phase = switch (move['auctionPhase']) {
      'released' => 'released',
      'frozen' when !credit => 'frozen',
      _ => credit ? 'refund' : 'paid',
    };
    final refundId = IslandCoinLedger._id(move['refundId']);
    if (bound.isEmpty && !owner) {
      if (coins != null &&
          coins > 0 &&
          (statement ||
              move['fish_id'] == fish && (turn != null || receipt != null))) {
        await _index(
          db,
          fish,
          entry,
          'candidate',
          ids,
          phase: phase,
          refundId: refundId,
        );
      }
      return false;
    }
    final asset = (bound.firstOrNull?['asset'] ?? 'auction') as String;
    if ((owner || move['auctionPhase'] != null) && asset != 'auction') {
      return false;
    }
    final auction = IslandCoinLedger._id(move['auctionId']);
    final request =
        bound.firstOrNull?['request'] as String? ??
        (auction == null ? 'auction:$entry' : 'auction:id:$auction');
    if (asset != 'auction' && turn != null && turn != request) return false;
    if (ids.isNotEmpty) await _bind(db, fish, request, asset, ids);
    // A v13 statement may predate the new index. Move only the same
    // identified entry, never an unlabelled charge at a similar price.
    if (statement && (turn != null || receipt != null || entryId != null)) {
      await db.delete(
        'island_coin_entries',
        where: "fish=? AND entry=? AND kind IN ('bill','credit')",
        whereArgs: [fish, entry],
      );
    }
    if (coins == null || coins <= 0 && phase != 'released') return true;
    await _book(
      db,
      fish,
      request,
      asset,
      phase,
      day,
      stamp,
      coins,
      refundId: refundId,
    );
    return true;
  }

  static Future<void> _book(
    DatabaseExecutor db,
    String fish,
    String request,
    String asset,
    String phase,
    String day,
    int stamp,
    int coins, {
    String? refundId,
  }) async {
    // A purchase and initial plate are distinct requests. Each can appear
    // through an ACK, an event and multiple rolling statement pages.
    final slot = switch (phase) {
      'frozen' || 'released' => '$stamp',
      'refund' => refundId ?? '',
      _ => '',
    };
    if (phase == 'refund') {
      // One unsplit credit can be replayed with individual refund IDs.
      // Prefer the identified rows, without counting the aggregate twice.
      if (refundId != null) {
        await db.delete(
          'island_asset_moves',
          where: "fish=? AND request=? AND phase='refund' AND slot=''",
          whereArgs: [fish, request],
        );
      } else if ((await db.rawQuery(
        "SELECT 1 FROM island_asset_moves WHERE fish=? AND request=? "
        "AND phase='refund' AND slot<>'' LIMIT 1",
        [fish, request],
      )).isNotEmpty) {
        return;
      }
    }
    await db.insert('island_asset_moves', {
      'fish': fish,
      'request': request,
      'asset': asset,
      'phase': phase,
      'slot': slot,
      'day': day,
      'stamp': stamp,
      'coins': coins,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await IslandCoinLedger._activate(db, fish, day);
  }

  static Future<Map<String, String>> summary(
    DatabaseExecutor db,
    String fish,
    String day,
  ) async {
    final rows = await db.rawQuery(
      "SELECT phase,coins FROM island_asset_moves a WHERE fish=? AND "
      "((day=? AND phase IN ('paid','refund')) OR "
      "(phase='frozen' AND day<=? AND NOT EXISTS ("
      "SELECT 1 FROM island_asset_moves b WHERE b.fish=a.fish AND b.request=a.request "
      "AND b.day<=? AND (b.stamp>a.stamp OR (b.stamp=a.stamp AND b.phase<>'frozen')))))",
      [fish, day, day, day],
    );
    String total(String phase) => IslandCoinLedger._amount(
      rows
          .where((r) => r['phase'] == phase)
          .fold(BigInt.zero, (sum, r) => sum + BigInt.from(r['coins'] as int)),
    );
    return {
      'assetSpent': total('paid'),
      'assetRefunded': total('refund'),
      'assetFrozen': total('frozen'),
    };
  }

  static Future<List<Map<String, dynamic>>> history(
    DatabaseExecutor db,
    String fish,
    String day,
  ) async {
    final rows = await db.rawQuery(
      'SELECT asset,phase,stamp,coins FROM island_asset_moves WHERE fish=? AND day=? '
      'ORDER BY stamp DESC',
      [fish, day],
    );
    return [
      for (final row in rows)
        {
          'asset': row['asset'],
          'phase': row['phase'],
          'at': row['stamp'],
          'coins': IslandCoinLedger._amount(BigInt.from(row['coins'] as int)),
        },
    ];
  }
}
