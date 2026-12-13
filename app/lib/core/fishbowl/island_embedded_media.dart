part of 'island_service.dart';

// Photos attached to an outing or a new post, and orders made during a visit,
// are submitted in the turn itself. Its coin ledger owns the entire debit.
// The media reservation below counts only generation slots; it must never
// create another order, another hold, or a second /photo request.
String _embeddedRef(String id) =>
    'em_${const Uuid().v5(Namespace.url.value, 'embedded:$id').replaceAll('-', '')}';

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
          ![
            'kind',
            'action',
            'what',
          ].any((k) => _mediaFamily(row[k]) != null))) {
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
