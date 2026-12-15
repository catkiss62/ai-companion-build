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
             COALESCE(m.phase,s.phase) AS phase, h.rowid AS sequence
      FROM island_spend_holds h
      LEFT JOIN island_media_requests m ON m.fish=h.fish AND m.ref=h.turn
      LEFT JOIN island_sprite_orders s ON s.fish=h.fish AND s.ref=h.turn
      WHERE h.fish=? AND h.confirmed=0 AND h.micros>0
        AND (m.phase IN ('unknown','sending','making','done')
          OR s.phase IN ('unknown','sending','accepted'))
      UNION ALL SELECT *, 0 AS sequence FROM (${IslandStore.dshPendingMediaSql})
      ORDER BY day DESC, sequence DESC
    """,
      [b['id'], b['id']],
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
        final request = (await _dshLinked(txn, fish, {
          ('media', ref),
        })).firstOrNull;
        final refs = {
          ref,
          if (request != null)
            for (final id in await txn.rawQuery(
              "SELECT value FROM island_dsh_ids WHERE fish=? AND request=? AND scope='wire'",
              [fish, request],
            ))
              id['value'],
        };
        bool matches(Map row) {
          final id = row[selected.isSprite ? 'receipt_id' : 'order_id'];
          if (row['ref'] != null && !refs.contains(row['ref'])) return false;
          if (oid != null && oid != '' && id != null && id.toString() != oid) {
            return false;
          }
          return refs.contains(row['ref']) ||
              oid != null && oid != '' && id?.toString() == oid;
        }

        if (topic == IslandRead.receipts) {
          for (final row in (result[source] as List).whereType<Map>().where(
            matches,
          )) {
            if (selected.isSprite) {
              await IslandStore.spriteReceipt(txn, fish, row);
            } else {
              if (request != null) {
                await _observeDshReceipt(
                  txn,
                  fish,
                  row,
                  clock(),
                  request: request,
                );
              }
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
        if (request != null) {
          return (await txn.rawQuery(
            "SELECT CASE WHEN phase IN ('reserved','sent') THEN 0 ELSE 1 END AS confirmed, "
            "CASE WHEN phase='done' THEN COALESCE(paid_yuan,paid_coins,0) ELSE 0 END AS micros "
            "FROM island_coin_orders WHERE fish=? AND turn=?",
            [fish, request],
          )).firstOrNull;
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
        return held['micros'] == 0 ? '已核实本单没有费用，预留已释放。' : '已核实本单实付金额，并更新本机账单。';
      }
    }
    return checked ? '还没有匹配的最终结算记录。保留本单记录，未重新下单。' : '暂时无法核实岛服记录。保留原记录，未重新下单。';
  }
}

/// Parse only a complete owner utterance. The private chat router must also
/// establish photo context before a shorthand rating can reach this method.
int? islandPhotoScore(String ownerText) {
  final text = ownerText.trim().replaceAll(RegExp(r'\s+'), '');
  if (text.length > 50) return null;
  final rest = text.replaceFirst(
    RegExp(
      r'^(?:(?:鱼缸岛|鲸鱼岛|岛上)[，,：:]?)?(?:我)?(?:给)?'
      r'(?:(?:鱼缸岛|鲸鱼岛|岛上)(?:的)?)?'
      r'(?:(?:刚刚|刚才|最近|最新|刚)(?:洗好|拍好|拍|出炉)?的?)?'
      r'(?:这张|那张|上一张|最后一张)?(?:照片|合影|合照|普通照|艺术照|岛照|相片)[，,：:]?',
    ),
    '',
  );
  final value = rest.replaceAll('\uFE0F', '');
  if (RegExp(r'^[⭐★🌟]{1,5}$', unicode: true).hasMatch(value)) {
    return value.runes.length;
  }
  final m = RegExp(
    r'^(?:我)?(?:给你?|评|打|评分|打分)?(?:个|：|:)?([1-5一二两三四五])颗?(?:星|分)(?:好评)?[吧啦了哦呀!！。.~～]*$',
  ).firstMatch(value);
  if (m == null) return null;
  const digits = {'一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5};
  return digits[m[1]] ?? int.tryParse(m[1]!);
}

const _islandPhotoCompletion = '岛上照片';

extension IslandOwnerPhotoRating on IslandService {
  /// Ratings do not create an order or consume a weekly slot. Resolve the
  /// latest completed photo at message time, not when the planner finishes.
  Future<String> rateIslandPhoto(
    String nonce,
    String ownerText,
    DateTime messageAt,
    Future<bool> Function() stopped,
  ) async {
    const none = '没核实到最近 30 分钟内完成的岛上照片，未评分。';
    final score = islandPhotoScore(ownerText);
    if (score == null) return '这次没有明确指定一到五星，未评分。';
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    final end = messageAt.millisecondsSinceEpoch;
    final now = clock().millisecondsSinceEpoch;
    final cutoff = now - const Duration(minutes: 30).inMilliseconds;
    if (end > now || end <= cutoff || await stopped()) return none;
    final db = await store.db;
    // Include unidentified orders in the latest-time check, so a newer
    // ambiguous item cannot cause a rating of a different, older order.
    final rows = await db.rawQuery(
      "SELECT i.oid, r.rid, r.at, r.action, m.category, m.state FROM island_album_inbox i "
      "JOIN receipts r ON r.fish=i.fish AND r.rid=i.rid AND r.label='已完成' "
      "LEFT JOIN media_orders m ON m.fish=i.fish AND m.oid=i.oid "
      "WHERE i.fish=? AND i.rid LIKE 'event:media:%' AND r.at>? AND r.at<=? "
      "AND (m.category IS NULL OR m.category NOT IN ('song','paint')) "
      "ORDER BY r.at DESC LIMIT 2",
      [fish, cutoff, end],
    );
    if (rows.isEmpty) return none;
    final photo = rows.first;
    final order = photo['oid'];
    final verified =
        photo['action'] == _islandPhotoCompletion &&
        (photo['state'] == null || photo['state'] == 'done');
    final knownOrder =
        photo['state'] == 'done' &&
        const {'photo', 'photo_unspecified', 'art'}.contains(photo['category']);
    if (!_mediaId(order) ||
        photo['rid'] != 'event:media:$order' ||
        !(verified || knownOrder) ||
        rows.length > 1 && rows[1]['at'] == photo['at'] ||
        await stopped() ||
        !await activeBinding(nonce)) {
      return none;
    }
    try {
      final call = await _dshStart(nonce, stopped);
      call
        ..owner = true
        ..writes = true
        ..effect = 'rating:$order:$score:${messageAt.millisecondsSinceEpoch}';
      final ack = _dshMap(
        await call.send('photoRate', {
          'orderId': order,
          'score': score,
          'context': {'owner': true},
        }),
      );
      if (!call.confirmed && !call.refused) return '待核对照片评分结果。';
      if (await stopped() || !await activeBinding(nonce)) return '待核对照片评分结果。';
      if (ack['ok'] == false) return '岛服未接受本次评分。';
      if (ack['ok'] != true ||
          ack['score'] != null && ack['score'] != score ||
          ack['fish_id'] != null && ack['fish_id'] != fish ||
          ack['order_id'] != null && ack['order_id'] != order ||
          ack['_staleRead'] == true) {
        return '待核对照片评分结果。';
      }
      await store.decision(
        fish,
        'rating:$order',
        clock(),
        '岛上照片评分',
        '岛服确认已按主人要求给照片评 $score 星。',
        state: '已完成',
      );
      return '岛服确认已给最近的岛上照片评 $score 星。';
    } on IslandError catch (e) {
      if (e.status == 404) return '岛服暂未开放照片评分。';
      return '待核对照片评分结果，未重复提交。';
    } catch (_) {
      return '待核对照片评分结果，未重复提交。';
    }
  }
}
