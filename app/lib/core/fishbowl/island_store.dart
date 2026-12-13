import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'island_client.dart';
import 'island_coin_ledger.dart';
import 'island_service.dart'
    show
        createIslandSessions,
        createIslandWishes,
        createIslandErrands,
        upgradeIslandErrandSources,
        createIslandRestoreFallbacks,
        createIslandSocial,
        createIslandMedia,
        createIslandAlbum,
        createIslandAlbumRecovery,
        createIslandReports,
        settleIslandMedia;

const islandQuotas = {'photo': 5, 'art': 2, 'paint': 2, 'song': 2};
const islandQuotaLabels = {
  'photo': '普通照片',
  'art': '艺术照片',
  'paint': '定制绘画',
  'song': '岛内点歌',
};

class IslandStore {
  IslandStore({Future<Database> Function()? open}) : _open = open ?? _openLocal;
  final Future<Database> Function() _open;
  Future<Database>? _db;
  Future<Database> get db async {
    try {
      return await (_db ??= _open());
    } catch (_) {
      _db = null;
      rethrow;
    }
  }

  static Future<Database> _openLocal() async {
    final dir = await getApplicationSupportDirectory();
    return openDatabase(
      p.join(dir.path, 'fishbowl_device_v1.db'),
      version: 13,
      onCreate: (db, _) => create(db),
      onUpgrade: upgrade,
    );
  }

  static Future<void> upgrade(Database db, int old, int next) async {
    if (old < 2) await _createOrders(db);
    if (old < 3) await _createIslandRuntime(db);
    if (old < 4) await _createStream(db);
    if (old < 5) await _createSpriteOrders(db);
    if (old < 6 && next >= 6) await _createContinuity(db);
    if (old < 7 && next >= 7) {
      if (old >= 6) await createIslandWishes(db);
      await _createReceiver(db);
    }
    if (old < 8 && next >= 8) await createIslandErrands(db);
    if (old < 9 && next >= 9) await _createActivity(db);
    if (old < 10 && next >= 10) await _createV10(db);
    if (old < 11 && next >= 11) await createIslandAlbumRecovery(db);
    if (old < 13 && next >= 12) await IslandCoinLedger.create(db);
    if (old < 13 && next >= 13) {
      final columns = await db.rawQuery('PRAGMA table_info(island_decisions)');
      if (columns.isNotEmpty && !columns.any((c) => c['name'] == 'jy_check')) {
        await db.execute(
          'ALTER TABLE island_decisions ADD COLUMN jy_check TEXT',
        );
      }
    }
  }

  static Future<void> _createV10(Database db) async {
    await upgradeIslandErrandSources(db);
    await createIslandRestoreFallbacks(db);
    await db.execute(
      'CREATE INDEX IF NOT EXISTS island_private_message ON island_private_effects(message)',
    );
  }

  static Future<void> _createActivity(Database db) async {
    await createIslandSessions(db);
    await initSpendV9(db);
    final names = (await db.rawQuery(
      'PRAGMA table_info(island_stories)',
    )).map((r) => r['name']).toSet();
    for (final name in ['memory_nonce', 'memory_restore']) {
      if (!names.contains(name)) {
        await db.execute(
          "ALTER TABLE island_stories ADD COLUMN $name TEXT NOT NULL DEFAULT ''",
        );
      }
    }
  }

  static Future<void> create(Database db) async {
    await db.execute(
      'CREATE TABLE fish (id TEXT PRIMARY KEY, status TEXT NOT NULL, synced INTEGER NOT NULL, '
      'enabled INTEGER NOT NULL DEFAULT 0, cents INTEGER NOT NULL DEFAULT 100, quotas TEXT NOT NULL DEFAULT "{}")',
    );
    await db.execute(
      'CREATE TABLE receipts (fish TEXT NOT NULL, rid TEXT NOT NULL, at INTEGER NOT NULL, '
      'label TEXT NOT NULL, action TEXT NOT NULL, detail TEXT NOT NULL, spent TEXT NOT NULL, PRIMARY KEY(fish,rid))',
    );
    await db.execute(
      'CREATE INDEX island_receipt_time ON receipts(fish,at DESC)',
    );
    await _createOrders(db);
    await _createIslandRuntime(db);
    await _createStream(db);
    await _createSpriteOrders(db);
    await _createContinuity(db);
    await _createReceiver(db);
    await createIslandErrands(db);
    await _createActivity(db);
    await _createV10(db);
    await createIslandAlbumRecovery(db);
    await IslandCoinLedger.create(db);
  }

  static Future<void> _createReceiver(Database db) async {
    await db.execute(
      'CREATE TABLE IF NOT EXISTS island_claims (fish TEXT NOT NULL,turn TEXT NOT NULL,'
      'epoch INTEGER NOT NULL,owner TEXT NOT NULL,expires INTEGER NOT NULL,'
      'attempts INTEGER NOT NULL, PRIMARY KEY(fish,turn))',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS island_receiver_state (fish TEXT PRIMARY KEY, stats TEXT NOT NULL)',
    );
    await createIslandReports(db);
  }

  static Future<void> _createContinuity(Database db) async {
    await db.execute(
      'CREATE TABLE island_decisions (fish TEXT NOT NULL, key TEXT NOT NULL, '
      'at INTEGER NOT NULL, state TEXT NOT NULL, title TEXT NOT NULL, detail TEXT NOT NULL, '
      'jy_check TEXT, PRIMARY KEY(fish,key))',
    );
    await db.execute(
      'CREATE INDEX island_decision_time ON island_decisions(fish,at DESC)',
    );
    await db.execute(
      'CREATE TABLE island_runtime (fish TEXT PRIMARY KEY, lineage TEXT NOT NULL)',
    );
    await createIslandWishes(db);
    await createIslandSocial(db);
    await createIslandMedia(db);
    await createIslandAlbum(db);
  }

