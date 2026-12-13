import 'package:sqflite/sqflite.dart';

import 'island_client.dart';

/// Local purchasing power. The service's ticket bill is a different limit:
/// converting tickets into coins is not another purchase. Never infer our
/// spending from changes to a wallet shared by several fish.
class IslandCoinLedger {
  IslandCoinLedger._();

  static const _unit = 1000000;
  static const _waitMs = 120000;
  static final _scale = BigInt.from(_unit);

  static String _day(DateTime t) => t
      .toUtc()
      .add(const Duration(hours: 8))
      .toIso8601String()
      .substring(0, 10);

  static String _amount(BigInt value) {
    final tail = (value % _scale)
        .toString()
        .padLeft(6, '0')
        .replaceFirst(RegExp(r'0+$'), '');
    return (value ~/ _scale).toString() + (tail.isEmpty ? '' : '.$tail');
  }

  static Future<T> _atomic<T>(
    DatabaseExecutor db,
    Future<T> Function(DatabaseExecutor txn) run,
  ) => db is Database ? db.transaction((txn) => run(txn)) : run(db);

  static Future<void> create(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS island_coin_days(
        fish TEXT NOT NULL, day TEXT NOT NULL, rate INTEGER, statement INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY(fish,day))
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS island_coin_orders(
        fish TEXT NOT NULL, turn TEXT NOT NULL, epoch INTEGER NOT NULL,
        day TEXT NOT NULL, expires INTEGER NOT NULL, checked INTEGER NOT NULL,
        kind TEXT NOT NULL, coins INTEGER, yuan INTEGER,
        phase TEXT NOT NULL, sent_at INTEGER, receipt TEXT,
        paid_day TEXT, paid_coins INTEGER, paid_yuan INTEGER,
        PRIMARY KEY(fish,turn), UNIQUE(fish,receipt))
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS island_coin_requests_day ON island_coin_orders(fish,day)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS island_coin_paid_day ON island_coin_orders(fish,paid_day)',
    );
    // Only store typed amounts, references and non-reversible line hashes.
    // The service sends rolling pages, not a complete daily total.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS island_coin_entries(
        fish TEXT NOT NULL, day TEXT NOT NULL, entry TEXT NOT NULL,
        kind TEXT NOT NULL, turn TEXT, receipt TEXT, stamp INTEGER NOT NULL, coins INTEGER NOT NULL,
        yuan INTEGER NOT NULL, PRIMARY KEY(fish,entry))
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS island_coin_entries_day '
      'ON island_coin_entries(fish,day)',
    );
  }

  static bool _valid(String fish, Map source) =>
      source['_staleRead'] != true &&
      source['stale'] != true &&
      (source['fish_id'] == null || source['fish_id'] == fish);

  static Future<void> sync(
    DatabaseExecutor db,
    String fish,
    DateTime now,
    Map wallet,
  ) => _atomic(db, (txn) async {
    if (!_valid(fish, wallet) ||
        wallet['ok'] == false ||
        wallet['id'] != null && wallet['id'] != fish) {
      return;
    }
    final day = _day(now);
    final rate = islandMicros(wallet['coinRate']);
    // A cached balance and a fresh quote can be returned independently.
    final observedAt = wallet['coinRateAt'];
    final fresh =
        observedAt is int &&
        observedAt > 0 &&
        observedAt <= now.millisecondsSinceEpoch + 60000 &&
        _day(DateTime.fromMillisecondsSinceEpoch(observedAt, isUtc: true)) ==
            day;
    final validRate =
        rate != null &&
        rate > 0 &&
        (fresh || observedAt == null && wallet['coinWalletStale'] != true);
    if (validRate ||
        wallet['coinWalletStale'] != true &&
            islandMicros(wallet['coinBalance']) != null) {
      await _activate(txn, fish, day);
      if (validRate) {
        // A later quote may differ. Do not revalue that day's budget.
        await txn.rawUpdate(
          'UPDATE island_coin_days SET rate=? WHERE fish=? AND day=? AND rate IS NULL',
          [rate, fish, day],
        );
      }
    }
    final history = wallet['coinHistory'];
    if (wallet['coinHistoryStale'] != true && history is List) {
      final keys = wallet['coinStatementKeys'];
      final counts = <String, int>{};
      for (var i = 0; i < history.length; i++) {
        final item = history[i];
        if (item is! Map || !_valid(fish, item)) continue;
        final at = item['at'];
        if (at is int && at > now.millisecondsSinceEpoch + 60000) continue;
        final key = keys is List && i < keys.length ? keys[i] : null;
        final hash = key is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(key)
            ? key
            : '';
        final tagged = wallet['coinStatementFish'];
        if (tagged != null && tagged != fish) continue;
        await _observe(
          txn,
          fish,
          now,
          item,
          statement: tagged == fish || item['fish_id'] == fish,
          lineHash: hash,
          counts: counts,
        );
      }
    }
  });

  static Future<void> _activate(
    DatabaseExecutor db,
    String fish,
    String day,
  ) async {
    await db.rawInsert(
      'INSERT OR IGNORE INTO island_coin_days(fish,day) VALUES (?,?)',
      [fish, day],
    );
  }

  static Future<bool> active(
    DatabaseExecutor db,
    String fish,
    DateTime now,
  ) async => (await db.rawQuery(
    'SELECT 1 FROM island_coin_days WHERE fish=? AND day=?',
    [fish, _day(now)],
  )).isNotEmpty;

  static Future<Map<String, dynamic>> summary(
    DatabaseExecutor db,
    String fish,
    DateTime now, {
    String? except,
  }) => _atomic(db, (txn) async {
    final day = _day(now);
    final profile = await txn.rawQuery(
      'SELECT f.cents,d.rate,d.statement FROM fish f LEFT JOIN island_coin_days d '
      'ON d.fish=f.id AND d.day=? WHERE f.id=?',
      [day, fish],
    );
    final fixed = profile.firstOrNull?['rate'] as int?;
    // An earlier confirmed quote can guide reservations while today's
    // endpoint is unavailable. Never pin this estimate as today's rate.
    final rate =
        fixed ??
        (await txn.rawQuery(
              'SELECT rate FROM island_coin_days WHERE fish=? AND day<? '
              'AND rate>0 ORDER BY day DESC LIMIT 1',
              [fish, day],
            )).firstOrNull?['rate']
            as int?;
    final limit = (profile.firstOrNull?['cents'] as int? ?? 0) * 10000;
    // Confirmed direct debits for this day plus open holds (including those
    // from previous days). Do not also add the website's aggregate spending.
    final rows = await txn.rawQuery(
      'SELECT COALESCE(SUM(micros),0) AS direct FROM island_spend_holds '
      'WHERE fish=? AND (day=? OR confirmed=0) '
      '${except == null ? '' : 'AND turn<>?'}',
      [fish, day, ?except],
    );
    var direct = BigInt.from(rows.single['direct'] as int);
    var held = BigInt.zero;
    final entries = await txn.rawQuery(
      'SELECT kind,turn,receipt,stamp,coins,yuan FROM island_coin_entries WHERE fish=? AND day=?',
      [fish, day],
    );
    final advances = {
      for (final e in entries)
        if (e['kind'] == 'advance') e['turn'],
    };
    final anonymousTopups = <int, int>{};
    final aliases = <String, String>{};
    final costs = <String, int>{};
    final reversed = <String>{};
    final purchases = _CoinCharges();
    final seats = _CoinCharges();
    final seatIds = <String>{};
    final sentAt = <String, int>{};
    final ticketRefunds = <String, BigInt>{};
    void add(Map<int, int> amounts, int price) {
      if (price > 0) amounts[price] = (amounts[price] ?? 0) + 1;
    }

    String? identify(Map row) {
      final t = row['turn'], r = row['receipt'];
      return (t != null ? aliases['t:$t'] : null) ??
          (r != null ? aliases['r:$r'] : null) ??
          (t != null
              ? 't:$t'
              : r != null
              ? 'r:$r'
              : null);
    }

    void name(Map row, String id) {
      if (row['turn'] != null) aliases['t:${row['turn']}'] = id;
      if (row['receipt'] != null) aliases['r:${row['receipt']}'] = id;
    }

    for (final row in entries) {
      if (row['kind'] == 'ticket_credit' && row['turn'] is String) {
        final key = row['turn'] as String;
        ticketRefunds[key] =
            (ticketRefunds[key] ?? BigInt.zero) +
            BigInt.from(row['yuan'] as int);
      }
      if (row['kind'] == 'bill' &&
          identify(row) == null &&
          (row['yuan'] as int) > 0) {
        add(anonymousTopups, row['yuan'] as int);
      }
    }
    var pending = 0, lateResults = 0;
    var unpriced = false;
    final ms = now.millisecondsSinceEpoch;
    final orders = await txn.rawQuery(
      'SELECT turn,receipt,kind,phase,expires,sent_at,coins,yuan,paid_coins,paid_yuan '
      'FROM island_coin_orders WHERE fish=? AND '
      "((paid_day=? AND phase IN ('done','refund')) OR (day=? AND phase IN ('reserved','sent'))) "
      '${except == null ? '' : 'AND turn<>?'}',
      [fish, day, day, ?except],
    );
    for (final order in orders) {
      if (order['phase'] == 'done' || order['phase'] == 'refund') {
        final key = identify(order)!;
        name(order, key);
        sentAt[key] = order['sent_at'] as int? ?? 0;
        if (order['kind'] == 'sign_up') seatIds.add(key);
        final refunded = order['phase'] == 'refund';
        final price = order['paid_coins'] as int?;
        if (price != null) costs[key] = price;
        if (refunded) {
          reversed.add(key);
          continue;
        }
        final yuan = order['paid_yuan'] as int? ?? 0;
        // A receipt may report only the ticket conversion and the statement
        // the whole price. Pair at most one anonymous conversion per advance.
        if (advances.contains(order['turn']) &&
            (anonymousTopups[yuan] ?? 0) > 0) {
          anonymousTopups[yuan] = anonymousTopups[yuan]! - 1;
        } else {
          final tickets =
              BigInt.from(yuan) - (ticketRefunds[order['turn']] ?? BigInt.zero);
          if (!tickets.isNegative) direct += tickets;
        }
        continue;
      }
      if (order['phase'] == 'reserved' && (order['expires'] as int) <= ms) {
        continue;
      }
      final coins = order['coins'] as int?;
      final yuan = order['yuan'] as int?;
      if (coins == null && yuan == null) {
        // Unknown cost: only serialize the immediate attempts. The durable
        // identity survives both this wait and midnight for late settlement.
        final sent = order['sent_at'] as int?;
        if (sent != null && ms >= sent + _waitMs) {
          lateResults++;
          continue;
        }
        unpriced = true;
      }
      pending++;
      if (order['phase'] == 'sent' && coins != null) {
        final group = order['kind'] == 'sign_up' ? seats : purchases;
        group.pending(coins, order['sent_at'] as int? ?? 0);
      }
      held += BigInt.from(coins ?? 0);
      direct += BigInt.from(yuan ?? 0);
    }
    // Local orders and named statements share stable references. Unlinked
    // statement rows can overlap local charges. Count the larger multiplicity
    // of each price without using an amount to settle an individual order.
    final explicit = <String>{};
    for (final e in entries) {
      final type = e['kind'];
      if (type == 'credit' || type == 'advance' || type == 'ticket_credit')
        continue;
      final n = e['coins'] as int;
      final id = identify(e);
      if (id == null) {
        final group = type == 'fee' || type == 'seat' ? seats : purchases;
        group.post(n, e['stamp'] as int, event: type == 'fee');
      } else {
        name(e, id);
        costs.putIfAbsent(id, () => n);
        if (type == 'bill' || type == 'seat') explicit.add(id);
        if (type == 'fee' || type == 'seat') seatIds.add(id);
      }
    }
    // Match gross amounts before applying refunds. A 40-coin receipt with
    // a 1-coin refund still overlaps the 40-coin statement, not a 39-coin one.
    final refunded = <String, int>{
      for (final id in reversed) id: costs[id] ?? 0,
    };
    var credits = BigInt.zero;
    for (final e in entries) {
      if (e['kind'] != 'credit') continue;
      final id = identify(e);
      final n = e['coins'] as int;
      if (id == null) {
        credits += BigInt.from(n);
      } else if (costs.containsKey(id)) {
        refunded[id] = ((refunded[id] ?? 0) + n).clamp(0, costs[id]!);
      }
    }
    for (final n in refunded.values) {
      credits += BigInt.from(n);
    }
    var spent = BigInt.zero;
    for (final e in costs.entries) {
      if (explicit.contains(e.key)) {
        spent += BigInt.from(e.value);
      } else {
        final group = seatIds.contains(e.key) ? seats : purchases;
        group.confirm(e.value, sentAt[e.key] ?? 0);
      }
    }
    for (final totals in [purchases.total(), seats.total()]) {
      spent += totals.spent;
      held -= totals.overlap;
    }
    spent -= credits;
    // Keep the v12 statement floor when upgrading mid-day.
    final legacy = BigInt.from(profile.firstOrNull?['statement'] as int? ?? 0);
    if (spent < legacy) spent = legacy;
    final charged = spent + held;
    final cap = BigInt.from(limit);
    final unitRate = BigInt.from(rate ?? 0);
    final value = ((cap - direct) * _scale - charged * unitRate);
    final left = value.isNegative || unpriced ? BigInt.zero : value;
    return <String, dynamic>{
      if (rate != null) ...{
        if (fixed != null)
          'coinRateDay': _amount(unitRate)
        else ...{
          'coinRateEstimated': true,
          'coinRateEstimate': _amount(unitRate),
        },
        'coinLimit': _amount((cap * _scale) ~/ unitRate),
        'coinLeft': _amount(left ~/ unitRate),
      },
      'coinSpent': _amount(spent),
      'coinPending': pending,
      'coinAwaitingReceipt': lateResults,
      'canSpend': left > BigInt.zero,
      'localLeftMicros': (left ~/ _scale).toInt(),
    };
  });

  static Future<bool> _fits(
    DatabaseExecutor db,
    String fish,
    DateTime now,
    int? coins,
    int? yuan, {
    String? except,
  }) async {
    final values = await summary(db, fish, now, except: except);
    if (values['canSpend'] != true) return false;
    if (coins != null) {
      final remaining = islandMicros(values['coinLeft']);
      return remaining == null || coins <= remaining;
    }
    return yuan == null || yuan <= (values['localLeftMicros'] as int);
  }

  /// Called in the same transaction as storing the immutable turn answer.
  static Future<bool> reserve(
    DatabaseExecutor txn,
    String fish,
    String turn,
    int epoch,
    DateTime now,
    int expires,
    Map<String, Object?> intent,
  ) async {
    if (turn.isEmpty ||
        !const {
          'act',
          'door',
          'door_join',
          'treat',
          'treat_self',
          'arcade',
          'sign_up',
          'trip',
          'party',
          'paper_note',
          'cafe',
          'gift',
        }.contains(intent['kind']) ||
        expires <= now.millisecondsSinceEpoch) {
      return false;
    }
    final verified = await txn.rawQuery(
      'SELECT 1 FROM fish WHERE id=? AND epoch=? AND enabled=1 AND autonomous=1 '
      'AND NOT EXISTS(SELECT 1 FROM island_turns WHERE fish=? AND turn=?) '
      'AND NOT EXISTS(SELECT 1 FROM island_coin_orders WHERE fish=? AND turn=?)',
      [fish, epoch, fish, turn, fish, turn],
    );
    if (verified.isEmpty) return false;
    final coins = islandMicros(intent['coin']);
    final yuan = coins == null ? islandMicros(intent['yuan']) : null;
    if (intent['coin'] != null && coins == null ||
        coins == null && intent['yuan'] != null && yuan == null ||
        coins == 0 ||
        yuan == 0) {
      return false;
    }
    if (!await _fits(txn, fish, now, coins, yuan)) return false;
    await txn.insert('island_coin_orders', {
      'fish': fish,
      'turn': turn,
      'epoch': epoch,
      'day': _day(now),
      'checked': now.millisecondsSinceEpoch,
      'expires': expires,
      'phase': 'reserved',
      'kind': intent['kind'],
      'coins': coins,
      'yuan': yuan,
    });
    return true;
  }

  static Future<bool> allowed(
    DatabaseExecutor txn,
    String fish,
    String turn,
    DateTime now, {
    bool retryRefused = false,
  }) async {
    // A confirmed gateway restart rejected the original request. Keep
    // its single reservation during the delay, then recheck all limits.
    final orders = await txn.rawQuery(
      'SELECT o.coins,o.yuan FROM island_coin_orders o '
      'JOIN fish f ON f.id=o.fish AND f.epoch=o.epoch '
      'JOIN island_turns t ON t.fish=o.fish AND t.turn=o.turn '
      'WHERE o.fish=? AND o.turn=? AND o.phase=? AND o.day=? '
      'AND o.expires>? AND f.enabled=1 AND f.autonomous=1 AND t.sent=? AND t.done=0',
      [fish, turn, retryRefused ? 'sent' : 'reserved', _day(now), now.millisecondsSinceEpoch, retryRefused ? 1 : 0],
    );
    if (orders.isEmpty) return false;
    final row = orders.single;
    return _fits(
      txn,
      fish,
      now,
      row['coins'] as int?,
      row['yuan'] as int?,
      except: turn,
    );
  }

  static Future<void> cancelReserved(
    DatabaseExecutor txn,
    String fish, {
    String? turn,
  }) async {
    await txn.rawUpdate(
      "UPDATE island_coin_orders SET phase='cancelled' WHERE fish=? AND phase='reserved' "
      "${turn == null ? '' : 'AND turn=?'}",
      [fish, ?turn],
    );
  }

  static Future<void> observe(
    DatabaseExecutor db,
    String fish,
    DateTime now,
    Map movement,
  ) => _atomic(db, (txn) => _observe(txn, fish, now, movement));

  static String? _id(Object? input) {
    if (input is! String && input is! int) return null;
    final value = input.toString();
    return value.isNotEmpty && value.length <= 128 && value.trim() == value
        ? value
        : null;
  }

  static Future<void> _entry(
    DatabaseExecutor txn,
    String fish,
    String day,
    String key,
    String kind,
    String? turn,
    String? receipt,
    int coins,
    int yuan, {
    int stamp = 0,
  }) async {
    await _activate(txn, fish, day);
    await txn.insert('island_coin_entries', {
      'fish': fish,
      'day': day,
      'entry': key,
      'stamp': stamp,
      'kind': kind,
      'turn': turn,
      'receipt': receipt,
      'coins': coins,
      'yuan': yuan,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  static Future<void> _observe(
    DatabaseExecutor txn,
    String fish,
    DateTime now,
    Map movement, {
    bool statement = false,
    String lineHash = '',
    Map<String, int>? counts,
  }) async {
    if (!_valid(fish, movement)) return;
    final at = movement['at'];
    if (at is int && at > now.millisecondsSinceEpoch + 60000) return;
    final dated = at is int && at > 0;
    final stamp = at is int && at > 0 && at <= 8640000000000000 - 28800000
        ? DateTime.fromMillisecondsSinceEpoch(at, isUtc: true)
        : now;
    final day = _day(stamp);
    final state = movement['finalState'];
    final kind = movement['kind'];
    if (kind == 'exchange') {
      if (state == 'done' && (counts == null || statement && dated)) {
        await _activate(txn, fish, day);
      }
      return;
    }
    final turn = _id(movement['turn']);
    final receipt = _id(movement['receipt']);
    if (movement['turn'] != null && turn == null ||
        movement['receipt'] != null && receipt == null) {
      return;
    }
    final coins = islandMicros(movement['coins']);
    final yuan = islandMicros(movement['yuan']);
    if (movement['coins'] != null && coins == null ||
        movement['yuan'] != null && yuan == null) {
      return;
    }
    final fee = movement['label'] == '座位费';
    final credit = kind == 'refund' && state == 'refund';
    final named = turn != null || receipt != null;
    final entryId = _id(movement['entryId']);
    final scope = statement
        ? 'bill'
        : fee
        ? 'fee'
        : 'receipt';
    var reference = turn != null
        ? 't:$turn'
        : receipt != null
        ? 'r:$receipt'
        : null;
    String entryKey(String type) {
      if (entryId != null) return '$scope:$type:id:$entryId';
      if (reference != null && !credit) return '$scope:$type:$reference';
      final signature =
          '$type:${reference ?? ""}:$at:$coins:${yuan ?? 0}:${reference == null ? lineHash : ""}';
      final index =
          counts?.update(signature, (n) => n + 1, ifAbsent: () => 1) ?? 1;
      return '$signature:$index';
    }

    // Never identify an order from similar amounts, timestamps or balance changes.
    final orders = !named
        ? <Map<String, Object?>>[]
        : await txn.rawQuery(
            'SELECT turn,receipt,phase,day,paid_day,paid_coins,yuan,kind FROM island_coin_orders WHERE fish=? '
            'AND (turn=? OR receipt=?)',
            [fish, turn, receipt],
          );
    if (orders.isEmpty) {
      // A fish-scoped spending page or a seat event is independent evidence.
      // A household balance or an unscoped feed cannot identify the buyer.
      final reliable =
          statement ||
          counts == null && (fee || movement['fish_id'] == fish && named);
      if (!reliable ||
          coins == null ||
          coins <= 0 ||
          !dated && !(fee && entryId != null) ||
          !(credit || kind == 'purchase' && state == 'done')) {
        return;
      }
      final type = credit
          ? 'credit'
          : fee
          ? (statement ? 'seat' : 'fee')
          : statement
          ? 'bill'
          : 'receipt';
      await _entry(
        txn,
        fish,
        day,
        entryKey(type),
        type,
        turn,
        receipt,
        coins,
        yuan ?? 0,
        stamp: stamp.millisecondsSinceEpoch,
      );
      return;
    }
    if (orders.length != 1) return;
    final old = orders.single;
    // Media service CNY charges are settled through island_spend_holds.
    // A studio/recipe row sharing that ref only represents the extra coins.
    if (const {'media_recipe', 'media_studio'}.contains(old['kind']) &&
        (coins == null || coins == 0)) return;
    if (turn != null && old['turn'] != turn ||
        receipt != null &&
            old['receipt'] != null &&
            receipt != old['receipt'] ||
        old['phase'] != 'sent' && old['phase'] != 'done') {
      return;
    }
    reference = 't:${old['turn']}';
    final updates = <String, Object?>{
      if (receipt != null && old['receipt'] == null) 'receipt': receipt,
    };
    final ticketPayment =
        old['yuan'] != null ||
        const {
          'trip',
          'party',
          'paper_note',
          'gift',
          'cafe',
        }.contains(old['kind']);
    final ticketOnly = ticketPayment && coins == 0 && (yuan ?? 0) > 0;
    if (kind == 'refund' && state == 'refund') {
      if ((coins == null || ticketOnly) && yuan != null && yuan > 0) {
        await _entry(
          txn,
          fish,
          (old['paid_day'] ?? old['day']) as String,
          entryKey('ticket_credit'),
          'ticket_credit',
          old['turn'] as String,
          receipt,
          0,
          yuan,
        );
      } else if (coins != null) {
        if (coins > 0) {
          await _entry(
            txn,
            fish,
            (old['paid_day'] ?? old['day']) as String,
            entryKey('credit'),
            'credit',
            old['turn'] as String,
            receipt,
            coins,
            yuan ?? 0,
          );
        }
      } else if (yuan == null) {
        // A terminal refund with no amount explicitly reverses the order.
        // A negative statement line, in contrast, may be a partial return.
        updates['phase'] = 'refund';
      }
    } else {
      if (state == 'refused' &&
          old['phase'] == 'sent' &&
          (coins ?? 0) == 0 &&
          (yuan ?? 0) == 0) {
        updates['phase'] = 'refused';
      } else if ((kind == 'purchase' || kind == 'other') &&
          state == 'done' &&
          // Zero ticket spend is normal for a charge paid entirely in coins.
          // Keep the order open until the island actually states the amount.
          (coins != null || (yuan ?? 0) > 0) &&
          (ticketOnly || !(coins == 0 && (yuan ?? 0) > 0)) &&
          (old['phase'] == 'sent' ||
              old['paid_coins'] == null && coins != null && !ticketOnly)) {
        // The acknowledgement may only state the top-up. A later receipt
        // with the full coin value replaces it; never add both amounts.
        final paidDay = at is int && at > 0
            ? day
            : (old['paid_day'] ?? old['day']) as String;
        updates.addAll({
          'phase': 'done',
          'paid_day': paidDay,
          'paid_coins': ticketOnly ? null : coins,
          'paid_yuan': coins == null || ticketOnly ? yuan : null,
        });
        if (coins != null && !ticketOnly) await _activate(txn, fish, paidDay);
        if (coins == null && kind == 'other' && yuan != null) {
          await _entry(
            txn,
            fish,
            paidDay,
            'advance:${old['turn']}',
            'advance',
            old['turn'] as String,
            receipt,
            0,
            yuan,
          );
        }
      }
    }
    if (statement &&
        state == 'done' &&
        kind == 'purchase' &&
        coins != null &&
        coins > 0 &&
        (updates['paid_coins'] ?? old['paid_coins']) == coins) {
      final type = fee ? 'seat' : 'bill';
      await _entry(
        txn,
        fish,
        (updates['paid_day'] ?? old['paid_day'] ?? day) as String,
        entryKey(type),
        type,
        old['turn'] as String,
        receipt,
        coins,
        yuan ?? 0,
        stamp: stamp.millisecondsSinceEpoch,
      );
    }
    if (updates.isNotEmpty) {
      await txn.update(
        'island_coin_orders',
        updates,
        where: 'fish=? AND turn=?',
        whereArgs: [fish, old['turn']],
      );
    }
  }
}

/// Only anonymous charges can overlap a second source without shared IDs.
/// Compute a lower bound per price. Never settle an order by its price.
/// A payment posted before a local submission cannot belong to it.
class _CoinCharges {
  final _confirmed = <int, List<int>>{};
  final _pending = <int, List<int>>{};
  final _events = <int, List<int>>{};
  final _posted = <int, List<int>>{};

  void confirm(int price, int sentAt) => (_confirmed[price] ??= []).add(sentAt);
  void pending(int price, int sentAt) => (_pending[price] ??= []).add(sentAt);
  void post(int price, int stamp, {required bool event}) {
    final target = event ? _events : _posted;
    (target[price] ??= []).add(stamp);
  }

  ({BigInt spent, BigInt overlap}) total() {
    var spent = BigInt.zero, overlap = BigInt.zero;
    for (final price in {
      ..._confirmed.keys,
      ..._events.keys,
      ..._posted.keys,
    }) {
      final unit = BigInt.from(price);
      final events = _events[price] ?? [];
      final bills = _posted[price] ?? [];
      // Seat events are also present in some statement formats.
      final posted = (events.length > bills.length ? events : bills)..sort();
      final confirmed = _confirmed[price] ?? [];
      var available = posted.length;
      int matches(List<int> sent) {
        sent.sort();
        var count = 0;
        for (final at in sent.reversed) {
          if (available == 0) break;
          // Statements can be rounded to whole seconds.
          if (posted[available - 1] ~/ 1000 >= at ~/ 1000) {
            available--;
            count++;
          }
        }
        return count;
      }

      matches(confirmed);
      spent += unit * BigInt.from(confirmed.length + available);
      // Do not charge both the pending hold and an overlapping bill.
      // Unsent drafts cannot overlap a purchase and are never included.
      overlap += unit * BigInt.from(matches(_pending[price] ?? []));
    }
    return (spent: spent, overlap: overlap);
  }
}
