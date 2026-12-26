part of 'island_service.dart';

// The logical operation (including a ref-changing retry) and each submitted
// request have separate identities. Only IDs and accounting facts persist.
String _dshEffectKey(String id) =>
    const Uuid().v5(Namespace.url.value, 'island-effect:$id');

String? _dshLedgerId(Object? id) =>
    (id is String || id is int) &&
        RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch('$id')
    ? '$id'
    : null;

typedef _DshId = (String, String);

const _dshPendingCodes = {'timeout', 'unknown', 'unavailable', 'duplicate'};

// An unsuccessful transport result does not prove that the island rejected
// the action. Keep the reservation until all disputed items are reconciled.
bool _dshPendingBatch(Map row) {
  final parts = row['receipts'];
  return parts is List &&
      parts.whereType<Map>().any(
        (part) => part['receipt_pending'] == true ||
            _dshPendingCodes.contains(part['code']),
      );
}

Future<Set<String>> _dshLinked(
  DatabaseExecutor db,
  String fish,
  Set<_DshId> ids,
) async {
  if (ids.isEmpty) return {};
  final rows = await db.rawQuery(
    'SELECT DISTINCT request FROM island_dsh_ids WHERE fish=? AND ('
    '${ids.map((_) => "(scope=? AND value=?)").join(" OR ")})',
    [
      fish,
      for (final id in ids) ...[id.$1, id.$2],
    ],
  );
  return rows.map((r) => r['request'] as String).toSet();
}

