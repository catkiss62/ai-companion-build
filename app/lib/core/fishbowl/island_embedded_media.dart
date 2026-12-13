part of 'island_service.dart';

// Photos attached to an outing or a new post, and orders made during a visit,
// are submitted in the turn itself. Its coin ledger owns the entire debit.
// The media reservation below counts only generation slots; it must never
// create another order, another hold, or a second /photo request.
String _embeddedRef(String id) =>
    'em_${const Uuid().v5(Namespace.url.value, 'embedded:$id').replaceAll('-', '')}';

extension IslandEmbeddedMedia on IslandService {
  Future<bool> _reserveEmbedded(
    String fish,
    String id,
    Map payload,
    int epoch, {
    Map<String, Object?>? charge,
    bool leased = false,
  }) async {
    final kind = IslandSocialActions.embeddedCategory(payload);
    if (kind == null) return true;
    final binding = await _binding();
    if (id.isEmpty || binding == null || binding['id'] != fish) return false;
    final token = binding['token'] as String;
    final now = clock(), week = islandWeek(clock()), ref = _embeddedRef(id);
    final db = await store.db;
    try {
      final pages = await Future.wait([
        _readIslandAlbum(fish, token),
        client.read(IslandRead.settings, token),
        client.read(IslandRead.social, token),
        client.read(IslandRead.status, token),
        client.read(IslandRead.spending, token),
      ]).timeout(const Duration(seconds: 5));
      if (pages.any(
        (p) =>
            p['_staleRead'] == true ||
            p['ok'] == false ||
            p['fish_id'] != null && p['fish_id'] != fish,
      )) {
        return false;
      }
      final album = pages[0], prefs = pages[1]['settings'], social = pages[2];
      final status = islandStatus(pages[3]),
          spent = _verifiedSpend(fish, status, pages[4]);
      if (album['items'] is! List ||
          prefs is! Map ||
          prefs['paused'] != false ||
          !_mediaCny(social) ||
          spent == null ||
          prefs['social_day_cents'] == 0 ||
          prefs['social_day_cents_effective'] == 0 ||
          status['isleOpen'] == false ||
          status['isleHere'] == false ||
          !await activeBinding(binding['nonce'] as String)) {
        return false;
      }
      final cap = prefs['day_cap_cents'];
      final balance = islandMicros(status['piggy']),
          left = islandMicros(social['今天还能花']);
      final act = payload['act'];
      final venue = act is Map ? act['venue_id'] as String? ?? '' : '';
      final base = islandMicros(charge?['yuan']) ?? 0;
      final outing = payload['trip'] is Map || payload['party'] is Map;
      var price = _mediaQuote(kind, venue, [social, album]);
      // An explicit visit price already covers this item. A ticket price
      // does not. Consult the public tariff if no media price was supplied.
      if (price == null && (base == 0 || outing) && kind != 'song') {
        try {
          final guide = await client
              .look(token, '价')
              .timeout(const Duration(seconds: 2));
          if (guide['_staleRead'] == true ||
              guide['ok'] == false ||
              guide['fish_id'] != null && guide['fish_id'] != fish) {
            return false;
          }
          price = _mediaQuote(kind, venue, [guide]);
        } on IslandError {
          // A verified server-side upper bound may still cover this order.
        } on TimeoutException {
          // Preserve the independent line if the budget check below fails.
        }
      }
      // Prefer a higher verified seat quote. Songs use the documented
      // initial ¥1 deposit even when the final line item usually costs less.
      final media = _mediaReserveMicros(kind, price, 0);
      final bound =
          media == 0 && (outing || base == 0) && charge?['coin'] == null;
      final total = bound
          ? (left ?? 0)
          : outing
          ? base + media
          : base > media
          ? base
          : media;
      if (balance == null ||
          balance <= 0 ||
          left == null ||
          left <= 0 ||
          total < base ||
          total > left ||
          total > balance ||
          cap != null &&
              (cap is! int ||
                  cap * 10000 <= spent ||
                  total > cap * 10000 - spent)) {
        return false;
      }
      if (charge != null && total > 0 && (charge['coin'] == null || outing)) {
        if (charge['coin'] != null) charge['additiveYuan'] = true;
        charge['yuan'] = _embeddedAmount(total);
      }
      if (week != islandWeek(clock()) ||
          _islandSpendDay(now) != _islandSpendDay(clock())) {
        return false;
      }
      return await db.transaction((txn) async {
        final rows = await txn.query(
          'fish',
          columns: ['quotas', 'cents'],
          where: 'id=? AND enabled=1 AND autonomous=1 AND epoch=?',
          whereArgs: [fish, epoch],
        );
        if (rows.isEmpty || (rows.single['cents'] as int) <= 0) return false;
        await IslandStore.expireMediaReservations(txn, fish, clock());
        final ledger = await IslandStore.spendLedger(
          txn,
          fish,
          _islandSpendDay(now),
          spent,
        );
        if (ledger.held + total > balance ||
            ledger.held + total > left ||
            cap is int && ledger.base + total > cap * 10000) {
          return false;
        }
        await IslandStore.mergeMediaOrders(txn, fish, album);
        await _dateUndatedMedia(txn, fish, week);
        final limits = {
          ...islandQuotas,
          ...jsonDecode(rows.single['quotas'] as String) as Map,
        };
        final count = Sqflite.firstIntValue(
          await txn.rawQuery(
            "SELECT count(*) FROM media_orders WHERE fish=? "
            "AND (category=? OR category='unknown' OR (category='photo_unspecified' AND ? IN ('photo','art'))) "
            "AND (week=? OR state='making' OR week IS NULL) AND state NOT IN ('refunded','refused')",
            [fish, kind, kind, week],
          ),
        )!;
        if (count + await _unassignedMaking(txn, fish, kind, album) >=
            limits[kind]) {
          return false;
        }
        final pending = await txn.query(
          'island_media_requests',
          columns: ['ref'],
          where:
              "fish=? AND (ref=? OR (category=? AND phase IN ('reserved','sending','unknown')))",
          whereArgs: [fish, ref, kind],
          limit: 1,
        );
        if (pending.isNotEmpty) return false;
        await txn.insert('island_media_requests', {
          'fish': fish,
          'ref': ref,
          'week': week,
          'category': kind,
          'phase': leased ? 'reserved' : 'embedded',
          'reserved_until': clock()
              .add(const Duration(minutes: 1))
              .millisecondsSinceEpoch,
        });
        await txn.insert('media_orders', {
          'fish': fish,
          'oid': ref,
          'week': week,
          'category': kind,
          'state': 'making',
        });
        return true;
      });
    } catch (_) {
      // No writing requests here. Preserve valid speech when a read failed.
      return false;
    }
  }