  // The island belongs to this device. Invalidate unfinished app intents when
  // ordinary data is restored, without rewinding server receipts or expenses.
  Future<bool> observeLineage(String fish, String lineage) async =>
      (await db).transaction((txn) async {
        final previous = await txn.query(
          'island_runtime',
          columns: ['lineage'],
          where: 'fish=?',
          whereArgs: [fish],
        );
        if (previous.isNotEmpty && previous.single['lineage'] == lineage) {
          return false;
        }
        await txn.insert('island_runtime', {
          'fish': fish,
          'lineage': lineage,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        if (previous.isEmpty) return false;
        await txn.rawUpdate('UPDATE fish SET epoch=epoch+1 WHERE id=?', [fish]);
        await _cancelPending(txn, fish);
        await _suppressPendingShares(txn, fish);
        return true;
      });

  static final _secret = RegExp(
    r'(?:fbo_|isk_|sk-)[A-Za-z0-9_-]+|https?://\S+|\bBearer\s+\S+',
    caseSensitive: false,
  );

  static String _display(String text, int max) => islandText(
    text.replaceAll(_secret, '＊＊＊').replaceAll(RegExp(r'[\x00-\x1F]+'), ' '),
    max,
  );

  Future<void> decision(
    String fish,
    String key,
    DateTime now,
    String title,
    String detail, {
    String state = '处理中',
    String? jingyuCheck,
  }) async {
    if (key.isEmpty || fish.isEmpty) return;
    final sql = await db;
    await sql.transaction((txn) async {
      await txn.insert('island_decisions', {
        'fish': fish,
        'key': key,
        'at': now.millisecondsSinceEpoch,
        'title': _display(title, 80),
        'detail': _display(detail, 240),
        'state': _display(state, 28),
        if (jingyuCheck != null) 'jy_check': jingyuCheck,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.rawDelete(
        'DELETE FROM island_decisions WHERE rowid IN '
        '(SELECT rowid FROM island_decisions WHERE fish=? ORDER BY at DESC,rowid DESC LIMIT -1 OFFSET 30)',
        [fish],
      );
    });
  }

  Future<List<Map<String, Object?>>> decisions(
    String fish, {
    int limit = 30,
  }) async => (await db).query(
    'island_decisions',
    columns: ['at', 'title', 'state', 'detail', 'jy_check'],
    where: 'fish=?',
    whereArgs: [fish],
    orderBy: 'at DESC, rowid DESC',
    limit: limit.clamp(1, 30).toInt(),
  );

  static Future<void> _createSpriteOrders(Database db) async {
    await db.execute(
      "CREATE TABLE island_sprite_orders(fish TEXT NOT NULL, ref TEXT PRIMARY KEY, nonce TEXT NOT NULL, epoch INTEGER NOT NULL, cents INTEGER NOT NULL, height REAL NOT NULL, expires INTEGER NOT NULL, phase TEXT NOT NULL DEFAULT 'offered', result TEXT NOT NULL DEFAULT '', receipt TEXT NOT NULL DEFAULT '', touched INTEGER NOT NULL DEFAULT 0)",
    );
    await db.execute(
      'CREATE INDEX island_sprite_fish ON island_sprite_orders(fish,phase)',
    );
  }

  Future<Map<String, Object?>?> spriteOrder(String fish, String ref) async {
    final rows = await (await db).query(
      'island_sprite_orders',
      where: 'fish=? AND ref=?',
      whereArgs: [fish, ref],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<Map<String, Object?>> offerSprite(
    String fish,
    String ref,
    String nonce,
    int epoch,
    int cents,
    double height,
    DateTime now,
  ) async => (await db).transaction((txn) async {
    final at = now.millisecondsSinceEpoch;
    final rows = await txn.rawQuery(
      "SELECT * FROM island_sprite_orders WHERE fish=? AND (ref=? OR phase IN ('sending','unknown') OR (phase='offered' AND nonce=? AND epoch=? AND expires>?)) ORDER BY CASE WHEN ref=? THEN 0 ELSE 1 END LIMIT 1",
      [fish, ref, nonce, epoch, at, ref],
    );
    if (rows.isNotEmpty) {
      final old = rows.first;
      if (old['ref'] != ref &&
          {'sending', 'unknown'}.contains(old['phase']) &&
          old['cents'] == cents) {
        final authorization = {
          'nonce': nonce,
          'epoch': epoch,
          'expires': at + const Duration(minutes: 10).inMilliseconds,
        };
        await txn.update(
          'island_sprite_orders',
          authorization,
          where: 'fish=? AND ref=?',
          whereArgs: [fish, old['ref']],
        );
        return {...old, ...authorization};
      }
      return old;
    }
    final row = <String, Object?>{
      'fish': fish,
      'ref': ref,
      'nonce': nonce,
      'epoch': epoch,
      'cents': cents,
      'height': height,
      'expires': at + const Duration(minutes: 10).inMilliseconds,
      'phase': 'offered',
      'result': '',
    };
    await txn.insert('island_sprite_orders', row);
    return row;
  });

  static Future<void> _createStream(Database db) async {
    await db.execute(
      "CREATE TABLE island_stream(fish TEXT PRIMARY KEY,cursor TEXT NOT NULL DEFAULT '',owner TEXT NOT NULL DEFAULT '',until_ms INTEGER NOT NULL DEFAULT 0,synced INTEGER NOT NULL DEFAULT 0)",
    );
    await db.execute(
      "CREATE TABLE island_stories(fish TEXT NOT NULL,rid TEXT NOT NULL,at INTEGER NOT NULL,kind TEXT NOT NULL,detail TEXT NOT NULL,memory INTEGER NOT NULL DEFAULT 0,shared INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(fish,rid))",
    );
  }

  Future<void> notice(
    String fish,
    Object? version,
    Object? operation,
    DateTime now, {
    required bool blocked,
    required int epoch,
  }) async {
    if (operation is! String ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(operation)) {
      return;
    }
    final v =
        version is String && RegExp(r'^[0-9a-fA-F]{6,64}$').hasMatch(version)
        ? version
        : 'unknown';
    await (await db).rawInsert(
      "INSERT OR IGNORE INTO receipts(fish,rid,at,label,action,detail,spent) SELECT ?,?,?,?,?,?,'' FROM fish WHERE id=? AND enabled=1 AND epoch=?",
      [
        fish,
        'compat:$v:$operation',
        now.millisecondsSinceEpoch,
        blocked ? '按设置关闭' : '当前版本未支持',
        '岛上玩法',
        blocked
            ? '本机设置未开放这项操作（$operation）。'
            : '岛上出现新的操作（$operation），可以先在指南里查看。',
        fish,
        epoch,
      ],
    );
  }

  static Future<void> _createIslandRuntime(Database db) async {
    await db.execute(
      'ALTER TABLE fish ADD COLUMN autonomous INTEGER NOT NULL DEFAULT 0',
    );
    await db.execute(
      'ALTER TABLE fish ADD COLUMN fixed_high INTEGER NOT NULL DEFAULT 0',
    );
    await db.execute(
      'ALTER TABLE fish ADD COLUMN epoch INTEGER NOT NULL DEFAULT 0',
    );
    await db.execute(
      'CREATE TABLE island_poll_lease(slot INTEGER PRIMARY KEY, owner TEXT NOT NULL, until_ms INTEGER NOT NULL)',
    );
    await db.execute(
      'CREATE TABLE island_guide(fish TEXT PRIMARY KEY, version TEXT NOT NULL, body TEXT NOT NULL)',
    );
    await db.execute(
      'CREATE TABLE island_spend_holds(fish TEXT NOT NULL,turn TEXT NOT NULL, day TEXT NOT NULL, micros INTEGER NOT NULL, base INTEGER NOT NULL DEFAULT 0, confirmed INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(fish,turn))',
    );
    await db.execute(
      'CREATE TABLE island_turns(fish TEXT NOT NULL, turn TEXT NOT NULL, answer TEXT NOT NULL, expires INTEGER NOT NULL, done INTEGER NOT NULL DEFAULT 0, sent INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(fish,turn))',
    );
  }

  Future<bool> pollLease(String owner, DateTime now) async {
    final ms = now.millisecondsSinceEpoch;
    return (await db).transaction((txn) async {
      final r = await txn.query('island_poll_lease', where: 'slot=1', limit: 1);
      if (r.isNotEmpty &&
          r.first['owner'] != owner &&
          (r.first['until_ms'] as int) > ms) {
        return false;
      }
      await txn.insert('island_poll_lease', {
        'slot': 1,
        'owner': owner,
        'until_ms': ms + 47000,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return true;
    });
  }

  Future<void> releasePoll(String owner) async {
    await (await db).delete(
      'island_poll_lease',
      where: 'slot=1 AND owner=?',
      whereArgs: [owner],
    );
  }

  Future<void> setHigh(String fish, bool on) async {
    await (await db).update(
      'fish',
      {'fixed_high': on ? 1 : 0},
      where: 'id=?',
      whereArgs: [fish],
    );
  }

  Future<int> heldMicros(String fish) async {
    final rows = await (await db).rawQuery(
      'SELECT COALESCE(SUM(micros),0) AS n FROM island_spend_holds WHERE fish=? AND confirmed=0',
      [fish],
    );
    return rows.single['n'] as int;
  }

  /// Unresolved holds survive midnight. Group the same rows as heldMicros,
  /// without exposing order references, recipients or private messages.
  Future<Map<String, int>> heldBySource(String fish) async {
    final rows = await (await db).rawQuery(
      '''
      SELECT CASE WHEN m.ref IS NOT NULL THEN 'media'
                  WHEN s.ref IS NOT NULL THEN 'sprite'
                  WHEN t.turn IS NOT NULL THEN 'gift'
                  ELSE 'other' END AS source,
             SUM(h.micros) AS amount
      FROM island_spend_holds h
      LEFT JOIN island_media_requests m ON m.fish=h.fish AND m.ref=h.turn
      LEFT JOIN island_sprite_orders s ON s.fish=h.fish AND s.ref=h.turn
      LEFT JOIN island_turns t ON t.fish=h.fish AND t.turn=h.turn
      WHERE h.fish=? AND h.confirmed=0
      GROUP BY source
      ''',
      [fish],
    );
    return {
      for (final row in rows) row['source'] as String: row['amount'] as int,
    };
  }

  static Future<void> _suppressPendingShares(
    Transaction txn,
    String fish,
  ) async {
    await txn.rawUpdate(
      'UPDATE island_stories SET shared=-1 WHERE fish=? AND shared=0',
      [fish],
    );
  }

  static Future<void> _cancelPending(Transaction txn, String id) async {
    await IslandCoinLedger.cancelReserved(txn, id);
    await expireMediaReservations(txn, id, null);
    await txn.rawUpdate(
      "UPDATE island_sessions SET state='ended', reason='已停止',heartbeat=0,aim='',destination='' WHERE fish=? AND state!='ended'",
      [id],
    );
    await txn.rawUpdate(
      "UPDATE island_errands SET phase='cancelled',report='' WHERE fish=? AND (phase='open' OR report='pending')",
      [id],
    );
    await txn.rawUpdate(
      "UPDATE island_wishes SET phase='closed',aim='',destination='',"
      "result='原有行程已停止跟进。实际结果以岛服回执为准。' WHERE fish=? AND phase<>'closed'",
      [id],
    );
    await txn.rawDelete(
      'DELETE FROM island_spend_holds WHERE fish=? AND confirmed=0 AND turn IN (SELECT turn FROM island_turns WHERE fish=? AND sent IN (0,2))',
      [id, id],
    );
    await txn.update(
      'island_turns',
      {'done': 2},
      where: 'fish=? AND done=0',
      whereArgs: [id],
    );
  }

  // A rate-limited gift can retry only the same staged answer after taking
  // out a fresh reservation. Keep this distinct from an interrupted send.
  static const declinedGift = 2;

  Future<bool> coinTurnAllowed(String fish, String turn, DateTime now) async =>
      (await db).transaction((txn) async {
        if (!await IslandCoinLedger.allowed(txn, fish, turn, now)) return false;
        await txn.update(
          'island_coin_orders',
          {'checked': now.millisecondsSinceEpoch},
          where: 'fish=? AND turn=?',
          whereArgs: [fish, turn],
        );
        return true;
      });

  // A competing worker may have claimed the same turn. Only unsubmitted
  // reservations can be cancelled here; sent orders reconcile by receipt.
  Future<void> releaseCoinTurn(String fish, String turn) async {
    await (await db).transaction((txn) async {
      final affected = await txn.rawUpdate(
        "UPDATE island_coin_orders SET phase='cancelled' WHERE fish=? AND turn=? AND phase='reserved'",
        [fish, turn],
      );
      if (affected == 1) {
        await txn.rawUpdate(
          'UPDATE island_turns SET done=2 WHERE fish=? AND turn=? AND done=0',
          [fish, turn],
        );
      }
    });
  }

  // A sent reservation is released only for a confirmed refusal of the
  // original request. A concurrent receipt wins over a late response.
  Future<bool> rejectCoinTurn(
    String fish,
    String turn,
    int epoch,
  ) async => (await db).transaction((txn) async {
    final affected = await txn.rawUpdate(
      "UPDATE island_coin_orders SET phase='cancelled' "
      "WHERE fish=? AND turn=? AND epoch=? AND phase='sent' "
      'AND EXISTS(SELECT 1 FROM island_turns t WHERE t.fish=? AND t.turn=? AND t.sent=1 AND t.done=0)',
      [fish, turn, epoch, fish, turn],
    );
    if (affected == 0) return false;
    await txn.rawUpdate(
      'UPDATE island_turns SET done=2 WHERE fish=? AND turn=? AND done=0',
      [fish, turn],
    );
    return true;
  });

  Future<bool> dispatch(
    String fish,
    String id,
    int epoch, {
    int? expectedSent,
    DateTime? now,
  }) async => (await db).transaction((txn) async {
    final coin = (await txn.query(
      'island_coin_orders',
      columns: ['checked'],
      where: 'fish=? AND turn=?',
      whereArgs: [fish, id],
    )).firstOrNull;
    final stamp = now?.millisecondsSinceEpoch ?? coin?['checked'] as int?;
    if (coin != null &&
        !await IslandCoinLedger.allowed(
          txn,
          fish,
          id,
          DateTime.fromMillisecondsSinceEpoch(stamp!, isUtc: true),
        )) {
      return false;
    }
    final n = await txn.rawUpdate(
      'UPDATE island_turns SET sent=1 WHERE fish=? AND turn=? AND done=0 '
      '${expectedSent == null ? '' : 'AND sent=? '}AND EXISTS '
      '(SELECT 1 FROM fish WHERE id=? AND epoch=? AND enabled=1 AND autonomous=1)',
      [fish, id, ?expectedSent, fish, epoch],
    );
    if (coin != null && n == 1) {
      await txn.update(
        'island_coin_orders',
        {'phase': 'sent', 'sent_at': stamp},
        where: 'fish=? AND turn=?',
        whereArgs: [fish, id],
      );
    }
    return n == 1;
  });

  Future<void> rejectGift(String fish, String id, {required bool retry}) async {
    await (await db).transaction((txn) async {
      final n = await txn.delete(
        'island_spend_holds',
        where: 'fish=? AND turn=? AND confirmed=0',
        whereArgs: [fish, id],
      );
      if (n == 1) {
        await txn.update(
          'island_turns',
          retry ? {'sent': declinedGift} : {'done': 2},
          where: 'fish=? AND turn=? AND done=0 AND sent=1',
          whereArgs: [fish, id],
        );
      }
    });
  }

  Future<void> autonomy(String id, bool on) async {
    await (await db).transaction((txn) async {
      await txn.rawUpdate(
        'UPDATE fish SET autonomous=?, epoch=epoch+1 WHERE id=? AND enabled=1',
        [on ? 1 : 0, id],
      );
      if (!on) await _cancelPending(txn, id);
    });
  }

  Future<Map<String, Object?>?> guide(String fish) async {
    final rows = await (await db).query(
      'island_guide',
      where: 'fish=?',
      whereArgs: [fish],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> saveGuide(
    String fish,
    String version,
    String body, {
    String? previous,
  }) async {
    final data = {'fish': fish, 'version': version, 'body': body};
    if (previous == null) {
      await (await db).insert(
        'island_guide',
        data,
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    } else {
      await (await db).update(
        'island_guide',
        data,
        where: 'fish=? AND version=?',
        whereArgs: [fish, previous],
      );
    }
  }

  Future<Map<String, Object?>?> savedTurn(String fish, String turn) async {
    final rows = await (await db).rawQuery(
      'SELECT t.*, o.turn AS coinAction FROM island_turns t '
      'LEFT JOIN island_coin_orders o ON t.fish=o.fish AND t.turn=o.turn '
      'WHERE t.fish=? AND t.turn=?',
      [fish, turn],
    );
    if (rows.isEmpty) return null;
    final row = Map<String, Object?>.of(rows.single);
    if (row.remove('coinAction') != null) row['coinAction'] = true;
    return row;
  }

  // NULL excess denotes an older row whose base included all pending orders.
  // Its historical floor remains conservative until the next Beijing day.
  static Future<void> initSpendV9(DatabaseExecutor db) async {
    for (final (table, column) in const [
      ('island_spend_holds', 'excess'),
      ('island_media_requests', 'reserved_until'),
    ]) {
      final columns = await db.rawQuery('PRAGMA table_info($table)');
      if (!columns.any((row) => row['name'] == column)) {
        await db.execute('ALTER TABLE $table ADD COLUMN $column INTEGER');
      }
    }
  }

  // Only the PRE-dispatch lease can expire. Never expire old sending rows,
  // unknown outcomes or a paid order merely because a day/week rolled over.
  static Future<void> expireMediaReservations(
    Transaction txn,
    String fish,
    DateTime? now,
  ) async {
    if (now != null) {
      // A photo may be the first paid request following an interruption.
      // Reclaim only gifts for which no answer can still have been accepted.
      await txn.rawDelete(
        'DELETE FROM island_spend_holds WHERE fish=? AND confirmed=0 '
        'AND turn IN (SELECT turn FROM island_turns WHERE fish=? AND '
        'sent IN (0,2) AND (done=2 OR expires<=?))',
        [fish, fish, now.millisecondsSinceEpoch],
      );
    }
    final rows = await txn.query(
      'island_media_requests',
      columns: ['ref'],
      where: now == null
          ? "fish=? AND phase='reserved' AND oid IS NULL"
          : "fish=? AND phase='reserved' AND oid IS NULL AND reserved_until<=?",
      whereArgs: [fish, if (now != null) now.millisecondsSinceEpoch],
    );
    for (final row in rows) {
      final args = [fish, row['ref']];
      await txn.update(
        'island_media_requests',
        {'phase': 'cancelled'},
        where: 'fish=? AND ref=?',
        whereArgs: args,
      );
      await txn.delete(
        'media_orders',
        where: "fish=? AND oid=? AND state='making'",
        whereArgs: args,
      );
      await txn.delete(
        'island_spend_holds',
        where: 'fish=? AND turn=? AND confirmed=0',
        whereArgs: args,
      );
    }
  }

  // One day's settled payments, read before the remote bill and again under
  // the reservation's write lock. Equal totals can hide a refund and a new
  // charge, so compare the actual (small, day-scoped) set, not its sum.
  static Future<String> settledSnapshot(
    DatabaseExecutor db,
    String fish,
    String day,
  ) async => jsonEncode(
    await db.query(
      'island_spend_holds',
      columns: ['turn', 'micros'],
      where: 'fish=? AND day=? AND confirmed=1 AND micros>0',
      whereArgs: [fish, day],
      orderBy: 'turn',
    ),
  );

  // Persist only the observed spend that isn't accounted for by confirmed
  // local rows. An earlier pending order must not become part of a later
  // order's permanent base. Unknown charges remain reserved across days.
  static Future<({int held, int floor, int base, int excess})> spendLedger(
    DatabaseExecutor db,
    String fish,
    String day,
    int spent, {
    String? except,
  }) async {
    final ledger = (await db.rawQuery(
      'SELECT COALESCE(SUM(CASE WHEN confirmed=0 THEN micros ELSE 0 END),0) AS held, '
      'COALESCE(SUM(CASE WHEN confirmed=1 THEN micros ELSE 0 END),0) AS paid, '
      'COALESCE(SUM(CASE WHEN confirmed=0 AND day=? AND EXISTS('
      'SELECT 1 FROM island_media_requests m WHERE m.fish=h.fish AND m.ref=h.turn '
      "AND m.oid IS NOT NULL AND m.phase IN ('making','done')) "
      'THEN micros ELSE 0 END),0) AS awaiting_price, '
      'COALESCE(MAX(CASE WHEN day=? THEN excess ELSE 0 END),0) AS extra, '
      'COALESCE(MAX(CASE WHEN excess IS NULL AND confirmed=1 THEN base+micros ELSE 0 END),0) AS old_floor, '
      'COALESCE(SUM(CASE WHEN excess IS NULL AND confirmed=1 THEN micros ELSE 0 END),0) AS old_paid '
      'FROM island_spend_holds h WHERE fish=? AND (day=? OR confirmed=0) '
      '${except == null ? '' : 'AND turn<>?'}',
      [day, day, fish, day, if (except != null) except],
    )).single;
    final held = ledger['held'] as int, paid = ledger['paid'] as int;
    final legacy = (ledger['old_floor'] as int) - (ledger['old_paid'] as int);
    final extra = ledger['extra'] as int;
    final floor = paid + (extra > legacy ? extra : legacy);
    // A server bill can already include an accepted order while the order
    // is still making. Keep the complete bill and the entire hold for this
    // decision. Only carry forward the minimum demonstrable *other* spend,
    // so final pricing or a refund doesn't leave a second permanent charge.
    // Never erase an earlier floor, nor offset a bill with an unsubmitted
    // request or a previous day's pending charge.
    final accounted = paid + (ledger['awaiting_price'] as int);
    return (
      held: held,
      floor: floor,
      base: (spent > floor ? spent : floor) + held,
      excess: spent > accounted ? spent - accounted : 0,
    );
  }

  Future<bool> stageTurn(
    String fish,
    String id,
    Map answer,
    int expires,
    DateTime now, {
    int reserveCents = 0,
    int? spentMicros,
    int? serverCapCents,
    int? availableMicros,
    String? spriteBinding,
    String? beforeBill,
    Map<String, Object?>? coinIntent,
    int? coinEpoch,
  }) async {
    if (expires <= now.millisecondsSinceEpoch) return false;
    return (await db).transaction((txn) async {
      if (coinIntent != null) {
        if (reserveCents != 0 || coinEpoch == null || spriteBinding != null) {
          return false;
        }
        await expireMediaReservations(txn, fish, now);
        if (!await IslandCoinLedger.reserve(
          txn,
          fish,
          id,
          coinEpoch,
          now,
          expires,
          coinIntent,
        )) {
          return false;
        }
      }
      if (spriteBinding != null) {
        final rows = await txn.rawQuery(
          "SELECT s.phase,s.touched,s.cents FROM island_sprite_orders s JOIN fish f ON f.id=s.fish WHERE s.fish=? AND s.ref=? AND s.nonce=? AND s.epoch=f.epoch AND f.enabled=1 AND s.expires>?",
          [fish, id, spriteBinding, now.millisecondsSinceEpoch],
        );
        if (rows.isEmpty || rows.first['cents'] != reserveCents) return false;
        final row = rows.first;
        // A crashed or ambiguous send can only replay the same island reference.
        if (row['phase'] == 'sending' || row['phase'] == 'unknown') {
          if (now.millisecondsSinceEpoch - (row['touched'] as int) < 30000) {
            return false;
          }
        } else if (row['phase'] != 'offered') {
          return false;
        }
      }
      await txn.rawDelete(
        'DELETE FROM island_spend_holds WHERE confirmed=0 AND EXISTS '
        '(SELECT 1 FROM island_turns t WHERE t.fish=island_spend_holds.fish AND t.turn=island_spend_holds.turn AND t.sent IN (0,2) AND t.expires<?)',
        [now.millisecondsSinceEpoch],
      );
      // Most turn bodies live two days. A retail painting also needs a
      // delivery pointer for seven days and its work key while payment
      // remains on the ledger. Retire only the pointer, never the key.
      const delivery = ',"paint_delivery":';
      await txn.rawUpdate(
        "UPDATE island_turns SET answer=substr(answer,1,instr(answer,?)-1)||'}' "
        "WHERE sent=1 AND done=1 AND answer LIKE ? AND instr(answer,?)>0 "
        "AND EXISTS(SELECT 1 FROM island_coin_orders c WHERE "
        "c.fish=island_turns.fish AND c.turn=island_turns.turn AND c.checked<?)",
        [
          delivery,
          '{"paint_buy":%,"paint_delivery":%',
          delivery,
          now.subtract(const Duration(days: 7)).millisecondsSinceEpoch,
        ],
      );
      await txn.delete(
        'island_turns',
        where:
            'expires < ? AND NOT EXISTS (SELECT 1 FROM island_spend_holds h WHERE h.fish=island_turns.fish AND h.turn=island_turns.turn AND h.confirmed=0) '
            'AND NOT (sent=1 AND done<>2 AND answer LIKE ? AND EXISTS '
            '(SELECT 1 FROM island_coin_orders c WHERE c.fish=island_turns.fish '
            "AND c.turn=island_turns.turn AND c.phase IN ('sent','done')))",
        whereArgs: [
          now.subtract(const Duration(days: 2)).millisecondsSinceEpoch,
          '{"paint_buy":%',
        ],
      );
      if (reserveCents > 0) {
        if (spentMicros == null) return false;
        await expireMediaReservations(txn, fish, now);
        final profile = (await txn.query(
          'fish',
          where: 'id=?',
          whereArgs: [fish],
          limit: 1,
        )).single;
        int limit = profile['cents'] as int;
        if (serverCapCents != null && serverCapCents < limit) {
          limit = serverCapCents;
        }
        final day = now
            .toUtc()
            .add(const Duration(hours: 8))
            .toIso8601String()
            .substring(0, 10);
        if (beforeBill != null &&
            beforeBill != await settledSnapshot(txn, fish, day)) {
          return false;
        }
        final pending = await txn.query(
          'island_spend_holds',
          where: 'fish=? AND turn=?',
          whereArgs: [fish, id],
          limit: 1,
        );
        if (pending.isNotEmpty &&
            ((pending.first['day'] != day && spriteBinding == null) ||
                pending.first['confirmed'] != 0 ||
                pending.first['micros'] != reserveCents * 10000)) {
          return false;
        }
        final ledger = await spendLedger(
          txn,
          fish,
          day,
          spentMicros,
          except: id,
        );
        // The website aggregate includes wallet top-ups. Enforce it only
        // against the website's cap, even before our first quote arrives.
        final local = await IslandCoinLedger.summary(
          txn,
          fish,
          now,
          except: id,
        );
        final reserve = reserveCents * 10000;
        // A ticket top-up can already be in the website bill. Compare the
        // local purchasing-power cap and the website cash cap independently.
        if (reserve > (local['localLeftMicros'] as int) ||
            reserve > limit * 10000 ||
            (serverCapCents != null &&
                ledger.base + reserve > serverCapCents * 10000) ||
            availableMicros != null &&
                ledger.held + reserve > availableMicros) {
          return false;
        }
        if (pending.isNotEmpty && pending.first['day'] != day) {
          await txn.update(
            'island_spend_holds',
            {'day': day, 'base': ledger.base, 'excess': ledger.excess},
            where: 'fish=? AND turn=? AND confirmed=0',
            whereArgs: [fish, id],
          );
        }
        if (pending.isEmpty) {
          await txn.insert('island_spend_holds', {
            'fish': fish,
            'turn': id,
            'day': day,
            'base': ledger.base,
            'excess': ledger.excess,
            'micros': reserveCents * 10000,
          });
        }
      }
      await txn.insert('island_turns', {
        'fish': fish,
        'turn': id,
        'answer': jsonEncode(answer),
        'expires': expires,
        if (spriteBinding != null) 'sent': 1,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      if (spriteBinding != null) {
        await txn.update(
          'island_sprite_orders',
          {'phase': 'sending', 'touched': now.millisecondsSinceEpoch},
          where: 'fish=? AND ref=?',
          whereArgs: [fish, id],
        );
      }
      return true;
    });
  }

  Future<void> spriteResult(
    String fish,
    String ref,
    String phase,
    String result, {
    String receipt = '',
    int? chargedMicros,
  }) async => (await db).transaction((txn) async {
    final n = await txn.update(
      'island_sprite_orders',
      {
        'phase': phase,
        'result': result,
        if (receipt.isNotEmpty) 'receipt': receipt,
      },
      where: "fish=? AND ref=? AND phase IN ('sending','unknown')",
      whereArgs: [fish, ref],
    );
    if (n == 1 && chargedMicros != null && phase != 'unknown') {
      await txn.update(
        'island_spend_holds',
        {'confirmed': 1, 'micros': chargedMicros},
        where: 'fish=? AND turn=? AND confirmed=0',
        whereArgs: [fish, ref],
      );
    }
  });

  static Future<void> spriteReceipt(
    DatabaseExecutor db,
    String fish,
    Map r,
  ) async {
    if (r['action'] != 'isle:sprite_set' ||
        r['_staleRead'] == true ||
        (r['fish_id'] != null && r['fish_id'] != fish) ||
        (r['currency'] != null &&
            !const {'CNY', '元', '人民币'}.contains(r['currency'])) ||
        r['unit'] == '鲸币') {
      return;
    }
    final ref = r['ref'], rid = r['receipt_id'];
    if (ref is! String && rid == null) return;
    final rows = await db.rawQuery(
      "SELECT ref,receipt FROM island_sprite_orders WHERE fish=? AND (ref=? OR (receipt<>'' AND receipt=?)) AND phase IN ('sending','unknown','accepted')",
      [fish, ref is String ? ref : '', rid?.toString() ?? ''],
    );
    if (rows.length != 1) return;
    // Either identifier can find the order, but contradictory evidence
    // cannot settle or release funds.
    final previous = rows.single['receipt'];
    if (ref != null && ref != rows.single['ref'] ||
        rid != null &&
            (islandText(rid, 128).isEmpty ||
                islandText(rid, 128) != rid.toString() ||
                previous != '' && previous != rid.toString())) {
      return;
    }
    final ok = r['ok'], amount = islandMicros(r['spent_yuan']);
    final accepted = ok == true && r['state'] == 'done';
    final failed =
        ok == false &&
        amount == 0 &&
        {'failed', 'declined', 'refused', 'cancelled'}.contains(r['state']);
    if (!accepted && !failed) return;
    final id = rows.single['ref'];
    await db.update(
      'island_sprite_orders',
      {
        'phase': accepted ? 'accepted' : 'refused',
        'result': islandText(r['reason'], 300),
        if (rid != null && previous == '') 'receipt': rid.toString(),
      },
      where: 'fish=? AND ref=?',
      whereArgs: [fish, id],
    );
    if (amount != null) {
      await db.update(
        'island_spend_holds',
        {'confirmed': 1, 'micros': amount},
        where: 'fish=? AND turn=? AND confirmed=0',
        whereArgs: [fish, id],
      );
    }
  }

  Future<void> settleHold(String fish, String turn, Map receipt) async =>
      settleReceipt(await db, fish, turn, receipt);

  static Future<void> settleReceipt(
    DatabaseExecutor db,
    String fish,
    String turn,
    Map receipt,
  ) async {
    final payer = receipt['paid_by'];
    if (receipt['_staleRead'] == true ||
        receipt['unit'] == '鲸币' ||
        (receipt['currency'] != null &&
            !const {'CNY', '元', '人民币'}.contains(receipt['currency'])) ||
        (receipt['fish_id'] != null && receipt['fish_id'] != fish) ||
        (payer != null && (payer is! Map || payer['fish_id'] != fish)) ||
        (receipt['turn_id'] != null && receipt['turn_id'] != turn) ||
        (receipt['do'] != null && receipt['do'] != 'gift') ||
        !{'gift', 'social', 'social:gift'}.contains(receipt['action'])) {
      return;
    }
    // A gift is keyed by the submitted turn, not an arbitrary ref, amount,
    // recipient or day. A media / sprite hold must never match this path.
    final paid = receipt['state'] == 'paid' && receipt['ok'] == true;
    final amount = islandMicros(
      receipt['spent_yuan'] ?? (paid ? receipt['price_yuan'] : null),
    );
    if (amount == null) return;
    if (paid &&
        receipt['price_yuan'] != null &&
        islandMicros(receipt['price_yuan']) != amount) {
      return;
    }
    final done =
        (paid || receipt['state'] == 'done' && receipt['ok'] == true) &&
        amount > 0;
    final refunded =
        receipt['state'] == 'refunded' && receipt['ok'] == true && amount == 0;
    final released =
        receipt['ok'] == false &&
        amount == 0 &&
        const {
          null,
          'refused',
          'failed',
          'declined',
          'cancelled',
          'rejected',
        }.contains(receipt['state']);
    if (done || released || refunded) {
      await db.update(
        'island_spend_holds',
        {'confirmed': 1, 'micros': amount},
        where:
            'fish=? AND turn=? AND confirmed=0 '
            'AND EXISTS (SELECT 1 FROM island_turns WHERE fish=? AND turn=?) '
            'AND NOT EXISTS (SELECT 1 FROM island_sprite_orders WHERE fish=? AND ref=?) '
            'AND NOT EXISTS (SELECT 1 FROM island_media_requests WHERE fish=? AND ref=?)',
        whereArgs: [fish, turn, fish, turn, fish, turn, fish, turn],
      );
    }
  }

  Future<void> markClosed(String fish, String id) async {
    await (await db).transaction((txn) async {
      await IslandCoinLedger.cancelReserved(txn, fish, turn: id);
      await txn.update(
        'island_turns',
        {'done': 2},
        where: 'fish=? AND turn=?',
        whereArgs: [fish, id],
      );
    });
  }

  Future<void> markAnswered(
    String fish,
    String turn,
    String activity,
    DateTime now,
  ) async {
    await (await db).transaction((txn) async {
      await txn.update(
        'island_turns',
        {'done': 1},
        where: 'fish=? AND turn=?',
        whereArgs: [fish, turn],
      );
      await txn.insert('receipts', {
        'fish': fish,
        'rid': 'local-turn:$turn',
        'label': '已交回合',
        'action': activity,
        'at': now.millisecondsSinceEpoch,
        'detail': '岛服已收到选择，实际到达或消费以岛服回执为准。',
        'spent': '',
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    });
  }

  static Future<void> _createOrders(Database db) => db.execute(
    'CREATE TABLE media_orders(fish TEXT NOT NULL, oid TEXT NOT NULL, category TEXT NOT NULL, '
    'week TEXT, state TEXT NOT NULL, PRIMARY KEY(fish,oid))',
  );

  static Future<void> mergeMediaOrders(
    Transaction txn,
    String fish,
    Map album,
  ) => settleIslandMedia(txn, fish, album);

  Future<void> save(
    String id,
    Map<String, dynamic> status,
    DateTime now, {
    Iterable<Map<String, Object?>> receipts = const [],
    Map? album,
    bool resetSwitch = false,
  }) async {
    await (await db).transaction((txn) async {
      await txn.insert('fish', {
        'id': id,
        'status': '{}',
        'synced': 0,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await txn.update(
        'fish',
        {
          'status': jsonEncode(status),
          'synced': now.millisecondsSinceEpoch,
          if (resetSwitch) 'enabled': 0,
          if (resetSwitch) 'autonomous': 0,
        },
        where: 'id=?',
        whereArgs: [id],
      );
      if (resetSwitch) {
        await txn.rawUpdate(
          'UPDATE island_stories SET memory=-1 WHERE fish=? AND memory=0',
          [id],
        );
        await txn.rawUpdate('UPDATE fish SET epoch=epoch+1 WHERE id=?', [id]);
        await _cancelPending(txn, id);
        await _suppressPendingShares(txn, id);
      }
      await IslandCoinLedger.sync(txn, id, now, status);
      if (album != null) await mergeMediaOrders(txn, id, album);
      for (final receipt in receipts) {
        final known = await txn.query(
          'receipts',
          columns: ['label'],
          where: 'fish=? AND rid=?',
          whereArgs: [id, receipt['rid']],
        );
        if (known.isNotEmpty &&
            (known.first['label'] == '已退款' ||
                {'已完成', '没办成', '已取消'}.contains(known.first['label']) &&
                    !{'已完成', '没办成', '已取消', '已退款'}.contains(receipt['label']))) {
          continue;
        }
        await txn.insert('receipts', {
          'fish': id,
          ...receipt,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  Future<Map<String, dynamic>> profile(
    String id, {
    DateTime? at,
    bool withBudget = true,
  }) async {
    final rows = await (await db).query(
      'fish',
      where: 'id=?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) throw const IslandError('本机没有这条鱼的资料，请重新验证接入码。');
    final row = rows.first;
    return {
      ...jsonDecode(row['status'] as String) as Map<String, dynamic>,
      if (withBudget)
        ...await IslandCoinLedger.summary(await db, id, at ?? DateTime.now()),
      'synced': row['synced'],
      'enabled': row['enabled'] == 1,
      'autonomous': row['autonomous'] == 1,
      'fixedHigh': row['fixed_high'] == 1,
      'epoch': row['epoch'],
      'cents': row['cents'],
      'quotas': {
        ...islandQuotas,
        ...jsonDecode(row['quotas'] as String) as Map<String, dynamic>,
      },
    };
  }

  Future<List<Map<String, Object?>>> orderCounts(
    String id,
    DateTime now,
  ) async {
    return (await db).rawQuery(
      'SELECT category, state, week, count(*) AS n FROM media_orders '
      "WHERE fish=? AND (week=? OR state=? OR week IS NULL) AND state NOT IN ('refunded','refused') GROUP BY category,state,week",
      [id, islandWeek(now), 'making'],
    );
  }

  Future<void> setEnabled(String id, bool enabled) async {
    await (await db).transaction((txn) async {
      await txn.rawUpdate(
        'UPDATE fish SET enabled=?, autonomous=CASE WHEN ?=0 THEN 0 ELSE autonomous END, epoch=epoch+1 WHERE id=?',
        [enabled ? 1 : 0, enabled ? 1 : 0, id],
      );
      if (!enabled) {
        await _cancelPending(txn, id);
        await _suppressPendingShares(txn, id);
      }
    });
  }

  Future<void> configure(
    String id,
    int cents,
    Map<String, int> limits, {
    String? binding,
  }) async {
    if (cents < 0 ||
        cents > 999999999 ||
        islandQuotas.keys.any(
          (k) => !limits.containsKey(k) || limits[k]! < 0 || limits[k]! > 9999,
        )) {
      throw const IslandError('请核对金额和每周次数。');
    }
    await (await db).transaction((txn) async {
      final before = (await txn.query(
        'fish',
        columns: ['cents', 'quotas'],
        where: 'id=?',
        whereArgs: [id],
      )).single;
      final old = {
        ...islandQuotas,
        ...jsonDecode(before['quotas'] as String) as Map,
      };
      if (before['cents'] == cents &&
          islandQuotas.keys.every((k) => old[k] == limits[k]))
        return;
      await IslandCoinLedger.cancelReserved(txn, id);
      await expireMediaReservations(txn, id, null);
      // Only this transition may advance existing owner reports. A restore,
      // disable or rebind breaks the epoch chain and cannot revive a report.
      if (binding != null && binding.isNotEmpty) {
        await txn.rawUpdate(
          '''
          UPDATE island_media_reports SET epoch=epoch+1
          WHERE fish=? AND binding=? AND report='pending'
          AND epoch=(SELECT epoch FROM fish WHERE id=? AND enabled=1)
          AND EXISTS (SELECT 1 FROM island_media_requests m
            WHERE m.fish=island_media_reports.fish AND m.ref=island_media_reports.ref
            AND m.phase IN ('sending','unknown','making','done','refunded','refused'))
        ''',
          [id, binding, id],
        );
      }
      // Invalidate in-flight priced decisions, but preserve outstanding
      // free requests. Revalidate the new limits when their turns arrive.
      for (final table in [
        'island_sessions',
        'island_errands',
        'island_wishes',
      ]) {
        await txn.rawUpdate(
          'UPDATE $table SET epoch=epoch+1 WHERE fish=? AND epoch=(SELECT epoch FROM fish WHERE id=?)',
          [id, id],
        );
      }
      await txn.rawDelete(
        'DELETE FROM island_spend_holds WHERE fish=? AND confirmed=0 AND turn IN (SELECT turn FROM island_turns WHERE fish=? AND sent IN (0,2))',
        [id, id],
      );
      await txn.rawUpdate(
        'UPDATE island_turns SET done=2 WHERE fish=? AND done=0 AND sent IN (0,2)',
        [id],
      );
      await txn.rawUpdate(
        'UPDATE fish SET cents=?,quotas=?,epoch=epoch+1 WHERE id=?',
        [
          cents,
          jsonEncode({for (final key in islandQuotas.keys) key: limits[key]}),
          id,
        ],
      );
    });
  }

  Future<List<Map<String, Object?>>> day(
    String id,
    DateTime now,
    int daysAgo, {
    bool confirmedOnly = false,
    int? limit,
  }) async {
    final start = islandActivityDay(
      now,
    ).subtract(Duration(days: daysAgo, hours: 2));
    return (await db).query(
      'receipts',
      where: confirmedOnly
          ? "fish=? AND at>=? AND at<? AND label='已完成' AND detail<>''"
          : 'fish=? AND at>=? AND at<?',
      limit: limit,
      whereArgs: [
        id,
        start.millisecondsSinceEpoch,
        start.add(const Duration(days: 1)).millisecondsSinceEpoch,
      ],
      orderBy: 'at DESC, rid DESC',
    );
  }
}
