import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'island_client.dart';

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
      version: 2,
      onCreate: (db, _) => create(db),
      onUpgrade: (db, old, _) async {
        if (old < 2) await _createOrders(db);
      },
    );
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
  }

  static Future<void> _createOrders(Database db) => db.execute(
    'CREATE TABLE media_orders(fish TEXT NOT NULL, oid TEXT NOT NULL, category TEXT NOT NULL, '
    'week TEXT, state TEXT NOT NULL, PRIMARY KEY(fish,oid))',
  );

  // Album pages can contain multiple images from one order, and gifts from another fish.
  static Future<void> _mergeOrders(
    Transaction txn,
    String fish,
    Map album,
  ) async {
    for (final section in ['making', 'items', 'given_back']) {
      final list = album[section];
      if (list is! List) continue;
      for (final row in list.whereType<Map>()) {
        final id = row['order_id'];
        if (id is! String || !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(id))
          continue;
        final payer = row['paid_by'];
        if (payer is Map && payer['fish_id'] != fish) continue;
        final old = await txn.query(
          'media_orders',
          where: 'fish=? AND oid=?',
          whereArgs: [fish, id],
          limit: 1,
        );
        if (old.isEmpty && (payer is! Map || payer['fish_id'] != fish))
          continue;
        final previous = old.isEmpty ? null : old.first;
        final what = islandText(row['what']);
        final category = switch (row['kind']) {
          'paint' => 'paint',
          'song' => 'song',
          'photo' when what.contains('艺术照') => 'art',
          'photo' when what.contains('普通照') => 'photo',
          _ => previous?['category'] ?? 'unknown',
        };
        final stamp = islandEpoch(row['created']);
        final week =
            previous?['week'] ??
            (stamp == null
                ? null
                : islandWeek(
                    DateTime.fromMillisecondsSinceEpoch(stamp, isUtc: true),
                  ));
        final state = row['state'];
        if (!['making', 'done', 'refunded'].contains(state)) continue;
        if (previous?['state'] == 'done' && state != 'done' ||
            previous?['state'] == 'refunded' && state == 'making')
          continue;
        await txn.insert('media_orders', {
          'fish': fish,
          'oid': id,
          'category': category,
          'week': week,
          'state': state,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    }
  }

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
        },
        where: 'id=?',
        whereArgs: [id],
      );
      if (album != null) await _mergeOrders(txn, id, album);
      for (final receipt in receipts) {
        await txn.insert('receipts', {
          'fish': id,
          ...receipt,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  Future<Map<String, dynamic>> profile(String id) async {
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
      'synced': row['synced'],
      'enabled': row['enabled'] == 1,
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
      'WHERE fish=? AND (week=? OR state=? OR week IS NULL) AND state!=? GROUP BY category,state,week',
      [id, islandWeek(now), 'making', 'refunded'],
    );
  }

  Future<void> setEnabled(String id, bool enabled) async {
    await (await db).update(
      'fish',
      {'enabled': enabled ? 1 : 0},
      where: 'id=?',
      whereArgs: [id],
    );
  }

  Future<void> configure(String id, int cents, Map<String, int> limits) async {
    if (cents < 0 ||
        cents > 999999999 ||
        islandQuotas.keys.any(
          (k) => !limits.containsKey(k) || limits[k]! < 0 || limits[k]! > 9999,
        )) {
      throw const IslandError('请核对金额和每周次数。');
    }
    await (await db).update(
      'fish',
      {
        'cents': cents,
        'quotas': jsonEncode({
          for (final key in islandQuotas.keys) key: limits[key],
        }),
      },
      where: 'id=?',
      whereArgs: [id],
    );
  }

  Future<List<Map<String, Object?>>> day(
    String id,
    DateTime now,
    int daysAgo,
  ) async {
    final start = islandActivityDay(
      now,
    ).subtract(Duration(days: daysAgo, hours: 2));
    return (await db).query(
      'receipts',
      where: 'fish=? AND at>=? AND at<?',
      whereArgs: [
        id,
        start.millisecondsSinceEpoch,
        start.add(const Duration(days: 1)).millisecondsSinceEpoch,
      ],
      orderBy: 'at DESC, rid DESC',
    );
  }
}
