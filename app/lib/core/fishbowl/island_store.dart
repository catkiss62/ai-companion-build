import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'island_client.dart';
import 'island_coin_ledger.dart';
import 'island_service.dart'
    show
        createIslandSessions,
        prepareIslandSessions,
        createIslandWishes,
        createIslandErrands,
        upgradeIslandErrandSources,
        createIslandRestoreFallbacks,
        createIslandSocial,
        createIslandMedia,
        createIslandAlbum,
        createIslandCommissions,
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
      // Additive, idempotent tables. Preserve the +578 database and keep
      // an older client able to open it during the transition.
      onOpen: prepareDsh,
    );
  }

  /// Opening a +578 database must not leave an obsolete, unsubmitted
  /// draft holding the last media slot (and thereby prevent any new claim).
  /// Sent and indeterminate rows still belong to their original receipts.
  static Future<void> prepareDsh(Database db) => db.transaction((txn) async {
    await IslandCoinLedger.createEffects(txn);
    await _createDshGeneration(txn);
    await _createStoryPhotos(txn);
    // Keep the old label for grouping and memory queries. Newer versions
    // display the precise stage supplied by the official receipt.
    final columns = await txn.rawQuery('PRAGMA table_info(receipts)');
    if (columns.isNotEmpty && !columns.any((row) => row['name'] == 'stage')) {
      await txn.execute('ALTER TABLE receipts ADD COLUMN stage TEXT');
    }
    final decisions = await txn.rawQuery('PRAGMA table_info(island_decisions)');
    if (decisions.isNotEmpty && !decisions.any((c) => c['name'] == 'travel')) {
      await txn.execute('ALTER TABLE island_decisions ADD COLUMN travel TEXT');
    }
    await prepareIslandSessions(txn);
    await createIslandCommissions(txn);
    final stale = await txn.rawQuery("""
      SELECT fish FROM island_media_requests WHERE phase='reserved' AND oid IS NULL
      UNION SELECT fish FROM island_coin_orders WHERE phase='reserved'
      UNION SELECT fish FROM island_turns WHERE done=0 AND sent IN (0,2)
    """);
    for (final row in stale) {
      final id = row['fish'] as String;
      await IslandCoinLedger.cancelReserved(txn, id);
      await expireMediaReservations(txn, id, null);
      await _retireUnsentTurns(txn, id);
    }
  });

  static Future<void> _retireUnsentTurns(Transaction txn, String id) async {
    await txn.rawDelete(
      'DELETE FROM island_spend_holds WHERE fish=? AND confirmed=0 AND turn IN (SELECT turn FROM island_turns WHERE fish=? AND sent IN (0,2))',
      [id, id],
    );
    await txn.rawUpdate(
      'UPDATE island_turns SET done=2 WHERE fish=? AND done=0 AND sent IN (0,2)',
      [id],
    );
  }

  // The DSH workspace survives changes to local preferences and quotas.
  static Future<void> _createDshGeneration(DatabaseExecutor db) async {
    // Local, bounded diagnostics only. No names, links or response payloads.
    await db.execute(
      'CREATE TABLE IF NOT EXISTS island_look_checks ('
      'fish TEXT NOT NULL, at INTEGER NOT NULL, topic TEXT NOT NULL,'
      'outcome TEXT NOT NULL, pictures INTEGER NOT NULL, valid INTEGER NOT NULL,'
      'caption INTEGER NOT NULL, downloaded INTEGER NOT NULL, attempted INTEGER NOT NULL)',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS island_daily_counts ('
      'fish TEXT NOT NULL,metric TEXT NOT NULL,day TEXT NOT NULL,n INTEGER NOT NULL,'
      'PRIMARY KEY(fish,metric))',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS island_dsh_generation ('
      'fish TEXT PRIMARY KEY, generation TEXT NOT NULL)',
    );
    // A one-time pointer, not a second copy of the rules. NULL is the
    // original directory before the very first switch rotation.
    await db.execute(
      'CREATE TABLE IF NOT EXISTS island_dsh_rule_handoff ('
      'fish TEXT PRIMARY KEY, source TEXT)',
    );
  }

  static Future<void> _rotateDshGeneration(
    Transaction txn,
    String fish, {
    required bool autonomousOnly,
  }) async {
    // Multiple switches may happen before Node starts again. Keep the
    // last live workspace until the successor has booted successfully.
    await txn.rawInsert(
      'INSERT OR IGNORE INTO island_dsh_rule_handoff(fish,source) '
      'SELECT f.id,g.generation FROM fish f '
      'LEFT JOIN island_dsh_generation g ON g.fish=f.id '
      'WHERE f.id=? AND f.enabled=1 AND (?=0 OR f.autonomous=1)',
      [fish, autonomousOnly ? 1 : 0],
    );
    await txn.rawInsert(
      'INSERT OR REPLACE INTO island_dsh_generation(fish,generation) '
      'SELECT id, lower(hex(randomblob(16))) FROM fish '
      'WHERE id=? AND enabled=1 AND (?=0 OR autonomous=1)',
      [fish, autonomousOnly ? 1 : 0],
    );
  }

  // Keep photo matching local. A parent is recorded only when the attached
  // image was delivered. Later album repair cannot change historical counts.
  static Future<void> _createStoryPhotos(DatabaseExecutor db) async {
    await db.execute("""
      CREATE TABLE IF NOT EXISTS island_story_photos(
        fish TEXT NOT NULL, rid TEXT NOT NULL, at INTEGER NOT NULL,
        visit TEXT NOT NULL, oid TEXT NOT NULL, peer TEXT NOT NULL, joint INTEGER NOT NULL,
        scope TEXT NOT NULL DEFAULT '', parent TEXT NOT NULL DEFAULT '',
        PRIMARY KEY(fish,rid))
    """);
    await db.execute(
      'CREATE INDEX IF NOT EXISTS island_photo_time '
      'ON island_story_photos(fish,at)',
    );
  }

  static Future<void> upgrade(Database db, int old, int next) async {
    await _createDshGeneration(db);
    await _createStoryPhotos(db);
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
    if (old < 10 && next >= 10) {
      // A new errands table (created just above for pre-v8 databases)
      // already includes source_stamp and the phone limits table.
      if (old >= 8) await upgradeIslandErrandSources(db);
      await _createV10(db);
    }
    if (old < 11 && next >= 11) await createIslandAlbumRecovery(db);
    if (next >= 13) await createIslandCommissions(db);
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
    await _createDshGeneration(db);
    await _createStoryPhotos(db);
    await db.execute(
      'CREATE TABLE fish (id TEXT PRIMARY KEY, status TEXT NOT NULL, synced INTEGER NOT NULL, '
      'enabled INTEGER NOT NULL DEFAULT 0, cents INTEGER NOT NULL DEFAULT 100, quotas TEXT NOT NULL DEFAULT "{}")',
    );
    await db.execute(
      'CREATE TABLE receipts (fish TEXT NOT NULL, rid TEXT NOT NULL, at INTEGER NOT NULL, '
      'label TEXT NOT NULL, stage TEXT, action TEXT NOT NULL, detail TEXT NOT NULL, spent TEXT NOT NULL, PRIMARY KEY(fish,rid))',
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
      'jy_check TEXT, travel TEXT, PRIMARY KEY(fish,key))',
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
        await txn.rawDelete(
          'DELETE FROM island_dsh_rule_handoff WHERE fish=?',
          [fish],
        );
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
    String? travel,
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
        'jy_check': ?jingyuCheck,
        'travel': ?travel,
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
    columns: ['at', 'title', 'state', 'detail', 'jy_check', 'travel'],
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

  static Future<void> _createStream(Database db) async {
    await db.execute(
      "CREATE TABLE island_stream(fish TEXT PRIMARY KEY,cursor TEXT NOT NULL DEFAULT '',owner TEXT NOT NULL DEFAULT '',until_ms INTEGER NOT NULL DEFAULT 0,synced INTEGER NOT NULL DEFAULT 0)",
    );
    await db.execute(
      "CREATE TABLE island_stories(fish TEXT NOT NULL,rid TEXT NOT NULL,at INTEGER NOT NULL,kind TEXT NOT NULL,detail TEXT NOT NULL,memory INTEGER NOT NULL DEFAULT 0,shared INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(fish,rid))",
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

  Future<int> heldMicros(String fish) async =>
      (await heldBySource(fish)).values.fold<int>(0, (n, held) => n + held);

  /// Direct generation orders use the same ledger as every DSH charge.
  /// Project their ticket holds only for the review UI. No secondary debit,
  /// duplicate hold, or attempt to price a photo inside a larger outing.
  static const dshPendingMediaSql = '''
    SELECT m.ref AS turn, o.day, COALESCE(o.yuan,0) AS micros,
      m.category,m.oid,NULL AS receipt,m.phase
    FROM island_coin_orders o
    JOIN island_dsh_ids i ON i.fish=o.fish AND i.request=o.turn AND i.scope='media'
    JOIN island_media_requests m ON m.fish=i.fish AND m.ref=i.value
    WHERE o.fish=? AND o.phase='sent'
      AND m.phase IN ('unknown','sending','making','done')
      AND EXISTS(SELECT 1 FROM island_dsh_ids s WHERE s.fish=o.fish
        AND s.scope='standalone' AND s.request=o.turn)
  ''';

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
      UNION ALL SELECT 'media', micros FROM ($dshPendingMediaSql) WHERE micros>0
      ''',
      [fish, fish],
    );
    final totals = <String, int>{};
    for (final row in rows) {
      final key = row['source'] as String;
      totals[key] = (totals[key] ?? 0) + (row['amount'] as int);
    }
    return totals;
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

  static Future<void> _cancelPending(
    Transaction txn,
    String id, {
    bool keepClosedErrands = false,
  }) async {
    await IslandCoinLedger.cancelReserved(txn, id);
    await expireMediaReservations(txn, id, null);
    await txn.rawUpdate(
      "UPDATE island_sessions SET state='ended', reason='已停止',heartbeat=0,aim='',destination='' WHERE fish=? AND state!='ended'",
      [id],
    );
    await txn.rawUpdate(
      "UPDATE island_errands SET phase='cancelled',task='',report='' "
      "WHERE fish=? AND (phase='open' OR (?=0 AND report='pending'))",
      [id, keepClosedErrands ? 1 : 0],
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

  /// Returns the number of waiting owner messages cancelled by switching off.
  Future<int> autonomy(String id, bool on, {String? binding}) async {
    return (await db).transaction((txn) async {
      if (!on) await _rotateDshGeneration(txn, id, autonomousOnly: true);
      // Stop old workers, but keep owner receipts and their consumption state.
      // This handoff is exclusive to autonomy, never restore, rebind or sync off.
      final scope =
          'fish=? AND epoch=(SELECT epoch FROM fish WHERE id=? AND enabled=1)'
          '${binding == null ? '' : ' AND binding=?'}';
      final args = [id, id, if (binding != null) binding];
      await txn.rawUpdate(
        'UPDATE island_media_reports SET epoch=epoch+1 WHERE $scope',
        args,
      );
      var cancelled = 0;
      if (!on) {
        cancelled = await txn.rawUpdate(
          "UPDATE island_errands SET phase='cancelled',task='',report='' "
          "WHERE $scope AND phase='open' AND ref IN (SELECT ref FROM "
          "island_errand_people WHERE kind='dsh_phone' AND stage='waiting')",
          args,
        );
      }
      // Closed and cancelled rows remain queryable, never become dispatchable.
      // An owner task queued in sync-only mode can continue when enabled.
      await txn.rawUpdate(
        'UPDATE island_errands SET epoch=epoch+1 WHERE $scope '
        "AND ref IN (SELECT ref FROM island_errand_people WHERE kind='dsh_phone')",
        args,
      );
      await txn.rawUpdate(
        'UPDATE fish SET autonomous=?, epoch=epoch+1 WHERE id=? AND enabled=1',
        [on ? 1 : 0, id],
      );
      if (!on) await _cancelPending(txn, id, keepClosedErrands: true);
      return cancelled;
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
        await txn.rawDelete(
          'DELETE FROM island_dsh_rule_handoff WHERE fish=?',
          [id],
        );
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
          columns: ['label', 'stage', 'action'],
          where: 'fish=? AND rid=?',
          whereArgs: [id, receipt['rid']],
        );
        if (known.isNotEmpty &&
            (known.first['label'] == '已退款' ||
                {'已完成', '没办成', '已取消'}.contains(known.first['label']) &&
                    !{'已完成', '没办成', '已取消', '已退款'}.contains(receipt['label']))) {
          continue;
        }
        final incoming = {'fish': id, ...receipt};
        IslandTravel.retainHistory(known.firstOrNull, incoming);
        await txn.insert('receipts', incoming,
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  /// Count initiated requests in their own week. The album also contains
  /// gifts and outing photos. A self-paid album row alone does not prove
  /// this fish placed a separate generation order.
  static Future<Map<String, int>> mediaLeft(
    DatabaseExecutor db,
    String fish,
    DateTime now,
    String quotas, {
    Map<String, int>? used,
    Map<String, int>? photoPlan,
  }) async {
    final left = {
      ...islandQuotas,
      ...Map<String, int>.from(jsonDecode(quotas) as Map),
    };
    // v6-v8 rows have no lease column. Read only this fish's active week
    // and release a slot only on positive evidence of an expired, unsent hold.
    final requests = await db.query(
      'island_media_requests',
      where: 'fish=? AND week=? '
          "AND phase IN ('reserved','sending','unknown','making','done')",
      whereArgs: [fish, islandWeek(now)],
    );
    const offset = Duration(hours: 8);
    late final local = now.toUtc().add(offset);
    late final midnight = DateTime.utc(local.year, local.month, local.day)
        .subtract(offset)
        .millisecondsSinceEpoch;
    if (photoPlan != null) {
      photoPlan['daysLeft'] = DateTime.sunday - local.weekday + 1;
    }
    for (final row in requests) {
      final until = row['reserved_until'];
      if (row['phase'] == 'reserved' &&
          row['oid'] == null &&
          until is int &&
          until <= now.millisecondsSinceEpoch) {
        continue;
      }
      final kind = row['category'];
      if (kind is! String || !islandQuotas.containsKey(kind)) continue;
      if (used != null) used[kind] = (used[kind] ?? 0) + 1;
      if (left[kind]! > 0) left[kind] = left[kind]! - 1;

      // A reservation occupies a slot but is not a dispatched order. For
      // sent requests dshReserve stores the order time plus one minute, as
      // in album recovery. Never date an old order by its delivery or photos.
      if (photoPlan == null || kind != 'photo' || row['phase'] == 'reserved') {
        continue;
      }
      final at = until is int ? until - 60000 : null;
      if (at == null || at <= 0 || at > now.millisecondsSinceEpoch) {
        photoPlan['undated'] = (photoPlan['undated'] ?? 0) + 1;
      } else if (at >= midnight) {
        final stage = switch (row['phase']) {
          'done' => 'done',
          'making' => 'making',
          _ => 'pending',
        };
        photoPlan[stage] = (photoPlan[stage] ?? 0) + 1;
      }
    }
    return left;
  }

  /// Only the four local weekly counters. A limit can be reduced below
  /// current usage, so deriving usage from remaining slots would be lossy.
  static Map<String, Map<String, int>> mediaDiagnostics(Map profile) {
    final limits = profile['quotas'];
    final used = profile['mediaUsed'];
    final left = profile['mediaLeft'];
    final out = <String, Map<String, int>>{};
    if (limits is! Map || used is! Map || left is! Map) return out;
    for (final key in islandQuotas.keys) {
      final cap = limits[key], count = used[key], free = left[key];
      if (cap is int && count is int && free is int) {
        out[key] = {'limit': cap, 'used': count, 'left': free};
      }
    }
    return out;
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
    final now = at ?? DateTime.now();
    final used = {for (final key in islandQuotas.keys) key: 0};
    final photoPlan = {'done': 0};
    return {
      ...jsonDecode(row['status'] as String) as Map<String, dynamic>,
      if (withBudget) ...{
        ...await IslandCoinLedger.summary(await db, id, now),
        'mediaLeft': await mediaLeft(
          await db,
          id,
          now,
          row['quotas'] as String,
          used: used,
          photoPlan: photoPlan,
        ),
        'mediaUsed': used,
        'photoPlan': photoPlan,
      },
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
      if (!enabled) await _rotateDshGeneration(txn, id, autonomousOnly: false);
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
          islandQuotas.keys.every((k) => old[k] == limits[k])) {
        return;
      }
      // A reference change is not a new binding. Keep ongoing actions,
      // wishes and receipts alive. Standalone media slots are checked in
      // the dispatch transaction against the latest weekly setting.
      await txn.rawUpdate('UPDATE fish SET cents=?,quotas=? WHERE id=?', [
        cents,
        jsonEncode({for (final key in islandQuotas.keys) key: limits[key]}),
        id,
      ]);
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
