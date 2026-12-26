import 'package:sqflite/sqflite.dart';

import 'island_client.dart';

part 'island_asset_ledger.dart';

/// Daily spending reference. The service handles its own limits:
/// converting tickets into coins is not another purchase. Never infer our
/// spending from changes to a wallet shared by several fish.
class IslandCoinLedger {
  IslandCoinLedger._();

  static const _unit = 1000000;
  // Official DSH guide.js FX_RULE starting price, in micro-yuan. This is
  // only a provisional conversion for the daily reference, never a wallet quote,
  // an instruction to exchange currency, or a stored daily rate.
  static const _startingPrice = 4000;
  static const _waitMs = 120000;
  static final _scale = BigInt.from(_unit);

  /// In an autonomous turn, one photo can accompany another purchase. Only
  /// tag a single price component whose operation matches the quota slot.
  /// This annotation never affects dispatch or the island's actual bill.
  static bool isVisualCharge(List<String> media, Map<String, Object?>? charge) {
    final parts = charge?['parts'];
    if (media.length != 1 || parts is! List || parts.length != 1) return false;
    final part = parts.single;
    if (part is! Map || part['receiptOnly'] == true) return false;
    final op = part['op'];
    return switch (media.single) {
      'photo' || 'art' => op == 'photo',
      'paint' => const {
        'paint', 'paint_social', 'paint_commission', 'gallery_confirm',
      }.contains(op),
      _ => false,
    };
  }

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
    await createEffects(db);
  }

  /// Each attempt is a distinct request. The stable effect hash survives a
  /// ref change (e.g. studio fallback). No message, URL or credentials here.
  static Future<void> createEffects(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS island_dsh_effects(
        fish TEXT NOT NULL, request TEXT NOT NULL, effect TEXT NOT NULL,
        epoch INTEGER NOT NULL, phase TEXT NOT NULL, at INTEGER NOT NULL,
        PRIMARY KEY(fish,request))
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS island_dsh_effects_key
      ON island_dsh_effects(fish,effect)
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS island_dsh_ids(
        fish TEXT NOT NULL, scope TEXT NOT NULL, value TEXT NOT NULL,
        request TEXT NOT NULL, PRIMARY KEY(fish,scope,value))
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS island_dsh_ids_request
      ON island_dsh_ids(fish,request,scope)
    ''');
    await _AssetLedger.create(db);
  }

  /// Called in the same transaction as the purchase or registration claim.
  /// This never reserves any of the fish's ordinary daily allowance.
  static Future<void> registerAsset(
    DatabaseExecutor db,
    String fish,
    String request,
    String kind,
    DateTime now,
  ) => _atomic(db, (txn) async {
    if (!const {'car', 'plate'}.contains(kind) || _id(request) == null) {
      throw ArgumentError('Invalid island asset dispatch');
    }
    await _AssetLedger.link(txn, fish, request, now, kind: kind);
  });

  /// Bind the server identities even when an acknowledgement has no price.
  static Future<void> linkAsset(
    DatabaseExecutor db,
    String fish,
    String request,
    DateTime now,
  ) => _atomic(db, (txn) => _AssetLedger.link(txn, fish, request, now));

  static Future<List<Map<String, dynamic>>> assetHistory(
    DatabaseExecutor db,
    String fish,
    DateTime now,
  ) => _AssetLedger.history(db, fish, _day(now));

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
    final ownerBids = wallet['ownerAuctionIds'];
    if (ownerBids is List &&
        wallet['ownerAuctionFish'] == fish &&
        wallet['coinWalletStale'] != true) {
      for (final id in ownerBids.whereType<String>()) {
        if (RegExp(r'^A-[0-9]{1,20}$').hasMatch(id)) {
          await _AssetLedger.ownerBid(txn, fish, id);
        }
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
    // An earlier confirmed quote can guide estimates while today's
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
      'SELECT COALESCE(SUM(micros),0) AS direct, '
      'COALESCE(SUM(CASE WHEN confirmed=0 THEN micros ELSE 0 END),0) AS outstanding '
      'FROM island_spend_holds '
      'WHERE fish=? AND (day=? OR confirmed=0) '
      '${except == null ? '' : 'AND turn<>?'}',
      [fish, day, ?except],
    );
    var direct = BigInt.from(rows.single['direct'] as int);
    var pendingYuan = BigInt.from(rows.single['outstanding'] as int);
    var held = BigInt.zero;
    final rowsForDay = await txn.rawQuery(
      'SELECT entry,day,kind,turn,receipt,stamp,coins,yuan FROM island_coin_entries '
      "WHERE fish=? AND (day=? OR (kind='route_part' AND turn IN "
      "(SELECT turn FROM island_coin_entries WHERE fish=? AND day=? AND kind='route_total')))",
      [fish, day, fish, day],
    );
    final entries = <Map<String, Object?>>[];
    final routes = <String, List<Map<String, Object?>>>{};
    for (final row in rowsForDay) {
      final turn = row['turn'];
      if (turn is String && (row['kind'] as String).startsWith('route_')) {
        (routes[turn] ??= []).add(row);
      } else {
        entries.add(row);
      }
    }
    // A statement line can arrive before its turn-linked receipt. On the
    // next read it is the same charge, even though it was recorded first.
    final linkedReceipts = {
      for (final list in routes.values)
        for (final row in list)
          if (const {'route_part', 'route_total'}.contains(row['kind']) &&
              row['receipt'] != null)
            row['receipt'],
    };
    entries.removeWhere(
      (row) =>
          linkedReceipts.contains(row['receipt']) &&
          const {'bill', 'receipt', 'seat', 'fee'}.contains(row['kind']),
    );
    _dropRefundMirrors(entries);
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
    final visualCharges = <String>{};
    var visualTickets = BigInt.zero;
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
    final ms = now.millisecondsSinceEpoch;
    final orders = await txn.rawQuery(
      'SELECT turn,receipt,kind,phase,expires,sent_at,coins,yuan,paid_coins,paid_yuan, '
      // Direct orders have a standalone marker even on pre-upgrade saves.
      // Require an unambiguous, same-fish link. No inference by date or price.
      "o.phase='done' AND EXISTS (SELECT 1 FROM island_dsh_ids s "
      "WHERE s.fish=o.fish AND s.request=o.turn AND s.scope IN ('standalone','visual_charge')) "
      "AND (SELECT count(*) FROM island_dsh_ids i "
      "WHERE i.fish=o.fish AND i.request=o.turn AND i.scope='media')=1 "
      'AND EXISTS (SELECT 1 FROM island_dsh_ids i '
      'JOIN island_media_requests m ON m.fish=i.fish AND m.ref=i.value '
      "WHERE i.fish=o.fish AND i.request=o.turn AND i.scope='media' "
      "AND m.category IN ('photo','art','paint') AND m.phase IN ('making','done')) AS visual "
      'FROM island_coin_orders o WHERE fish=? AND '
      "((paid_day=? AND phase IN ('done','refund')) OR (day=? AND phase IN ('reserved','sent'))) "
      '${except == null ? '' : 'AND turn<>?'}',
      [fish, day, day, ?except],
    );
    final routeSpent = <String, _RouteCosts>{};
    for (final route in routes.entries) {
      final costs = _RouteCosts.fromEntries(route.value, day: day);
      routeSpent[route.key] = costs;
      for (final charge in costs.charges) {
        final coins = charge['coins'] as int;
        if (coins > 0) purchases.confirm(coins, charge['stamp'] as int);
      }
      direct += costs.netYuan;
    }
    for (final order in orders) {
      final route = _routeKinds.contains(order['kind']);
      if (route && (order['phase'] == 'done' || order['phase'] == 'refund')) {
        // Day-scoped results above, including after midnight.
        continue;
      }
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
        final visual = order['visual'] == 1;
        if (visual) visualCharges.add(key);
        final yuan = order['paid_yuan'] as int? ?? 0;
        // A receipt may report only the ticket conversion and the statement
        // the whole price. Pair at most one anonymous conversion per advance.
        if (advances.contains(order['turn']) &&
            (anonymousTopups[yuan] ?? 0) > 0) {
          anonymousTopups[yuan] = anonymousTopups[yuan]! - 1;
        } else {
          final tickets =
              BigInt.from(yuan) - (ticketRefunds[order['turn']] ?? BigInt.zero);
          if (!tickets.isNegative) {
            direct += tickets;
            if (visual) visualTickets += tickets;
          }
        }
        continue;
      }
      // A correlation for a possible incidental debit is never a hold.
      // Once settled, it follows the normal paid/refund paths above.
      if (order['kind'] == 'observe' ||
          order['kind'] == 'route' &&
              order['coins'] == null &&
              order['yuan'] == null) {
        continue;
      }
      if (order['phase'] == 'reserved' && (order['expires'] as int) <= ms) {
        continue;
      }
      final routeCosts = routeSpent[order['turn']];
      int? remaining(String field, BigInt paid) {
        final value = order[field] as int?;
        return value == null
            ? null
            : (paid >= BigInt.from(value) ? 0 : value - paid.toInt());
      }

      final coins = remaining('coins', routeCosts?.grossCoins ?? BigInt.zero);
      final yuan = remaining('yuan', routeCosts?.grossYuan ?? BigInt.zero);
      if (coins == null && yuan == null ||
          order['kind'] == 'route_open' ||
          order['kind'] == 'open') {
        // The age only changes the "waiting for receipt" label. An unknown
        // amount has no bearing on the daily reference or any further order.
        final sent = order['sent_at'] as int?;
        if (sent != null && ms >= sent + _waitMs) {
          lateResults++;
          if ((coins ?? 0) == 0 && (yuan ?? 0) == 0) continue;
        }
      }
      pending++;
      if (order['phase'] == 'sent' && coins != null && coins > 0) {
        final group = order['kind'] == 'sign_up' ? seats : purchases;
        final sent = order['sent_at'] as int? ?? 0;
        if (routeCosts != null && routeCosts.grossCoins == BigInt.zero) {
          // Unnumbered bills can overlap each station price, never an
          // invented single charge for the sum of the route.
          for (final part in routeCosts.quotes) {
            final price = part['coins'] as int;
            if (price > 0) group.pending(price, sent);
          }
        } else {
          group.pending(coins, sent);
        }
      }
      held += BigInt.from(coins ?? 0);
      direct += BigInt.from(yuan ?? 0);
      pendingYuan += BigInt.from(yuan ?? 0);
    }
    // Local orders and named statements share stable references. Unlinked
    // statement rows can overlap local charges. Count the larger multiplicity
    // of each price without using an amount to settle an individual order.
    final explicit = <String>{};
    for (final e in entries) {
      final type = e['kind'];
      if (type == 'credit' || type == 'advance' || type == 'ticket_credit') {
        continue;
      }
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
    var credits = routeSpent.values.fold<BigInt>(
      BigInt.zero,
      (total, costs) => total + costs.coinRefund,
    );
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
    final unitRate = BigInt.from(rate ?? _startingPrice);
    final value = ((cap - direct) * _scale - charged * unitRate);
    // Keep the projected remainder for old views. Only actual payments
    // inform the agent. A quote, pending order or hold isn't money spent.
    final left = value.isNegative ? BigInt.zero : value;
    final tickets = direct - pendingYuan;
    final actual = spent + tickets * _scale ~/ unitRate;
    // Preserve the full ledger and legacy projected balances. Only shift the
    // confirmed, net standalone share out of the agent's daily reference.
    var visualCoins = BigInt.zero;
    for (final key in visualCharges) {
      final price = costs[key];
      if (price != null) {
        visualCoins += BigInt.from(price - (refunded[key] ?? 0));
      }
    }
    final ordinaryCoins = spent > visualCoins ? spent - visualCoins : BigInt.zero;
    final ordinaryTickets = tickets > visualTickets
        ? tickets - visualTickets
        : BigInt.zero;
    final daily = ordinaryCoins + ordinaryTickets * _scale ~/ unitRate;
    final reference = cap * _scale ~/ unitRate;
    return <String, dynamic>{
      if (fixed != null)
        'coinRateDay': _amount(unitRate)
      else ...{
        'coinRateEstimated': true,
        'coinRateEstimate': _amount(unitRate),
      },
      'coinLimit': _amount(reference),
      'coinReferenceUsed': _amount(daily),
      if (actual > daily) 'coinVisualEquivalent': _amount(actual - daily),
      if (tickets > BigInt.zero)
        'coinDirectEquivalent': _amount(actual - spent),
      if (daily > reference)
        'coinReferenceOver': _amount(daily - reference)
      else
        'coinReferenceLeft': _amount(reference - daily),
      'coinLeft': _amount(left ~/ unitRate),
      if (rate == null) 'coinRateMissing': true,
      'coinSpent': _amount(spent),
      ...await _AssetLedger.summary(txn, fish, day),
      'coinPending': pending,
      'coinAwaitingReceipt': lateResults,
      'localLeftMicros': (left ~/ _scale).toInt(),
    };
  });

  static const _routeKinds = {'route', 'route_open'};

  // A receipt may lack the statement's line ID. Match at most one anonymous
  // copy per identified line, only on the same order, exact service timestamp
  // and currency amount. Preserve separately numbered partial refunds and
  // anonymous multiplicity. Never link orders by matching their prices.
  static void _dropRefundMirrors(List<Map<String, Object?>> rows) {
    (String, String, int, int)? identity(Map<String, Object?> row) {
      final kind = row['kind'];
      if (kind != 'credit' && kind != 'ticket_credit') return null;
      final turn = row['turn'], receipt = row['receipt'];
      final stamp = row['stamp'] as int;
      if (stamp <= 0 || turn == null && receipt == null) return null;
      final ref = turn == null ? 'r:$receipt' : 't:$turn';
      final amount = row[kind == 'credit' ? 'coins' : 'yuan'] as int;
      return (ref, kind as String, stamp, amount);
    }
    final identified = <(String, String, int, int), int>{};
    for (final row in rows) {
      final key = identity(row);
      if (key == null || (row['entry'] as String).startsWith('${key.$2}:')) continue;
      identified[key] = (identified[key] ?? 0) + 1;
    }
    if (identified.isEmpty) return;
    rows.removeWhere((row) {
      final key = identity(row);
      if (key == null || !(row['entry'] as String).startsWith('${key.$2}:')) return false;
      final remaining = identified[key] ?? 0;
      if (remaining == 0) return false;
      identified[key] = remaining - 1;
      return true;
    });
  }

  /// Called in the same transaction as the dispatch claim.
  static Future<bool> reserve(
    DatabaseExecutor txn,
    String fish,
    String turn,
    int epoch,
    DateTime now,
    int expires,
    Map<String, Object?> intent, {
    bool autonomous = true,
    bool dispatch = false,
  }) async {
    if (turn.isEmpty || expires <= now.millisecondsSinceEpoch) return false;
    final verified = await txn.rawQuery(
      'SELECT 1 FROM fish WHERE id=? AND epoch=? AND enabled=1 '
      '${autonomous ? "AND autonomous=1 " : ""}'
      'AND NOT EXISTS(SELECT 1 FROM island_turns WHERE fish=? AND turn=?) '
      'AND NOT EXISTS(SELECT 1 FROM island_coin_orders WHERE fish=? AND turn=?)',
      [fish, epoch, fish, turn, fish, turn],
    );
    if (verified.isEmpty) return false;
    // The policy supplies price components. The ledger doesn't need to know
    // the server's vocabulary of games, shops or activities to account for it.
    final parts = intent['parts'];
    final route = parts is List && parts.length > 1;
    final combine = route || intent['additiveYuan'] == true;
    final coins = islandMicros(intent['coin']);
    final yuan = combine || coins == null ? islandMicros(intent['yuan']) : null;
    if (parts != null && (parts is! List || parts.any((p) => p is! Map))) {
      return false;
    }
    // A total outside the fixed-point format is an unknown quote, not
    // authority to cancel the action. Reconcile it from the receipt.
    final open =
        intent['kind'] == 'open' ||
        intent['kind'] == 'route_open' ||
        intent['coin'] != null && coins == null ||
        (combine || coins == null) && intent['yuan'] != null && yuan == null;
    final observe =
        dispatch &&
        intent['receiptOnly'] == true &&
        coins == null &&
        yuan == null &&
        parts is List &&
        parts.isNotEmpty &&
        parts.every((p) => p['receiptOnly'] == true);
    await txn.insert('island_coin_orders', {
      'fish': fish,
      'turn': turn,
      'epoch': epoch,
      'day': _day(now),
      'checked': now.millisecondsSinceEpoch,
      'expires': expires,
      'phase': dispatch ? 'sent' : 'reserved',
      if (dispatch) 'sent_at': now.millisecondsSinceEpoch,
      'kind': route
          ? (open && !observe ? 'route_open' : 'route')
          : observe
          ? 'observe'
          : dispatch
          ? (open ? 'open' : 'known')
          : intent['kind'] ?? 'known',
      'coins': coins,
      'yuan': yuan,
    });
    if (route) {
      for (final (index, part) in parts.indexed) {
        await _entry(
          txn,
          fish,
          _day(now),
          'route:quote:$turn:$index',
          'route_quote',
          turn,
          null,
          islandMicros(part['coin']) ?? 0,
          islandMicros(part['yuan']) ?? 0,
        );
      }
    }
    return true;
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
    var turn = _id(movement['turn']);
    final receipt = _id(movement['receipt']);
    if (movement['turn'] != null && turn == null ||
        movement['receipt'] != null && receipt == null) {
      return;
    }
    // Official refs, turn and receipt IDs may arrive on different pages.
    // A conflicting pair must never charge two orders (or the wrong one).
    if (turn != null || receipt != null) {
      final links = await txn.rawQuery(
        "SELECT DISTINCT request FROM island_dsh_ids WHERE fish=? AND "
        "((scope='wire' AND value=?) OR (scope='receipt' AND value=?))",
        [fish, turn, receipt],
      );
      if (links.length > 1) return;
      if (links.isNotEmpty) {
        final request = links.single['request'] as String;
        if (turn != null && turn != request) {
          final known = await txn.rawQuery(
            "SELECT 1 FROM island_dsh_ids WHERE fish=? AND scope='wire' AND value=? AND request=?",
            [fish, turn, request],
          );
          if (known.isEmpty) return;
        }
        turn = request;
      }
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
    final refundId = _id(movement['refundId']);
    final orderId = _id(movement['orderId']);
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
      if (credit && refundId != null) {
        // The statement line and the action receipt have different IDs.
        // refund_id identifies the same reversal in both channels.
        final order = reference ?? (orderId == null ? '' : 'o:$orderId');
        return 'refund:$type:${order.length}:$order:$refundId';
      }
      if (credit && entryId != null) return 'bill:$type:id:$entryId';
      if (entryId != null) return '$scope:$type:id:$entryId';
      if (reference != null && !credit) return '$scope:$type:$reference';
      if (orderId != null && !credit) return '$scope:$type:o:$orderId';
      final signature =
          '$type:${reference ?? ""}:$at:$coins:${yuan ?? 0}:${reference == null ? lineHash : ""}';
      final index =
          counts?.update(signature, (n) => n + 1, ifAbsent: () => 1) ?? 1;
      return '$signature:$index';
    }

    // Never identify an order from similar amounts, timestamps or balance changes.
    var orders = !named
        ? <Map<String, Object?>>[]
        : await txn.rawQuery(
            'SELECT turn,receipt,phase,day,paid_day,paid_coins,yuan,kind FROM island_coin_orders WHERE fish=? '
            'AND (turn=? OR receipt=?)',
            [fish, turn, receipt],
          );
    if (orders.isEmpty && receipt != null && turn == null) {
      // A later bill or refund may reference only a station receipt.
      orders = await txn.rawQuery(
        "SELECT o.* FROM island_coin_orders o WHERE o.fish=? AND "
        "o.kind IN ('route','route_open') AND o.turn IN "
        "(SELECT turn FROM island_coin_entries WHERE fish=? AND receipt=? "
        "AND kind IN ('route_part','route_total')) LIMIT 2",
        [fish, fish, receipt],
      );
    }
    String? candidate;
    if (orders.isEmpty || movement['plateComponent'] == true) {
      if (!fee &&
          movement['ordinaryUse'] != true &&
          (statement || counts == null) &&
          (credit || state == 'done' && kind == 'purchase') &&
          (dated || counts == null)) {
        final type = credit
            ? 'credit'
            : statement
            ? 'bill'
            : 'receipt';
        candidate = entryKey(type);
        if (await _AssetLedger.observe(
          txn,
          fish,
          movement,
          turn,
          receipt,
          entryId,
          statement: statement,
          day: day,
          stamp: stamp.millisecondsSinceEpoch,
          coins: coins,
          credit: credit,
          entry: candidate,
        )) {
          return;
        }
      }
    }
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
        candidate ?? entryKey(type),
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
    if (_routeKinds.contains(old['kind'])) {
      if (turn != null && old['turn'] != turn ||
          old['phase'] != 'sent' && old['phase'] != 'done') {
        return;
      }
      await _settleRoute(
        txn,
        fish,
        old,
        movement,
        receipt,
        entryId,
        dated ? day : (old['paid_day'] ?? old['day']) as String,
        stamp.millisecondsSinceEpoch,
        coins,
        yuan,
      );
      return;
    }
    // Media service CNY charges are settled through island_spend_holds.
    // A studio/recipe row sharing that ref only represents the extra coins.
    if (const {'media_recipe', 'media_studio'}.contains(old['kind']) &&
        (coins == null || coins == 0)) {
      return;
    }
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
        // v13 orders may have been unquoted. All new orders are classified
        // by price, including an open purchase charged entirely in tickets.
        const {
          'open',
          'observe',
          'known',
          'trip',
          'party',
          'paper_note',
          'gift',
          'cafe',
          'meal',
          'invite',
          'photo',
          'art',
          'song',
          'paint',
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
          stamp: dated ? stamp.millisecondsSinceEpoch : 0,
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
            stamp: dated ? stamp.millisecondsSinceEpoch : 0,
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
          'paid_yuan':
              coins == null || ticketOnly || movement['additiveYuan'] == true
              ? yuan
              : null,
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

  // Keep the single idempotency key for submission. The service may then
  // report a total for the turn, or separate receipts for individual stops.
  // Amounts and stable IDs are enough. Never store the submitted prose.
  static Future<void> _settleRoute(
    DatabaseExecutor txn,
    String fish,
    Map old,
    Map movement,
    String? receipt,
    String? entryId,
    String day,
    int stamp,
    int? coins,
    int? yuan,
  ) async {
    final turn = old['turn'] as String;
    final state = movement['finalState'];
    final refund = state == 'refund' && movement['kind'] == 'refund';
    final refused = state == 'refused';
    if (!refused &&
        !refund &&
        (state != 'done' ||
            !const {'purchase', 'other'}.contains(movement['kind']))) {
      return;
    }
    if (refused && ((coins ?? 0) > 0 || (yuan ?? 0) > 0)) return;
    if (!refund && !refused && coins == null && (yuan ?? 0) == 0) return;
    Future<List<Map<String, Object?>>> rows() => txn.query(
      'island_coin_entries',
      where: "fish=? AND turn=? AND kind LIKE 'route_%'",
      whereArgs: [fish, turn],
    );
    final ledger = await rows();
    final before = _RouteCosts.fromEntries(ledger);
    final previousReceipt = receipt == null
        ? null
        : ledger
              .where(
                (r) =>
                    r['receipt'] == receipt &&
                    const {'route_part', 'route_total'}.contains(r['kind']),
              )
              .firstOrNull;
    // The later bill or refund may omit the original action name.
    final total = previousReceipt != null
        ? previousReceipt['kind'] == 'route_total'
        : movement['routeTotal'] == true || receipt == null && entryId == null;
    final mark = total
        ? 'total'
        : receipt != null
        ? 'r:$receipt'
        : 'i:$entryId';
    final key = 'route:${turn.length}:$turn:$mark';
    final previous = ledger.where((r) => r['entry'] == key).firstOrNull;
    if (refused && total) {
      if (old['phase'] == 'sent') {
        await txn.update(
          'island_coin_orders',
          {'phase': before.charges.isEmpty ? 'refused' : 'done'},
          where: 'fish=? AND turn=?',
          whereArgs: [fish, turn],
        );
      }
      return;
    }
    if (refund) {
      if (previous == null && !total || before.charges.isEmpty) return;
      final availableCoins = total
          ? before.grossCoins.toInt()
          : previous!['coins'] as int;
      final availableYuan = total
          ? before.grossYuan.toInt()
          : previous!['yuan'] as int;
      final requestedCoins = coins ?? (yuan != null ? 0 : availableCoins);
      final requestedYuan = (coins ?? 0) > 0 ? 0 : yuan ?? availableYuan;
      final refundId = _id(movement['refundId']);
      final fallback = '${movement['at']}:$requestedCoins:$requestedYuan';
      final creditKey = refundId != null
          ? '$key:refund:refund_id:$refundId'
          : '$key:refund:${entryId ?? fallback}';
      if (ledger.any((row) => row['entry'] == creditKey)) return;
      // Each station has a separate refund cap. Attach a later identifier to
      // an exact provisional refund before it can consume this cap twice.
      if (movement['at'] is int && (movement['at'] as int) > 0) {
        final provisional = '$key:refund:$fallback';
        if (creditKey != provisional && ledger.any((r) => r['entry'] == provisional)) {
          await txn.update('island_coin_entries', {'entry': creditKey},
              where: 'fish=? AND entry=?', whereArgs: [fish, provisional]);
          return;
        }
        if (creditKey == provisional && ledger.any((r) =>
            r['kind'] == 'route_credit' && (r['entry'] as String).startsWith('$key:refund:') &&
            r['stamp'] == stamp && r['coins'] == requestedCoins && r['yuan'] == requestedYuan)) {
          return;
        }
      }
      // A partial refund can only reverse this receipt, not its neighbors.
      final credits = ledger.where(
        (row) =>
            row['kind'] == 'route_credit' &&
            (total || (row['entry'] as String).startsWith('$key:refund:')),
      );
      int apply(int requested, int cap, String field) {
        for (final row in credits) {
          cap -= row[field] as int;
        }
        return cap <= 0 ? 0 : requested.clamp(0, cap);
      }

      final c = apply(requestedCoins, availableCoins, 'coins');
      final y = apply(requestedYuan, availableYuan, 'yuan');
      if (c == 0 && y == 0) return;
      await _entry(
        txn,
        fish,
        (previous?['day'] ?? old['paid_day'] ?? day) as String,
        creditKey,
        'route_credit',
        turn,
        receipt,
        c,
        y,
        stamp: stamp,
      );
      return;
    }
    if (receipt != null) {
      final other = await txn.rawQuery(
        "SELECT 1 FROM island_coin_entries WHERE fish=? AND receipt=? "
        "AND turn<>? AND kind IN ('route_total','route_part') LIMIT 1",
        [fish, receipt, turn],
      );
      if (other.isNotEmpty) return;
    }
    if (previous != null) {
      // As with single orders an earlier top-up or zero-cost acknowledgement
      // is superseded by the full coin amount, never added to it.
      if (previous['coins'] != 0 ||
          (coins ?? 0) <= 0 ||
          receipt != null &&
              previous['receipt'] != null &&
              previous['receipt'] != receipt) {
        return;
      }
      await txn.update(
        'island_coin_entries',
        {'coins': coins, 'yuan': 0, 'receipt': ?receipt},
        where: 'fish=? AND entry=?',
        whereArgs: [fish, key],
      );
    } else {
      await _entry(
        txn,
        fish,
        day,
        key,
        total ? 'route_total' : 'route_part',
        turn,
        receipt,
        coins ?? 0,
        (coins ?? 0) > 0 ? 0 : (yuan ?? 0),
        stamp: stamp,
      );
    }
    final after = _RouteCosts.fromEntries(await rows());
    final complete = after.complete || old['phase'] == 'done';
    await txn.update(
      'island_coin_orders',
      {
        'phase': complete ? 'done' : 'sent',
        'paid_day': day,
        'paid_coins': after.grossCoins.toInt(),
        'paid_yuan': after.grossYuan.toInt(),
      },
      where: 'fish=? AND turn=?',
      whereArgs: [fish, turn],
    );
  }
}

class _RouteCosts {
  final List<Map<String, Object?>> charges, quotes;
  final BigInt grossCoins, grossYuan, coinRefund, netYuan;
  final bool complete;
  _RouteCosts(
    this.charges,
    this.quotes,
    this.grossCoins,
    this.grossYuan,
    this.coinRefund,
    this.netYuan,
    this.complete,
  );

  factory _RouteCosts.fromEntries(
    List<Map<String, Object?>> rows, {
    String? day,
  }) {
    List<Map<String, Object?>> of(String kind) =>
        rows.where((e) => e['kind'] == kind).toList();
    BigInt sum(List<Map<String, Object?>> items, String field) =>
        items.fold<BigInt>(
          BigInt.zero,
          (total, e) => total + BigInt.from(e[field] as int),
        );
    final quotes = of('route_quote');
    final total = of('route_total');
    final parts = of('route_part');
    final credits = of('route_credit');
    // Never add the aggregate to its own line items. Prefer the station
    // receipts, also when those fall on different calendar days. Only the
    // uncovered remainder of a total belongs on the day of that total.
    final charges = parts.where((p) => day == null || p['day'] == day).toList();
    if (total.isNotEmpty) {
      final extra = sum(total, 'coins') - sum(parts, 'coins');
      final fee = sum(total, 'yuan') - sum(parts, 'yuan');
      if (extra > BigInt.zero ||
          fee > BigInt.zero && sum(parts, 'coins') == BigInt.zero) {
        charges.add({
          ...total.single,
          'coins': extra > BigInt.zero ? extra.toInt() : 0,
          'yuan': extra <= BigInt.zero && fee > BigInt.zero ? fee.toInt() : 0,
        });
      }
    }
    final coins = sum(charges, 'coins'), yuan = sum(charges, 'yuan');
    final refund = sum(credits, 'coins'), paid = yuan - sum(credits, 'yuan');
    return _RouteCosts(
      charges,
      quotes,
      coins,
      yuan,
      refund > coins ? coins : refund,
      paid.isNegative ? BigInt.zero : paid,
      total.isNotEmpty || quotes.isNotEmpty && parts.length >= quotes.length,
    );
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