  Future<bool> _claimEmbedded(String fish, String id, int epoch) async {
    final now = clock();
    return (await (await store.db).rawUpdate(
          "UPDATE island_media_requests SET phase='embedded' WHERE fish=? AND ref=? "
          "AND phase='reserved' AND reserved_until>? AND week=? "
          "AND EXISTS (SELECT 1 FROM fish WHERE id=? AND enabled=1 AND autonomous=1 AND epoch=?)",
          [
            fish,
            _embeddedRef(id),
            now.millisecondsSinceEpoch,
            islandWeek(now),
            fish,
            epoch,
          ],
        )) ==
        1;
  }

  Future<void> _releaseEmbedded(String fish, String id) async {
    await (await store.db).transaction((db) => _cancelEmbedded(db, fish, id));
  }

  Future<void> _markEmbedded(String fish, String id, Map ack) async {
    await (await store.db).transaction(
      (db) => _embeddedReceipt(db, fish, id, ack),
    );
  }
}

Future<void> _cancelEmbedded(
  DatabaseExecutor db,
  String fish,
  String id,
) async {
  final ref = _embeddedRef(id);
  final changed = await db.update(
    'island_media_requests',
    {'phase': 'cancelled'},
    where:
        "fish=? AND ref=? AND phase IN ('reserved','embedded') AND oid IS NULL",
    whereArgs: [fish, ref],
  );
  if (changed == 1) {
    await db.delete(
      'media_orders',
      where: "fish=? AND oid=? AND state='making'",
      whereArgs: [fish, ref],
    );
  }
}

// A positive generic turn receipt does not establish delivery. Use the exact
// turn identity to reconcile a later nested media order, never its time,
// title, or the order id of a party or trip that may include a photo.
Future<void> _embeddedReceipt(
  DatabaseExecutor db,
  String fish,
  String id,
  Map ack,
) async {
  bool mismatch(Map value) {
    final payer = value['paid_by'];
    return value['fish_id'] != null && value['fish_id'] != fish ||
        payer != null && (payer is! Map || payer['fish_id'] != fish) ||
        value['_staleRead'] == true ||
        value['stale'] == true ||
        value['receipt_pending'] == true ||
        value['turn_id'] != null && value['turn_id'] != id;
  }

  final receipt = ack['receipt'] is Map ? ack['receipt'] as Map : ack;
  if (mismatch(ack) || mismatch(receipt)) return;
  final attached = receipt['media'] ?? receipt['photo'];
  final order = attached is Map ? attached : receipt['order'];
  if (order is Map && mismatch(order)) return;
  final row = <dynamic, dynamic>{...receipt, if (order is Map) ...order};
  if (row['ok'] == false &&
      row['order_id'] == null &&
      const {
        'refused',
        'declined',
        'cancelled',
        'failed',
      }.contains(row['state']) &&
      islandMicros(row['spent_yuan']) == 0 &&
      (row['spent_coin'] == null || islandMicros(row['spent_coin']) == 0)) {
    await _cancelEmbedded(db, fish, id);
    return;
  }
  final linked = order is Map ? order : receipt;
  if (!_mediaId(linked['order_id']) ||
      (attached is! Map &&
          !['kind', 'action', 'what'].any((k) => _mediaFamily(row[k]) != null))) {
    return;
  }
  final phase = switch (linked['state']) {
    'done' when row['ok'] != false => 'done',
    'refunded' => 'refunded',
    'making' ||
    'finding' ||
    'queued' ||
    'accepted' when row['ok'] != false => 'making',
    _ when row['ok'] == true => 'making',
    _ => 'unknown',
  };
  await _mediaSettle(
    db,
    fish,
    {...row, 'turn_id': id},
    phase,
    ref: _embeddedRef(id),
  );
}

String _embeddedAmount(int micros) {
  final digits = (micros % 1000000)
      .toString()
      .padLeft(6, '0')
      .replaceFirst(RegExp(r'0+$'), '');
  return (micros ~/ 1000000).toString() + (digits.isEmpty ? '' : '.$digits');
}