Future<void> _linkDsh(
  DatabaseExecutor db,
  String fish,
  String request,
  Iterable<_DshId> ids,
) async {
  for (final (scope, value) in ids) {
    await db.insert('island_dsh_ids', {
      'fish': fish,
      'request': request,
      'scope': scope,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }
}

extension IslandDshLedger on IslandService {
  /// The last write before handing the request to HTTP is also the claim.
  /// New operations reserve once. The official client's own same-ref
  /// transport retry stays on this reservation in the same invocation.
  Future<String?> dshReserve(
    String fish,
    int epoch,
    String effectId,
    IslandVerdict verdict, {
    required String path,
    IslandVehicleStep? vehicle,
    String? turnId,
    String? messageId,
    String? ownerBinding,
    String? photoBinding,
    String? decisionKey,
    String? ref,
    int? expiresMs,
    bool autonomous = false,
  }) async {
    if (verdict.blocked || path.isEmpty || effectId.isEmpty) {
      return '未提交：缺少有效的岛上操作。';
    }
    final effect = _dshEffectKey(effectId);
    final ids = <_DshId>{
      for (final value in [turnId, ref])
        if (_dshLedgerId(value) != null) ('wire', value!),
    };
    return (await store.db).transaction((txn) async {
      final now = clock();
      if (expiresMs != null && expiresMs <= now.millisecondsSinceEpoch) {
        return '未提交：本回合已过期。';
      }
      final rows = await txn.rawQuery(
        'SELECT quotas FROM fish WHERE id=? AND epoch=? AND enabled=1 '
        '${autonomous ? "AND autonomous=1" : ""}',
        [fish, epoch],
      );
      if (rows.isEmpty) return '未提交：岛上开关或绑定已改变。';
      // A single user message may intentionally address multiple recipients.
      // Only a legacy owner dispatch or a different binding invalidates the
      // entire message. Effect IDs below distinguish its independent writes.
      if (messageId != null && messageId.isNotEmpty) {
        final existing = await txn.query(
          'island_private_effects',
          columns: ['fish', 'family'],
          where: 'message=?',
          whereArgs: [messageId],
        );
        if (existing.any(
          (row) => row['fish'] != fish || row['family'] != 'dsh',
        )) {
          return '重复提交：此消息已由其他绑定或旧版本处理。';
        }
      }
      final duplicates = await txn.rawQuery(
        'SELECT phase FROM island_dsh_effects WHERE fish=? AND effect=? '
        "AND phase NOT IN ('refused','cancelled') LIMIT 1",
        [fish, effect],
      );
      if (duplicates.isNotEmpty) {
        return duplicates.single['phase'] == 'confirmed'
            ? '重复提交：这项操作已有回执。'
            : '重复提交：上一笔还在等待回执。';
      }
      // A changed local effect ID cannot bypass an existing official ID.
      for (final request in await _dshLinked(txn, fish, ids)) {
        final previous = await txn.rawQuery(
          'SELECT phase FROM island_dsh_effects WHERE fish=? AND request=?',
          [fish, request],
        );
        if (!const {
          'refused',
          'cancelled',
        }.contains(previous.firstOrNull?['phase'])) {
          return '重复提交：这个岛服请求已提交。';
        }
      }
      // +578 in-flight requests still own their refs after migration.
      for (final (_, value) in ids) {
        final legacy = await txn.rawQuery(
          'SELECT 1 FROM island_turns WHERE fish=? AND turn=? AND sent=1 '
          'UNION ALL SELECT 1 FROM island_coin_orders WHERE fish=? AND turn=? '
          "AND phase IN ('sent','done','refund') "
          'UNION ALL SELECT 1 FROM island_media_requests WHERE fish=? AND ref=? '
          "AND phase NOT IN ('refused','cancelled') LIMIT 1",
          [fish, value, fish, value, fish, value],
        );
        if (legacy.isNotEmpty) return '重复提交：此请求已在旧账中。';
      }
      // A model name identifies neither a transaction nor a unique car.
      // The existing effect + official ref above cover exact replays. Keep
      // the local one-purchase grant separate from registration accounting.
      final registration = verdict.plateKey;
      String? ownerKey;
      if (vehicle != null) {
        final session = vehicle.session;
        final world = IslandVehicleSession.world(verdict.payload);
        if (autonomous ||
            path != 'isle/act' ||
            ownerBinding == null ||
            messageId == null ||
            !session.matches(ownerBinding, messageId) ||
            world == null ||
            !vehicle.matches(world)) {
          return '购车内容与本次主人指定的车型或授权不符。';
        }
        ownerKey = _dshHash(messageId);
        if ((await txn.rawQuery(
          "SELECT 1 FROM island_dsh_ids i JOIN island_dsh_effects e "
          "ON e.fish=i.fish AND e.request=i.request WHERE i.fish=? "
          "AND i.scope='vehicle_owner' AND i.value=? "
          "AND e.phase NOT IN ('refused','cancelled') LIMIT 1",
          [fish, ownerKey],
        )).isNotEmpty) {
          return '重复提交：本条购车授权已使用。';
        }
      }
      final asset = registration != null ? 'plate' : vehicle?.kind;
      final media = verdict.media;
      if (media.isNotEmpty) {
        await IslandStore.expireMediaReservations(txn, fish, now);
        final left = await IslandStore.mediaLeft(
          txn,
          fish,
          now,
          rows.single['quotas'] as String,
        );
        for (final category in media) {
          final available = left[category];
          if (available == null) continue;
          if (available < 1) {
            return '媒体次数：本周${islandQuotaLabels[category]}次数已用完。';
          }
          left[category] = available - 1;
        }
      }
      final request = 'dsh_${const Uuid().v4().replaceAll("-", "")}';
      final at = now.millisecondsSinceEpoch;
      final charge = verdict.charge;
      if (charge != null &&
          !await IslandCoinLedger.reserve(
            txn,
            fish,
            request,
            epoch,
            now,
            expiresMs ??
                now.add(const Duration(minutes: 2)).millisecondsSinceEpoch,
            charge,
            autonomous: autonomous,
            dispatch: true,
          )) {
        return '本次请求已失效或已有对应记录。';
      }
      if (messageId != null && messageId.isNotEmpty) {
        await txn.insert('island_private_effects', {
          'message': messageId,
          'fish': fish,
          'family': 'dsh',
          'at': at,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      await txn.insert('island_dsh_effects', {
        'fish': fish,
        'effect': effect,
        'request': request,
        'epoch': epoch,
        'phase': 'pending',
        'at': at,
      });
      // A refused attempt may be replaced by a fresh dispatch with its own
      // quote. Other refs of the failed attempt still point at that attempt.
      for (final (_, value) in ids) {
        await txn.delete(
          'island_dsh_ids',
          where: "fish=? AND scope='wire' AND value=?",
          whereArgs: [fish, value],
        );
      }
      await _linkDsh(txn, fish, request, ids);
      if (asset != null) {
        if (ownerKey != null) {
          await txn.insert('island_dsh_ids', {
            'fish': fish,
            'scope': 'vehicle_owner',
            'value': ownerKey,
            'request': request,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await IslandCoinLedger.registerAsset(txn, fish, request, asset, now);
      }
      if (decisionKey != null && decisionKey.isNotEmpty) {
        // A plugin fallback may reuse an effect after an explicit refusal.
        // Only the live attempt owns the activity-window entry.
        await txn.delete(
          'island_dsh_ids',
          where: "fish=? AND scope='decision' AND value=?",
          whereArgs: [fish, decisionKey],
        );
        await _linkDsh(txn, fish, request, [('decision', decisionKey)]);
      }
      if (media.isNotEmpty &&
          const {'photo', 'song', 'paint_social'}.contains(path)) {
        await _linkDsh(txn, fish, request, [('standalone', request)]);
      }
      if (IslandCoinLedger.isVisualCharge(media, charge)) {
        await _linkDsh(txn, fish, request, [('visual_charge', request)]);
      }
      for (final (index, category) in media.indexed) {
        final slot = 'med_${request.substring(4)}_$index';
        await _linkDsh(txn, fish, request, [('media', slot)]);
        await txn.insert('island_media_requests', {
          'fish': fish,
          'ref': slot,
          'category': category,
          'week': islandWeek(now),
          'phase': 'sending',
          // Kept as a creation-time anchor for the album-only recovery
          // path. Expiration applies to reserved drafts, never sent orders.
          'reserved_until': at + 60000,
        });
        if (photoBinding != null && const {'photo', 'art', 'paint'}.contains(category)) {
          await _newIslandPhotoOrder(txn, fish, photoBinding, slot, at);
        }
        if (!autonomous &&
            ownerBinding != null &&
            ownerBinding.isNotEmpty &&
            messageId != null &&
            messageId.isNotEmpty) {
          // A request, its quota and its obligation to reply are one write.
          // Only a subsequent terminal order permits the worker to speak.
          await txn.insert('island_media_reports', {
            'fish': fish,
            'ref': slot,
            'binding': ownerBinding,
            'epoch': epoch,
            'born': at,
          });
        }
        await txn.insert('media_orders', {
          'fish': fish,
          'oid': slot,
          'category': category,
          'week': islandWeek(now),
          'state': 'making',
        });
      }
      return null;
    });
  }

  /// Settle even if a switch was turned off in the meantime. An old response
  /// can only touch its own attempt, never change the current binding.
  Future<void> dshSettle(
    String fish,
    int epoch,
    String effectId, {
    required String outcome,
    Map<String, dynamic> receipt = const {},
  }) async {
    await (await store.db).transaction((txn) async {
      final rows = await txn.rawQuery(
        'SELECT request,phase FROM island_dsh_effects '
        'WHERE fish=? AND effect=? AND epoch=? ORDER BY rowid DESC LIMIT 1',
        [fish, _dshEffectKey(effectId), epoch],
      );
      if (rows.isEmpty) return;
      final row = rows.single;
      if (const {'refused', 'cancelled'}.contains(row['phase'])) return;
      await _observeDshReceipt(
        txn,
        fish,
        receipt,
        clock(),
        request: row['request'] as String,
        outcome: outcome,
      );
      if (outcome == 'pending' && row['phase'] == 'pending') {
        // The transport has returned without a conclusive receipt. Keep
        // the slot and its original identifiers. Never downgrade a sibling
        // already bound or settled by an event or by a batch receipt.
        await txn.rawUpdate(
          "UPDATE island_media_requests SET phase='unknown' "
          "WHERE fish=? AND phase='sending' AND oid IS NULL AND ref IN "
          "(SELECT value FROM island_dsh_ids WHERE fish=? AND request=? AND scope='media')",
          [fish, fish, row['request']],
        );
      }
    });
  }
}

Future<void> _refuseDsh(
  DatabaseExecutor db,
  String fish,
  String request,
  String outcome, {
  required bool immediate,
}) async {
  final affected = await db.rawUpdate(
    "UPDATE island_dsh_effects SET phase=? WHERE fish=? AND request=? AND phase='pending' "
    "AND NOT EXISTS (SELECT 1 FROM island_coin_orders WHERE fish=? AND turn=? AND phase='done') "
    "AND NOT EXISTS (SELECT 1 FROM island_dsh_ids i JOIN island_media_requests m "
    "ON i.fish=m.fish AND i.value=m.ref WHERE i.fish=? AND i.request=? "
    "AND i.scope='media' AND (m.oid IS NOT NULL OR m.phase IN ('done','making')))",
    [outcome, fish, request, fish, request, fish, request],
  );
  if (affected == 0) return;
  await db.rawUpdate(
    "UPDATE island_coin_orders SET phase=? WHERE fish=? AND turn=? AND phase='sent'",
    [outcome, fish, request],
  );
  await db.rawUpdate(
    "UPDATE island_media_requests SET phase=? WHERE fish=? AND oid IS NULL AND ref IN "
    "(SELECT value FROM island_dsh_ids WHERE fish=? AND request=? AND scope='media')",
    [outcome, fish, fish, request],
  );
  await db.rawDelete(
    "DELETE FROM media_orders WHERE fish=? AND state='making' AND oid IN "
    "(SELECT value FROM island_dsh_ids WHERE fish=? AND request=? AND scope='media')",
    [fish, fish, request],
  );
  if (immediate) {
    // No media order was accepted. The tool replies synchronously (and can
    // itself try its supported fallback). Never announce a rejected attempt
    // as a second, late result of the eventual successful order.
    await db.rawDelete(
      "DELETE FROM island_media_reports WHERE fish=? AND report='pending' AND ref IN "
      "(SELECT value FROM island_dsh_ids WHERE fish=? AND request=? AND scope='media')",
      [fish, fish, request],
    );
  }
}

/// Called both for the immediate HTTP result and inside the transaction
/// admitting an event/receipt page. No matching by amount, time or name.
Future<void> _observeDshReceipt(
  DatabaseExecutor db,
  String fish,
  Map raw,
  DateTime now, {
  String? request,
  String? outcome,
  bool album = false,
  bool child = false,
}) async {
  final data = raw['data'] is Map ? raw['data'] as Map : raw;
  final receipt = data['receipt'] is Map ? data['receipt'] as Map : data;
  final mediaEvent =
      raw['kind'] == 'media' || raw['kind'] == 'paint_commission';
  final eventOrder = mediaEvent && data['order'] is Map
      ? data['order'] as Map
      : const {};
  final layers = {raw, data, receipt, if (mediaEvent) eventOrder};
  for (final layer in layers) {
    final payer = layer['paid_by'];
    if (layer['_staleRead'] == true ||
        layer['stale'] == true ||
        layer['fish_id'] != null && layer['fish_id'] != fish ||
        payer != null && (payer is! Map || payer['fish_id'] != fish)) {
      return;
    }
  }
  final row = <dynamic, dynamic>{...raw, ...eventOrder, ...data, ...receipt};
  // The event envelope carries the event type. Its order may carry
  // the only ref, price and ID. Validate both layers before combining them.
  if (mediaEvent) {
    row.remove('order');
    row['state'] = _mediaEventPhase(row);
  }
  final ids = <_DshId>{};
  for (final field in ['ref', 'turn_id', 'receipt_id', 'order_id']) {
    final values = {
      for (final layer in layers)
        if (layer[field] != null) layer[field].toString(),
    };
    if (values.length > 1) return;
    final value = _dshLedgerId(row[field]);
    if (value == null) continue;
    final slot = switch (field) {
      'order_id' => 'order',
      'receipt_id' => 'receipt',
      _ => 'wire',
    };
    ids.add((slot, value));
  }
  final linked = await _dshLinked(db, fish, ids);
  if (request != null) linked.add(request);
  if (linked.length != 1) return;
  final key = linked.single;
  final previous = await db.rawQuery(
    "SELECT phase, EXISTS(SELECT 1 FROM island_asset_refs i WHERE "
    "i.fish=e.fish AND i.request=e.request AND i.scope='turn' AND i.asset='plate') AS plate, "
    "EXISTS(SELECT 1 FROM island_coin_orders c WHERE c.fish=e.fish AND c.turn=e.request) AS daily "
    "FROM island_dsh_effects e WHERE fish=? AND request=?",
    [fish, key],
  );
  if (previous.isEmpty ||
      const {'refused', 'cancelled'}.contains(previous.single['phase'])) {
    return;
  }
  final wire = ids.where((e) => e.$1 == 'wire').toSet();
  if (wire.isNotEmpty && (await _dshLinked(db, fish, wire)).isEmpty) {
    final existing = await db.rawQuery(
      "SELECT 1 FROM island_dsh_ids WHERE fish=? AND request=? AND scope='wire' LIMIT 1",
      [fish, key],
    );
    if (existing.isNotEmpty) return;
  }
  final pending =
      outcome == 'pending' ||
      layers.any((m) => m['receipt_pending'] == true) ||
      _dshPendingCodes.contains(row['code']) ||
      _dshPendingBatch(row);
  final state = row['state'];
  // A quoted price is not a debit. Only a final refusal or an explicit
  // quote without any pending order can release a reservation. A bare ACK
  // or a timeout must keep the original effect until it is reconciled.
  bool paidEvidence(Map part) {
    bool hasValue(String key) =>
        part[key] != null && islandMicros(part[key]) != 0;
    if (part['paid'] == true ||
        hasValue('spent_coin') ||
        hasValue('spent_yuan')) {
      return true;
    }
    // A quoted amount is the proposed price. Reserving it as a debit would
    // consume the sole owner grant before the actual purchase was submitted.
    return islandReceiptStage(part) != '待确认' &&
        (hasValue('amount_coin') || hasValue('amount_yuan'));
  }

  bool populated(Object? value) =>
      value is Map && value.isNotEmpty || value is List && value.isNotEmpty;
  // Some quotes include the number that the final confirmation will use.
  // An explicitly unpaid quote does not indicate an accepted order.
  bool acceptedOrderId(Map part) =>
      part['order_id'] != null &&
      !(part['paid'] == false && islandReceiptStage(part) == '待确认');
  final parts = row['receipts'];
  final noOrdersInParts =
      parts is List &&
      parts.isNotEmpty &&
      parts.every(
        (part) =>
            part is Map &&
            (part['fish_id'] == null || part['fish_id'] == fish) &&
            !acceptedOrderId(part) &&
            !populated(part['order']) &&
            !populated(part['orders']) &&
            part['stale'] != true &&
            part['_staleRead'] != true &&
            part['receipt_pending'] != true &&
            !paidEvidence(part),
      );
  final allRefused =
      noOrdersInParts &&
      parts.every((part) => islandWorldRefused(part) || part['ok'] == false);
  final allQuoted =
      noOrdersInParts &&
      parts.every((part) => islandReceiptStage(part) == '待确认');
  final worldRefused = islandWorldRefused(row) || allRefused;
  final quote =
      !child &&
      (allQuoted ||
          (row['code'] == 'quoted' || state == 'quoted') &&
              islandReceiptStage(row) == '待确认');
  final refused =
      worldRefused ||
      quote ||
      outcome == 'refused' ||
      outcome == 'cancelled' ||
      row['ok'] != true && (state == 'refused' || row['code'] == 'refused');
  final paid = layers.any(paidEvidence);
  final hasOrder =
      acceptedOrderId(row) ||
      [
        'order',
        'photo',
        'media',
        'orders',
        if (!allRefused && !allQuoted) 'receipts',
      ].any((k) => populated(row[k]));
  // Keep the dispatch ref for the quote. Link reusable order/receipt IDs
  // only when the island actually accepts or settles the request.
  if (!quote || pending || paid || hasOrder) {
    await _linkDsh(db, fish, key, ids.where((e) => e.$1 != 'wire'));
    await IslandCoinLedger.linkAsset(db, fish, key, now);
  }
  if (outcome == null && !child && !pending) {
    await _reconcileDshDecision(db, fish, key, row, observedAt: now);
  }
  if (refused &&
      !pending &&
      !paid &&
      !hasOrder &&
      (row['ok'] != true || worldRefused || quote)) {
    // A failed station must not cancel its siblings. Keep the original
    // receipt number, and close only this one route component at zero.
    if (child) {
      final part = _dshLedgerId(row['receipt_id']);
      if (part != null &&
          (await db.rawQuery(
            "SELECT 1 FROM island_coin_orders WHERE fish=? AND turn=? AND kind IN ('route','route_open')",
            [fish, key],
          )).isNotEmpty) {
        await IslandCoinLedger.observe(db, fish, now, {
          'kind': 'purchase',
          'finalState': 'refused',
          'turn': key,
          'receipt': part,
        });
      }
      return;
    }
    await _refuseDsh(
      db,
      fish,
      key,
      outcome == 'cancelled' || quote ? 'cancelled' : 'refused',
      immediate: outcome != null,
    );
    return;
  }
  final confirmed =
      !pending &&
      !refused &&
      row['ok'] != false &&
      (outcome == 'confirmed' ||
          const {'done', 'completed', 'arrived'}.contains(state) ||
          state == 'refunded' ||
          state == 'making' ||
          state == 'finding' ||
          row['code'] == 'done');
  // Prefer the settled total. Only combine itemized amounts from a
  // confirmed registration receipt, never a price preview or a drive.
  final mixed = previous.single['plate'] == 1 && previous.single['daily'] == 1;
  final plateAction = const {
    'isle:build',
    'build',
    'plate',
    'isle:plate',
  }.contains(row['action'] ?? row['do']);
  // The turn total may cover an unrelated meal or media order. In that
  // case the individual receipts below are authoritative for each ledger.
  final combined = mixed && parts is List && parts.isNotEmpty;
  var itemized = false;
  if (confirmed &&
      !combined &&
      previous.single['plate'] == 1 &&
      state != 'refunded' &&
      row['spent_coin'] == null &&
      row['amount_coin'] == null &&
      row['coin'] == null) {
    final settled = islandPlateAmount(row, fish);
    if (settled != null) {
      row['spent_coin'] = settled;
      itemized = true;
    }
  }
  if (confirmed) {
    await db.rawUpdate(
      "UPDATE island_dsh_effects SET phase='confirmed' WHERE fish=? AND request=?",
      [fish, key],
    );
  }
  if (!pending && !refused) {
    // A paid album row can be the only final price of a generated image.
    // A nested party image is not the final price of the whole party.
    final standalone = (await db.rawQuery(
      "SELECT 1 FROM island_dsh_ids WHERE fish=? AND request=? AND scope='standalone'",
      [fish, key],
    )).isNotEmpty;
    if (!combined &&
        (!album ||
            standalone && (row['paid_by'] != null || state == 'refunded'))) {
      final order = row['order'] is Map ? row['order'] as Map : row;
      final option = row['studio'] ?? row['recipe'];
      final fee = standalone && option is Map
          ? option['fee_coin'] ?? option['fee']
          : null;
      final pricedMedia = standalone && state == 'done';
      final completeRefund =
          standalone &&
          state == 'refunded' &&
          row['spent_yuan'] == null &&
          row['spent_coin'] == null;
      final typed = IslandWallet.movement(raw);
      final normalized = IslandWallet.movement({
        ...row,
        'kind': null,
        'data': null,
        'receipt': null,
        'turn_id': key,
        'ref': null,
        if (pricedMedia && row['spent_yuan'] == null)
          'spent_yuan': row['price_yuan'] ?? order['price_yuan'],
        if (pricedMedia && fee != null && row['spent_coin'] == null)
          'spent_coin': fee,
        if (confirmed && state == null) 'state': 'done',
        if (confirmed) 'ok': true,
      });
      final movement = completeRefund
          ? <String, dynamic>{'kind': 'refund', 'finalState': 'refund'}
          : pricedMedia || itemized || state == null && outcome == 'confirmed'
          ? normalized ?? typed
          : typed ?? normalized;
      if (movement != null) {
        await IslandCoinLedger.observe(db, fish, now, {
          ...movement,
          if (mixed && (plateAction || itemized)) 'plateComponent': true,
          'turn': key,
          // An immediate, authenticated reply can report incidental costs
          // without a prior reservation, fish ID or timestamp. Do not infer
          // these for album pages or asynchronous public events.
          if (confirmed && outcome == 'confirmed' && request != null) ...{
            'fish_id': fish,
            if (row['ts'] == null && (movement['at'] ?? 0) == 0)
              'at': now.millisecondsSinceEpoch,
          },
          if (pricedMedia && fee != null) 'additiveYuan': true,
        });
      }
    }
  }
  if (row['receipts'] is List) {
    for (final r in (row['receipts'] as List).whereType<Map>()) {
      await _observeDshReceipt(db, fish, r, now, request: key, child: true);
    }
  }
  if (!pending) {
    await _dshMediaReceipt(
      db,
      fish,
      key,
      row,
      album: album,
      commission: raw['kind'] == 'paint_commission',
      observedAt: now,
    );
  }
}

Future<void> _dshMediaReceipt(
  DatabaseExecutor db,
  String fish,
  String key,
  Map row, {
  required bool album,
  required bool commission,
  required DateTime observedAt,
}) async {
  final slots = (await db.rawQuery(
    "SELECT m.ref,m.category,m.oid,EXISTS(SELECT 1 FROM island_dsh_ids s "
    "WHERE s.fish=i.fish AND s.request=i.request AND s.scope='standalone') AS standalone "
    "FROM island_dsh_ids i "
    "JOIN island_media_requests m ON m.fish=i.fish AND m.ref=i.value "
    "WHERE i.fish=? AND i.request=? AND i.scope='media' ORDER BY i.rowid",
    [fish, key],
  )).toList();
  if (slots.isEmpty) return;
  final originalCount = slots.length;
  final used = <String>{};
  final nested = <Map>[
    for (final field in ['media', 'photo', 'order', 'orders'])
      if (row[field] is Map)
        row[field] as Map
      else if (row[field] is List)
        ...(row[field] as List).whereType<Map>(),
  ];
  for (final order in nested.isEmpty ? [row] : nested) {
    final oid = _dshLedgerId(order['order_id']);
    if (oid != null && used.contains(oid)) continue;
    final payer = order['paid_by'];
    if (order['fish_id'] != null && order['fish_id'] != fish ||
        payer != null && (payer is! Map || payer['fish_id'] != fish) ||
        order['stale'] == true ||
        order['_staleRead'] == true) {
      continue;
    }
    final family = commission
        ? 'paint'
        : _mediaFamily(order['kind']) ??
              _mediaFamily(order['what']) ??
              _mediaFamily(order['action']);
    final matching = slots.where((s) {
      final kind = s['category'];
      if (family != null && family != (kind == 'art' ? 'photo' : kind)) {
        return false;
      }
      if ((order['style'] == 'plain' && kind == 'art') ||
          (order['style'] == 'art' && kind == 'photo')) {
        return false;
      }
      return s['oid'] == null || s['oid'] == oid;
    });
    final assigned = oid == null
        ? null
        : matching.where((s) => s['oid'] == oid).firstOrNull;
    if (assigned == null &&
        matching.length != 1 &&
        nested.length != originalCount) {
      continue;
    }
    final slot = assigned ?? matching.firstOrNull;
    if (slot == null) continue;
    // A trip/party order number belongs to the outing, not its photo.
    if (!album &&
        assigned == null &&
        family == null &&
        slot['standalone'] != 1 &&
        row['media'] == null &&
        row['photo'] == null &&
        order['style'] == null) {
      continue;
    }
    if (nested.isEmpty && family == null && oid == null) continue;
    // A descriptive "what" (e.g. an album caption) is not an order state.
    // The same stage projection drives the activity window and the report.
    final stage = islandReceiptStage(order, immediate: true);
    var phase = switch (stage) {
      '已完成' when order['state'] != null || order['code'] == 'done' => 'done',
      '已退款' => 'refunded',
      '未办成' || '已取消' => 'refused',
      '已受理' || '查找中' || '制作中' || '进行中' => 'making',
      _ when oid != null => 'unknown',
      _ => null,
    };
    if (phase == null) continue;
    if (oid != null) {
      final ids = {('order', oid)};
      final existing = await _dshLinked(db, fish, ids);
      if (existing.any((k) => k != key)) continue;
      await _linkDsh(db, fish, key, ids);
      used.add(oid);
      // A media event can be committed while POST is still returning its
      // order id. Once the ACK binds it, reuse that exact terminal receipt.
      // A late "making" must never strand a finished order or duplicate a
      // story already sent to the owner.
      if (assigned == null && (phase == 'making' || phase == 'unknown')) {
        final first = await db.rawQuery(
          "SELECT r.rid,s.shared FROM receipts r LEFT JOIN island_stories s "
          "ON s.fish=r.fish AND s.rid=r.rid WHERE r.fish=? AND r.rid IN (?,?) "
          "AND r.label='已完成'",
          [fish, 'event:media:$oid', 'event:paint_commission:$oid'],
        );
        if (first.length == 1) {
          phase = 'done';
          await _reconcileDshDecision(db, fish, key, {
            'state': 'done',
            'order_id': oid,
          });
          if ((first.single['shared'] as int? ?? 0) > 0) {
            await db.rawUpdate(
              "UPDATE island_media_reports SET report='sent' "
              "WHERE fish=? AND ref=? AND report='pending'",
              [fish, slot['ref']],
            );
          }
        }
      }
    }
    final ref = slot['ref'] as String;
    await _mediaSettle(
      db,
      fish,
      {...order, 'ref': ref},
      phase,
      ref: ref,
      commission: commission,
      observedAt: observedAt,
      source: album ? _MediaSource.album : _MediaSource.receipt,
    );
    if (oid != null && const {'photo', 'art', 'paint'}.contains(slot['category'])) {
      await _photoShop(db, fish, oid, {
        if (originalCount == 1) ...row,
        ...order,
      });
    }
    slots.remove(slot);
  }
}
