part of 'island_service.dart';

/// Order identifiers stay on the device. This view never contains free text
/// from an order, credentials or a media URL.
class IslandPendingOrder {
  const IslandPendingOrder({
    required this.ref,
    required this.label,
    required this.day,
    required this.heldMicros,
    required this.orderId,
    required this.status,
    required this.isSprite,
  });

  final String ref, label, day, orderId, status;
  final int heldMicros;
  final bool isSprite;
  bool get hasOrderId => orderId.isNotEmpty;
}

extension IslandMediaReview on IslandService {
  Future<List<IslandPendingOrder>> pendingMediaOrders(String nonce) async {
    final b = await _require(nonce);
    final rows = await (await store.db).rawQuery(
      """
      SELECT h.turn, h.day, h.micros, m.category, m.oid, s.receipt,
             COALESCE(m.phase,s.phase) AS phase
      FROM island_spend_holds h
      LEFT JOIN island_media_requests m ON m.fish=h.fish AND m.ref=h.turn
      LEFT JOIN island_sprite_orders s ON s.fish=h.fish AND s.ref=h.turn
      WHERE h.fish=? AND h.confirmed=0 AND h.micros>0
        AND (m.phase IN ('unknown','sending','making','done')
          OR s.phase IN ('unknown','sending','accepted'))
      ORDER BY h.day DESC, h.rowid DESC
    """,
      [b['id']],
    );
    if (!await activeBinding(nonce)) return [];
    return rows.map((row) {
      final sprite = row['category'] == null;
      final id = (sprite ? row['receipt'] : row['oid']) as String? ?? '';
      return IslandPendingOrder(
        ref: row['turn'] as String,
        label: sprite ? '地图立绘' : islandQuotaLabels[row['category']] ?? '岛上订单',
        day: row['day'] as String,
        heldMicros: row['micros'] as int,
        isSprite: sprite,
        orderId: id,
        status: switch (row['phase']) {
          'done' => '已完成，待核实实付金额',
          'making' || 'accepted' => '已受理，等待结算',
          _ => id.isEmpty ? '提交结果未知，等待匹配原单号' : '提交结果待核实',
        },
      );
    }).toList();
  }

  /// Read only on the server. An ambiguous POST may have been accepted.
  /// A similar title, amount or timestamp cannot prove that it was this order.
  Future<String> recheckMediaOrder(String nonce, String ref) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String, token = b['token'] as String;
    final epoch = (await store.profile(fish))['epoch'];
    final selected = (await pendingMediaOrders(
      nonce,
    )).where((r) => r.ref == ref).firstOrNull;
    if (selected == null) return '这笔订单当前没有待核实的预留。';
    final db = await store.db;
    var checked = false;
    for (final topic in [
      IslandRead.receipts,
      if (!selected.isSprite) IslandRead.album,
    ]) {
      if (!await activeBinding(nonce)) return '绑定已变化，已停止核对。';
      final Map result;
      try {
        result = topic == IslandRead.album
            ? await _readIslandAlbum(fish, token)
            : await _readIslandReceipts(fish, token);
      } on IslandError {
        continue;
      }
      if (result['_staleRead'] == true ||
          result['ok'] == false ||
          !_mediaCny(result) ||
          result['fish_id'] != null && result['fish_id'] != fish) {
        continue;
      }
      if (!await activeBinding(nonce)) return '绑定已变化，已停止核对。';
      final source = topic == IslandRead.receipts ? 'receipts' : 'items';
      if (result[source] is! List) continue;
      checked = true;
      final held = await db.transaction((txn) async {
        final owner = await txn.query(
          'fish',
          columns: ['id'],
          where: 'id=? AND epoch=? AND enabled=1',
          whereArgs: [fish, epoch],
        );
        if (owner.isEmpty) return null;
        final order = await txn.query(
          selected.isSprite ? 'island_sprite_orders' : 'island_media_requests',
          columns: [selected.isSprite ? 'receipt' : 'oid'],
          where: 'fish=? AND ref=?',
          whereArgs: [fish, ref],
        );
        if (order.isEmpty) return null;
        final oid = order.single.values.single;
        bool matches(Map row) {
          final id = row[selected.isSprite ? 'receipt_id' : 'order_id'];
          if (row['ref'] != null && row['ref'] != ref) return false;
          if (oid != null && oid != '' && id != null && id.toString() != oid) {
            return false;
          }
          return row['ref'] == ref ||
              oid != null && oid != '' && id?.toString() == oid;
        }

        if (topic == IslandRead.receipts) {
          for (final row in (result[source] as List).whereType<Map>().where(
            matches,
          )) {
            if (selected.isSprite) {
              await IslandStore.spriteReceipt(txn, fish, row);
            } else {
              await recordIslandMediaReceipt(txn, fish, row);
            }
          }
        } else {
          await settleIslandMedia(txn, fish, {
            for (final section in ['items', 'making', 'given_back'])
              if (result[section] is List)
                section: (result[section] as List)
                    .whereType<Map>()
                    .where(matches)
                    .toList(),
          });
        }
        return (await txn.query(
          'island_spend_holds',
          columns: ['confirmed', 'micros'],
          where: 'fish=? AND turn=?',
          whereArgs: [fish, ref],
        )).firstOrNull;
      });
      if (held == null || !await activeBinding(nonce)) return '岛上状态已变化，已停止核对。';
      if (held['confirmed'] == 1) {
        return held['micros'] == 0 ? '已核实本单没有费用，预留已释放。' : '已核实本单实付金额，并更新本机预算。';
      }
    }
    return checked ? '还没有匹配的最终结算记录。保留本单额度，未重新下单。' : '暂时无法核实岛服记录。保留原额度，未重新下单。';
  }
}
