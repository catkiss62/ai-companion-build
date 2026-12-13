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
  }

  static bool _valid(String fish, Map source) =>
      source['_staleRead'] != true &&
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
    final validRate = rate != null && rate > 0;
    if (wallet['coinWalletStale'] != true &&
        (validRate || islandMicros(wallet['coinBalance']) != null)) {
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
      var amount = BigInt.zero;
      final ids = <String>{};
      var anonymous = false;
      for (final item in history.whereType<Map>()) {
        await _observe(txn, fish, now, item);
        // A statement can report a coin payment with no order number. Only
        // count amounts on a statement explicitly attributed to this fish.
        // Never infer the buyer from changes in the family balance.
        if (wallet['coinStatementFish'] != fish || !_valid(fish, item))
          continue;
        final at = item['at'], c = islandMicros(item['coins']);
        if (at is! int ||
            at <= 0 ||
            at > now.millisecondsSinceEpoch + 60000 ||
            _day(DateTime.fromMillisecondsSinceEpoch(at, isUtc: true)) != day ||
            c == null ||
            c == 0)
          continue;
        final refund =
            item['kind'] == 'refund' && item['finalState'] == 'refund';
        if (!refund &&
            (item['kind'] != 'purchase' || item['finalState'] != 'done'))
          continue;
        final key = item['turn'] ?? item['receipt'];
        final signature = '${item['kind']}:${key ?? '$at:$c'}';
        if (!ids.add(signature)) continue;
        if (key == null) anonymous = true;
        amount += BigInt.from(refund ? -c : c);
      }
      // The two feeds overlap. Use a lower bound, not a second charge.
      if (anonymous && amount.isValidInt) {
        await _activate(txn, fish, day);
        await txn.rawUpdate(
          'UPDATE island_coin_days SET statement=? WHERE fish=? AND day=?',
          [amount.isNegative ? 0 : amount.toInt(), fish, day],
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
    final rate = profile.firstOrNull?['rate'] as int?;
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
    var spent = BigInt.zero, held = BigInt.zero;
    var pending = 0, lateResults = 0;
    var unpriced = false;
    final ms = now.millisecondsSinceEpoch;
    final orders = await txn.rawQuery(
      'SELECT phase,expires,sent_at,coins,yuan,paid_coins,paid_yuan '
      'FROM island_coin_orders WHERE fish=? AND '
      "((paid_day=? AND phase='done') OR (day=? AND phase IN ('reserved','sent'))) "
      '${except == null ? '' : 'AND turn<>?'}',
      [fish, day, day, ?except],
    );
    for (final order in orders) {
      if (order['phase'] == 'done') {
        spent += BigInt.from(order['paid_coins'] as int? ?? 0);
        direct += BigInt.from(order['paid_yuan'] as int? ?? 0);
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
      held += BigInt.from(coins ?? 0);
      direct += BigInt.from(yuan ?? 0);
    }
    final observed = BigInt.from(
      profile.firstOrNull?['statement'] as int? ?? 0,
    );
    // An order that appeared in both feeds may still be held locally.
    // Never sum a recent-statement total and those same identified rows.
    final charged = (spent + held) > observed ? spent + held : observed;
    if (observed > spent) spent = observed;
    final cap = BigInt.from(limit);
    final unitRate = BigInt.from(rate ?? 0);
    final value = ((cap - direct) * _scale - charged * unitRate);
    final left = value.isNegative || unpriced ? BigInt.zero : value;
    return <String, dynamic>{
      if (rate != null) ...{
        'coinRateDay': _amount(unitRate),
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
        !const {'act', 'door', 'door_join', 'treat'}.contains(intent['kind']) ||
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
    DateTime now,
  ) async {
    final orders = await txn.rawQuery(
      'SELECT o.coins,o.yuan FROM island_coin_orders o '
      'JOIN fish f ON f.id=o.fish AND f.epoch=o.epoch '
      'JOIN island_turns t ON t.fish=o.fish AND t.turn=o.turn '
      "WHERE o.fish=? AND o.turn=? AND o.phase='reserved' AND o.day=? "
      'AND o.expires>? AND f.enabled=1 AND f.autonomous=1 AND t.sent=0 AND t.done=0',
      [fish, turn, _day(now), now.millisecondsSinceEpoch],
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

  static Future<void> _observe(
    DatabaseExecutor txn,
    String fish,
    DateTime now,
    Map movement,
  ) async {
    if (!_valid(fish, movement)) return;
    final at = movement['at'];
    final stamp = at is int && at > 0 && at <= 8640000000000000 - 28800000
        ? DateTime.fromMillisecondsSinceEpoch(at, isUtc: true)
        : now;
    final day = _day(stamp);
    final state = movement['finalState'];
    final kind = movement['kind'];
    if (kind == 'exchange') {
      if (state == 'done') await _activate(txn, fish, day);
      return;
    }
    final turn = _id(movement['turn']);
    final receipt = _id(movement['receipt']);
    if (turn == null && receipt == null ||
        movement['turn'] != null && turn == null ||
        movement['receipt'] != null && receipt == null) {
      return;
    }
    // Do not match by similar descriptions, time, price or wallet deltas.
    final orders = await txn.rawQuery(
      'SELECT turn,receipt,phase,day,paid_day,paid_coins FROM island_coin_orders WHERE fish=? '
      'AND (turn=? OR receipt=?)',
      [fish, turn, receipt],
    );
    if (orders.length != 1) return;
    final old = orders.single;
    if (turn != null && old['turn'] != turn ||
        receipt != null &&
            old['receipt'] != null &&
            receipt != old['receipt'] ||
        old['phase'] != 'sent' && old['phase'] != 'done') {
      return;
    }
    final updates = <String, Object?>{
      if (receipt != null && old['receipt'] == null) 'receipt': receipt,
    };
    if (kind == 'refund' && state == 'refund') {
      updates['phase'] = 'refund';
    } else {
      final coins = islandMicros(movement['coins']);
      final yuan = islandMicros(movement['yuan']);
      if (movement['coins'] != null && coins == null ||
          movement['yuan'] != null && yuan == null) {
        return;
      }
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
          !(coins == 0 && (yuan ?? 0) > 0) &&
          (old['phase'] == 'sent' ||
              old['paid_coins'] == null && coins != null)) {
        // The acknowledgement may only state the top-up. A later receipt
        // with the full coin value replaces it; never add both amounts.
        final paidDay = at is int && at > 0
            ? day
            : (old['paid_day'] ?? old['day']) as String;
        updates.addAll({
          'phase': 'done',
          'paid_day': paidDay,
          'paid_coins': coins,
          'paid_yuan': coins == null ? yuan : null,
        });
        if (coins != null) await _activate(txn, fish, paidDay);
      }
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
