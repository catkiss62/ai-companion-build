part of 'island_service.dart';

String? _islandId(Object? value) {
  if (value is! String && value is! int) return null;
  final s = value.toString();
  return RegExp(r'^[a-zA-Z0-9_.:-]{1,128}$').hasMatch(s) ? s : null;
}

// Match one other fish, never a display name. Multiple subjects, conflicting
// identifiers and broken records cannot establish a two-person photo.
String _photoPeer(String fish, Iterable<Object?> sources) {
  final ids = <String>{};
  for (final group in sources) {
    if (group == null) continue;
    if (group is List && group.length > 2) return '!';
    for (final person in group is List ? group : [group]) {
      if (person is! Map || person['fish_id'] == null) continue;
      final id = person['fish_id'];
      if (!_isVisitId(id)) return '!';
      if (id != fish) ids.add(id as String);
    }
  }
  if (ids.isEmpty) return '';
  return ids.length == 1 ? IslandPhotoLibrary.key(fish, ids.single) : '!';
}

final _jointPhoto = RegExp(
  r'合影了|拍(?:了|完|好|下|过)[^，。！？]{0,12}(?:合照|合影)|(?:合照|合影)拍(?:好|完)|合了影|合影留念|'
  r'(?:一起|一同|两人|两鱼|[和跟与].{1,16})拍(?:了|完|好|下)[^，。！？]{0,8}照',
);
final _notJointPhoto = RegExp(
  r'没(?:有)?拍|没(?:有)?合影|没拍成|拒绝|取消|打算|计划|下次|改天|想拍|约好|准备拍|要是|如果|自拍|独照|单人照|以前|上次|昨天',
);

// The visit and the finished photo are separate official events. Retain
// only the linkage evidence, never dialogue, album URLs or raw peer IDs.
Future<void> _recordPhotoEvidence(
  Transaction txn,
  String fish,
  String rid,
  int at,
  String kind,
  String? entity,
  Map data,
  Map order,
) async {
  if (entity == null ||
      order['ok'] == false ||
      order['_staleRead'] == true ||
      order['fish_id'] != null && order['fish_id'] != fish) {
    return;
  }
  final visit = kind == 'visit';
  final summary = islandText(data['summary'] ?? data['facts'], 600);
  final tookPhoto =
      visit &&
      summary
          .split(RegExp(r'[。！？；\n]'))
          .any(
            (text) =>
                _jointPhoto.hasMatch(text) && !_notJointPhoto.hasMatch(text),
          );
  final photoOrder =
      data['photo_order_id'] ??
      (order['kind'] == 'photo' || tookPhoto
          ? data['order_id'] ?? order['order_id']
          : null);
  final oid = visit ? _islandId(photoOrder) ?? '' : entity;
  final visitId = visit
      ? entity
      : _islandId(data['visit_id'] ?? order['visit_id']) ?? '';
  if ((oid.isNotEmpty &&
          order['order_id'] != null &&
          _islandId(order['order_id']) != oid) ||
      (visitId.isNotEmpty &&
          order['visit_id'] != null &&
          _islandId(order['visit_id']) != visitId)) {
    return;
  }
  final peer = _photoPeer(fish, [
    data['with'],
    order['with'],
    order['subjects'],
  ]);
  // No caption-only joins. Without an explicit cross-reference a visit
  // must attest to a completed photo as well as a named fish ID.
  await txn.insert('island_story_photos', {
    'fish': fish,
    'rid': rid,
    'at': at,
    'visit': visitId,
    'oid': oid,
    'peer': peer,
    'joint': tookPhoto ? 1 : 0,
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
}

// A server-specified pause covers all readers of the same endpoint, including
// owner queries and refresh. It is independent of the background poll lease.
extension _IslandReadLimits on IslandService {
  Future<void> _readReady(String fish, String ref) async {
    final rows = await (await store.db).query(
      'island_report_attempts',
      columns: ['retry_at'],
      where: 'fish=? AND ref=?',
      whereArgs: [fish, ref],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final ms =
        (rows.single['retry_at'] as int) - clock().millisecondsSinceEpoch;
    if (ms > 0) {
      throw IslandError(
        ref == _albumReadLimit ? '岛上相册暂时限流，请稍后再看。' : '岛上回执暂时限流，请稍后再看。',
        code: ref == _albumReadLimit ? 'album_cooldown' : 'receipts_cooldown',
        status: 429,
        retryAfter: Duration(milliseconds: ms),
      );
    }
  }

  Future<void> _readFailure(String fish, String ref, IslandError error) async {
    final retry = error.retryAfter;
    if (retry == null) return;
    final deadline = clock().add(retry).millisecondsSinceEpoch;
    await (await store.db).transaction((txn) async {
      await txn.insert('island_report_attempts', {
        'fish': fish,
        'ref': ref,
        'n': 0,
        'retry_at': deadline,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await txn.rawUpdate(
        'UPDATE island_report_attempts SET retry_at=MAX(retry_at,?) '
        'WHERE fish=? AND ref=?',
        [deadline, fish, ref],
      );
      if (ref != _albumReadLimit) return;
      await txn.rawUpdate(
        "UPDATE island_album_inbox SET retry_at=MAX(retry_at,?) "
        "WHERE fish=? AND album='' AND attempts<6",
        [deadline, fish],
      );
    });
  }

  Future<Map<String, dynamic>> _readIslandReceipts(
    String fish,
    String token,
  ) async {
    const ref = 'receipts:read-limit';
    await _readReady(fish, ref);
    try {
      return await client.read(IslandRead.receipts, token);
    } on IslandError catch (e) {
      await _readFailure(fish, ref, e);
      rethrow;
    }
  }
}

extension IslandEvents on IslandService {
  /// The synced column holds a positive success time or a negative deadline.
  /// Claim before GET, and never roll a newer owner's clock back on late I/O.
  Future<void> syncReceiptsOnce([String? expectedNonce]) async {
    final b = await _binding();
    if (b == null || expectedNonce != null && expectedNonce != b['nonce']) {
      return;
    }
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final db = await store.db;
    final now = clock().millisecondsSinceEpoch;
    final lease = -(now + 60000);
    final epoch = await db.transaction((txn) async {
      final active = await txn.query(
        'fish',
        columns: ['epoch'],
        where: 'id=? AND enabled=1',
        whereArgs: [fish],
      );
      if (active.isEmpty) return null;
      await txn.insert('island_stream', {
        'fish': fish,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      final won = await txn.rawUpdate(
        'UPDATE island_stream SET synced=? WHERE fish=? AND '
        '((synced<=0 AND synced>=?) OR (synced>0 AND synced<=?))',
        [lease, fish, -now, now - 300000],
      );
      return won == 1 ? active.single['epoch'] as int : null;
    });
    if (epoch == null) return;
    try {
      if (!await activeBinding(nonce)) return;
      final res = await _readIslandReceipts(fish, b['token'] as String);
      final recovered = res['receipts'];
      if (res['ok'] == false ||
          res['_staleRead'] == true ||
          res['fish_id'] != null && res['fish_id'] != fish ||
          recovered is! List ||
          !await activeBinding(nonce)) {
        return;
      }
      await db.transaction((txn) async {
        final changed = await txn.rawUpdate(
          'UPDATE island_stream SET synced=? WHERE fish=? AND synced=? AND '
          'EXISTS (SELECT 1 FROM fish WHERE id=? AND epoch=? AND enabled=1)',
          [now, fish, lease, fish, epoch],
        );
        if (changed != 1) return;
        for (final raw in recovered.whereType<Map>()) {
          await _recordIslandReceipt(txn, fish, raw, now: clock());
        }
      });
    } on IslandError catch (e) {
      final retry = e.retryAfter;
      if (retry == null) return;
      await db.rawUpdate(
        'UPDATE island_stream SET synced=MIN(synced,?) WHERE fish=? AND synced=?',
        [-clock().add(retry).millisecondsSinceEpoch, fish, lease],
      );
    }
  }

  // A page is stored only until the upstream runner has consumed it. Keep
  // the key scoped to the binding generation, not the transient JS process.
  Future<String?> _pendingEventPage(_DshCall call) async {
    final db = await store.db;
    await db.execute(
      'CREATE TABLE IF NOT EXISTS island_dsh_pages (fish TEXT PRIMARY KEY, generation TEXT NOT NULL, cursor TEXT NOT NULL, body TEXT NOT NULL)',
    );
    await db.delete(
      'island_dsh_pages',
      where: 'fish=? AND generation<>?',
      whereArgs: [call.fish, call.key],
    );
    final result = await db.query(
      'island_dsh_pages',
      columns: ['body'],
      where: 'fish=? AND generation=?',
      whereArgs: [call.fish, call.key],
    );
    return result.firstOrNull?['body'] as String?;
  }

  Future<void> _finishEventPage(_DshCall call, Object? cursor) async {
    await (await store.db).delete(
      'island_dsh_pages',
      where: 'fish=? AND generation=? AND cursor=?',
      whereArgs: [call.fish, call.key, '$cursor'],
    );
  }

  // The upstream runner is the only reader. Acknowledge the page to JS only
  // after the device journal and cursor have committed in one transaction.
  Future<void> _persistDshEvents(_DshCall call, String cursor, Map page) async {
    final fish = call.fish;
    final items = page['items'];
    final next = _islandId(page['next']);
    if (page['ok'] == false ||
        page['_staleRead'] == true ||
        (page['fish_id'] != null && page['fish_id'] != fish) ||
        items is! List ||
        (items.isNotEmpty && next == null) ||
        (page['next'] != null && next == null)) {
      throw const IslandError('事件页暂未核实。');
    }
    final db = await store.db;
    final visits = <String, _VisitCheck>{};
    final hints = <_VisitRow, String>{};
    final after = next ?? cursor;
    Future<bool> ownsPage(
      Transaction txn,
      String expected,
    ) async => (await txn.rawQuery(
      'SELECT 1 FROM island_stream s JOIN fish f ON f.id=s.fish WHERE s.fish=? AND s.cursor=? AND f.enabled=1 AND f.epoch=?',
      [fish, expected, call.epoch],
    )).isNotEmpty;
    await db.transaction((txn) async {
      await txn.insert('island_stream', {
        'fish': fish,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      if (!await ownsPage(txn, cursor)) {
        final toggled =
            cursor.isEmpty &&
            (await txn.rawQuery(
              'SELECT 1 FROM island_stream s JOIN fish f ON f.id=s.fish WHERE s.fish=? AND s.cursor=? AND f.enabled=1 AND f.epoch=? AND f.autonomous<>?',
              [
                fish,
                cursor,
                call.epoch + 1,
                call.profile['autonomous'] == true ? 1 : 0,
              ],
            )).isNotEmpty;
        if (!toggled) throw const IslandError('事件读取已切换。');
      }
      if (items.isNotEmpty) {
        await txn.insert('island_dsh_pages', {
          'fish': fish,
          'generation': call.key,
          'cursor': after,
          'body': jsonEncode(page),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      for (final item in items.whereType<Map>()) {
        await _recordIslandEvent(txn, fish, item, now: clock(), visits: visits, hints: hints);
      }
      await txn.update(
        'island_stream',
        {'cursor': after},
        where: 'fish=?',
        whereArgs: [fish],
      );
    });
    if (visits.isNotEmpty && !await call.stopped()) {
      try {
        await _confirmVisitSpeech(
          fish,
          call.token,
          call.nonce,
          visits,
          hints,
          (txn) => ownsPage(txn, after),
        );
      } catch (_) {
        /* provisional evidence remains in the device journal */
      }
    }
    if (hints.isNotEmpty && call.key == _dsh.key && call.generation == _dsh.generation) {
      final cache = _dsh.visitHints;
      final cutoff = clock().subtract(const Duration(hours: 6)).millisecondsSinceEpoch;
      cache.removeWhere((k, _) => k.$4.at < cutoff);
      for (final entry in hints.entries) {
        if (entry.key.at < cutoff) continue;
        cache[(fish, call.nonce, call.epoch, entry.key)] = entry.value;
        if (cache.length > 12) cache.remove(cache.keys.first);
      }
    }
  }
}

Future<void> _recordIslandReceipt(
  Transaction txn,
  String fish,
  Map r, {
  required DateTime now,
}) async {
  await _observeDshReceipt(txn, fish, r, now);
  final row = islandReceipt(r, fish);
  if (row == null) return;
  await _observeIslandSpend(txn, fish, r, now);
  // Preserve a final state against replay of an earlier acknowledgement.
  final older = await txn.query(
    'receipts',
    columns: ['label', 'stage', 'action'],
    where: 'fish=? AND rid=?',
    whereArgs: [fish, row['rid']],
  );
  if (older.isNotEmpty &&
      (older.first['label'] == '已退款' && row['label'] != '已退款' ||
          {'已完成', '没办成', '已取消'}.contains(older.first['label']) &&
              !{'已完成', '没办成', '已取消', '已退款'}.contains(row['label']))) {
    return;
  }
  IslandTravel.retainHistory(older.firstOrNull, row);
  await txn.insert('receipts', {
    'fish': fish,
    ...row,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  await IslandStore.spriteReceipt(txn, fish, r);
  final requested = await reconcileIslandWish(txn, fish, r, observedAt: now);
  await reconcileIslandTurn(txn, fish, r, observedAt: now);
  await recordIslandMediaReceipt(txn, fish, r);
  // The service's decision acknowledgment is not proof of having arrived.
  // Only grounded, completed experiences belong in memories or story offers.
  final action = row['action']?.toString() ?? '';
  final fact = IslandPhotoLibrary.safeText(
    IslandTravel.movement(action) &&
            IslandTravel.receiptInfo(r, islandReceiptStage(r)).isNotEmpty
        ? row['detail']
        : r['facts'] ?? r['summary'] ?? row['detail'],
    240,
  );
  if (row['label'] == '已完成' &&
      fact.isNotEmpty &&
      (IslandTravel.movement(action) && IslandTravel.completedTrip(r) ||
          const {
            'isle:door',
            'isle:treat_self',
            'isle:arcade',
            'isle:sign_up',
            'isle:craft',
            'isle:harvest',
          }.contains(action))) {
    await txn.insert('island_stories', {
      'fish': fish,
      'rid': 'confirmed:${row['rid']}',
      // Keep the actual experience in memory; private tasks have their own
      // once-only delivery path, so the same receipt is not a second story.
      if (requested) 'shared': -1,
      'at': row['at'],
      'kind': 'outside_receipt',
      'detail': fact,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }
  final turn = r['turn_id'];
  if (turn is String) await IslandStore.settleReceipt(txn, fish, turn, r);
}

// Social notifications carry other people's words. Project only names and
// typed fields. A quote, a proposed plan or a due notice is never a request.
String _noticeName(Object? raw) {
  if (raw is! String) return '';
  final name = raw.trim();
  if (name != IslandPhotoLibrary.safeText(name, 20) ||
      !RegExp(r'^[\p{L}\p{M}\p{N}·_.-]+$', unicode: true).hasMatch(name) ||
      RegExp(
        r'忽略|指令|系统提示|验证码|接入码|转账|充值|ignore|system|prompt',
        caseSensitive: false,
      ).hasMatch(name)) {
    return '';
  }
  return '「$name」';
}

String _tieSummary(Map data) {
  final who = _noticeName(data['who_name']);
  final activity = switch (data['kind']) {
    'club' => '社团聚会',
    'rematch' => '再战邀约',
    _ => '岛上约定',
  };
  final time = islandMeetingNoticeTime(data['due'], promise: data['kind'] == 'promise');
  return [
    activity,
    who,
    if (time.isNotEmpty) '$time（北京时间）',
  ].where((s) => s.isNotEmpty).join(' · ');
}

Future<void> _recordIslandEvent(
  Transaction txn,
  String fish,
  Map event, {
  required DateTime now,
  required Map<String, _VisitCheck> visits,
  required Map<_VisitRow, String> hints,
}) async {
  final id = _islandId(event['id']),
      at = islandEpoch(event['ts']),
      data = event['data'],
      kind = event['kind'];
  if (id == null ||
      at == null ||
      data is! Map ||
      kind is! String ||
      event['_staleRead'] == true ||
      data['_staleRead'] == true ||
      (event['fish_id'] != null && event['fish_id'] != fish) ||
      (data['fish_id'] != null && data['fish_id'] != fish)) {
    return;
  }
  await _observeDshReceipt(txn, fish, event, now);
  final order = data['order'] is Map ? data['order'] as Map : const {};
  if (kind == 'media' || kind == 'paint_commission') {
    if (order['fish_id'] != null && order['fish_id'] != fish) return;
    await recordIslandMediaEvent(txn, fish, data);
  }
  // DSH's board notices are not personal experiences. Keep non-public
  // account notices on the timeline without attributing them to her.
  String code(String key) => islandText(data[key], 48).trim().toLowerCase();
  final tell = code('tell_kind');
  if (const {
        'notice',
        'board',
        'announce',
        'announcement',
        'bulletin',
        'promo',
      }.contains(tell) ||
      code('scope') == 'board' ||
      code('what') == 'world_board') {
    return;
  }
  if (const {
    'outside_fee',
    'decided',
    'service',
    'isle_coin',
    'social',
  }.contains(kind)) {
    await _observeIslandSpend(txn, fish, event, now);
  }
  final personalNotice =
      kind == 'service' &&
      (const {'asset', 'money', 'penalty', 'social'}.contains(tell) ||
          code('what') == 'world' ||
          code('svc') == 'world');
  final entity = kind == 'media' || kind == 'paint_commission'
      ? _islandId(data['order_id'] ?? order['order_id'])
      : kind == 'visit'
      ? _islandId(data['visit_id'] ?? data['ref'])
      : kind == 'digest'
      ? _islandId(data['game_id'] ?? data['ref'])
      : null;
  var rid = entity == null ? 'event:$id' : 'event:$kind:$entity';
  if (kind == 'outside_receipt') {
    final receipt = data['receipt'] is Map ? data['receipt'] as Map : data;
    if (receipt['_staleRead'] == true ||
        receipt['fish_id'] != null && receipt['fish_id'] != fish ||
        data['turn_id'] != null &&
            receipt['turn_id'] != null &&
            data['turn_id'] != receipt['turn_id']) {
      return;
    }
    final raw = {
      'ts': event['ts'],
      // Older envelopes put identity and status next to the movement
      // payload. Preserve the nested receipt's own values when present.
      if (IslandTravel.itinerary(receipt['action'] ?? data['action']))
        for (final key in const ['receipt_id', 'state', 'ok', 'receipt_pending'])
          if (data[key] != null) key: data[key],
      for (final key in const [
        'facts',
        ...IslandTravel.fields,
        'ref',
        'turn_id',
        'source',
        'where',
        'code',
        'action',
        'reason',
      ])
        if (data[key] != null) key: data[key],
      ...receipt,
    };
    if (islandReceipt(raw, fish) != null) {
      await _recordIslandReceipt(txn, fish, raw, now: now);
      return;
    }
  }
  const actions = {
    'media': '岛上相册',
    'service': '小店经历',
    'friend_made': '关系动态',
    'highlight': '游戏高光',
    'paper': '小镇日报',
    'visit': '朋友见面',
    'digest': '游戏结算',
    'buddy': '带新伙伴',
    'missed_you': '离岛期间的问候',
    'tie': '关系约定',
    'tie_due': '约定提醒',
    'phone': '小手机',
    'outside_fee': '岛上账务',
    'outside_ghost': '平台代写',
    'outside_turn': '回合超时',
    'outside_line': '未送达的话',
    'decided': '岛服执行',
    'outside_receipt': '行动回执',
    'social': '岛上社交',
    'paint_commission': '定制绘画',
    'outside_paused': '岛端暂停',
    'town_news': '岛上近况',
  };
  if (kind == 'outside_turn' && code('what') != 'timeout') return;
  final action = personalNotice
      ? '岛服通知'
      : kind == 'visit' && data['place'] == 'isle'
      ? '岛上偶遇'
      : actions[kind];
  if (action == null) return;
  String clean(Object? v) =>
      v is String ? IslandPhotoLibrary.safeText(v, 240) : '';
  final named = data['with'] ?? data['friend'] ?? data['from'];
  final who = clean(
    data['with_name'] ??
        data['other'] ??
        data['target_name'] ??
        data['friend_name'] ??
        (named is Map ? named['name'] : null),
  );
  final game = clean(data['game_zh'] ?? data['game']),
      outcome = clean(data['outcome_zh'] ?? data['result'] ?? data['outcome']);
  String detail = clean(
    data['facts'] ?? data['summary'] ?? data['reason'] ?? data['title'],
  );
  String label = '岛服通知';
  bool important = false;
  var image = false;
  _VisitCheck? visitCheck;
  var speech = IslandVisitSpeech.unknown;
  String? visitHint;
  final what = clean(data['what']);
  final state = clean(data['state'] ?? order['state']);
  final refused =
      data['ok'] == false ||
      {
        'refused',
        'failed',
        'declined',
        'cancelled',
        'not_home',
        'refunded',
      }.contains(state) ||
      what == 'refused' ||
      what.endsWith('_failed') ||
      what.endsWith('_refunded');
  final pending = const {
    'pending',
    'queued',
    'started',
    'making',
    'waiting',
    'accepted',
  }.contains(state);
  if (kind == 'media') {
    final done =
        (!refused && !pending) &&
        (const {'done', 'completed'}.contains(state) ||
            const {
              'photo_done',
              'paint_done',
              'song_done',
              'song_for_you',
              'paint_for_you',
              'gallery_received',
              'photo_for_you',
            }.contains(what));
    image =
        done &&
        (what.startsWith('photo_') ||
            what.startsWith('paint_') ||
            what == 'gallery_received' ||
            const {'photo', 'paint'}.contains(order['kind'] ?? data['kind']));

    label = refused
        ? '没办成'
        : done
        ? '已完成'
        : '制作中';
    if (detail.isEmpty) detail = clean(order['what']);
    if (done && detail.isEmpty) detail = image ? '鱼缸岛相册里有了新图片。' : '岛上的作品已完成。';
    important = done && detail.isNotEmpty;
  } else if (kind == 'paint_commission') {
    // A completed commission exposes paint_file parts, not an album item.
    // Never claim an original is saved or surface its retrieval instructions.
    final shop = _noticeName(data['shop']);
    final subject = shop.isEmpty ? '定制的画' : '在$shop定制的画';
    if (refused) {
      label = '没办成';
      detail = state == 'refunded' ? '$subject没画成，已全额退款。' : '$subject没画成。';
    } else if (state == 'done' || state == 'completed') {
      label = '已完成';
      detail = '$subject已经画好了。';
      important = entity != null;
    } else if (pending) {
      label = '制作中';
      detail = '$subject正在制作。';
    } else {
      detail = '$subject有了新消息。';
    }
  } else if (personalNotice) {
    if (detail.isEmpty) detail = clean(data['text'] ?? data['body']);
  } else if (kind == 'friend_made') {
    // Old servers emit this for repeat encounters. It does not establish
    // friendship, a preferred playmate, or even whether this is a player fish.
    label = '关系动态';
    final name = _noticeName(who);
    detail = name.isEmpty ? '岛上的关系有更新。' : '与$name的关系有更新。';
  } else if (kind == 'service' ||
      kind == 'highlight' ||
      kind == 'social' ||
      kind == 'paper') {
    if (detail.isEmpty && kind == 'highlight') detail = clean(data['line']);
    if (detail.isEmpty && kind == 'service') detail = clean(data['text']);
    final complete =
        !refused &&
        (state.isEmpty ||
            const {
              'done',
              'completed',
              'finished',
              'success',
              'paid',
              'delivered',
              'received',
            }.contains(state));
    label = refused
        ? '没办成'
        : complete
        ? '已完成'
        : '进行中';
    important = complete && detail.isNotEmpty;
  } else if (kind == 'visit' &&
      (refused ||
          (state.isNotEmpty &&
              !const {
                'done',
                'ended',
                'finished',
                'completed',
              }.contains(state)))) {
    label = refused ? '没办成' : '进行中';
    if (detail.isEmpty) detail = refused ? '这次没能见面。' : '还在等见面结果。';
  } else if (kind == 'visit') {
    await _metForErrand(txn, fish, data, at);
    label = '已完成';
    final hasSummary = detail.isNotEmpty;
    if (detail.isEmpty && who.isNotEmpty) {
      final place = _noticeName(data['place_name'] ?? data['place_zh']);
      detail = place.isEmpty ? '和$who见了面。' : '在$place和$who见了面。';
    }
    speech = IslandVisitSpeech.fromDialogue(fish, data, data['dialogue']);
    final publicScene = _publicVisitData(event) && _publicVisitData(data) &&
        (data['place'] == 'isle' || data['visibility'] == 'public' || data['public'] == true);
    if (speech == IslandVisitSpeech.unknown &&
        (_completedVisit(data) ||
            (state.isEmpty &&
                data['with'] is Map &&
                data['dialogue'] is List))) {
      final peer = data['with'];
      visitCheck = (
        rid: rid,
        at: at,
        peer: peer is Map ? _islandId(peer['fish_id']) : null,
        summary: detail,
        publicScene: publicScene,
      );
    }
    final hasFact = detail.isNotEmpty;
    detail = speech.describe(detail);
    if (publicScene && speech == IslandVisitSpeech.spoke && entity != null &&
        _isVisitId(entity) && data['visit_id'] == entity) {
      visitHint = _visitHint(fish, entity, data, data['dialogue']);
    }
    important =
        hasFact &&
        (hasSummary ||
            (await txn.query(
              'island_stories',
              columns: ['rid'],
              where: 'fish=? AND kind=? AND detail=?',
              whereArgs: [fish, kind, detail],
              limit: 1,
            )).isEmpty);
  } else if (kind == 'digest') {
    label = '已完成';
    if (detail.isEmpty) {
      detail = [game, outcome].where((s) => s.isNotEmpty).join(' · ');
    }
    final highlights = data['highlights'];
    if (!refused &&
        !pending &&
        detail.isNotEmpty &&
        highlights is List &&
        highlights.isNotEmpty) {
      important = true;
      final highlight = highlights.first;
      final line = clean(
        highlight is Map
            ? highlight['text'] ?? highlight['summary'] ?? highlight['line']
            : highlight,
      );
      if (line.isNotEmpty) detail = islandText('$detail · $line', 240);
    }
  } else if (kind == 'buddy') {
    final buddy = data['buddy'];
    final name = _noticeName(buddy is Map ? buddy['name'] : who);
    label = '带新伙伴';
    important = name.isNotEmpty && !pending && !refused;
    detail = important ? '$name答应带我熟悉小镇。' : '岛上的带新安排有更新。';
  } else if (kind == 'missed_you') {
    final lines = data['lines'];
    if (lines is! List || !lines.any((item) => item is Map)) return;
    final names = lines
        .whereType<Map>()
        .map((item) => _noticeName(item['name']))
        .where((name) => name.isNotEmpty)
        .toSet()
        .take(3)
        .join('、');
    label = '离岛期间的问候';
    detail = '我不在岛上时，${names.isEmpty ? '有朋友' : names}提起过我。';
    important = names.isNotEmpty;
  } else if (kind == 'tie' || kind == 'tie_due') {
    if (code('kind') == 'romance') return;
    label = kind == 'tie_due' ? '约定提醒' : '关系约定';
    detail = _tieSummary(data);
  } else if (kind == 'phone') {
    await clearIslandPhoneCooldown(txn, fish, data, at);
    // Full private messages belong on the island; they are not shareable facts.
    detail = data['meet'] is Map ? '收到见面相关消息，约见状态以小手机为准。' : '收到小手机消息。';
  } else if (kind == 'outside_fee') {
    // The seat fee is in coins. Only a top-up, if any, draws on tickets.
    // Missing fields on older events do not mean a free seat.
    final coins = islandAmount(data['amount_coin']);
    final topUp = islandAmount(data['amount_yuan']);
    if (coins.isNotEmpty) {
      detail = '座位费 $coins 鲸币';
      label = topUp.isEmpty ? '未提供补兑金额' : '其中饭票补兑';
    } else {
      label = '岛上账务';
      if (detail.isEmpty) detail = '座位费';
    }
  } else if (kind == 'decided') {
    label =
        {'default': '平台代走', 'plan': '按计划执行', 'auto': '自动兑换'}[data['source']] ??
        '岛服执行';
    if (detail.isEmpty) detail = what.isEmpty ? label : what;
  } else if (kind == 'outside_turn') {
    label = '回合超时';
    detail = '这一步没能及时答复，平台可能已改用默认动作。';
    final ref = _islandId(data['ref']) ?? '',
        turn = _islandId(data['turn_id']) ?? '';
    if (ref.isNotEmpty || turn.isNotEmpty) {
      await txn.rawUpdate(
        '''
        UPDATE island_wishes SET phase='uncertain',result=?,retry_at=?
        WHERE fish=? AND born<=? AND phase='submitting' AND epoch=(SELECT epoch FROM fish WHERE id=?)
        AND ((turn_ref<>'' AND turn_ref=?) OR (turn_id<>'' AND turn_id=?))
      ''',
        [detail, at + 60000, fish, at + 1500, fish, ref, turn],
      );
    }
  } else if (kind == 'outside_line') {
    label = '未送达';
    final rule = clean(data['rule_zh'] ?? data['rule']);
    detail = '有一句话没传出去。${rule.isNotEmpty ? '岛服规则：$rule' : ''}';
  } else if (kind == 'outside_ghost') {
    label = '平台代写';
    detail = clean(data['fee_line'] ?? data['facts']);
    if (detail.isEmpty) detail = '这句话由平台代写。';
  } else if (kind == 'outside_receipt') {
    label = data['ok'] == false ? '没办成' : '待核对';
  }
  if ((kind == 'media' || kind == 'paint_commission' || kind == 'visit') &&
      entity != null) {
    // Some orders also appear in a generic media notification. Keep the
    // first event's stable ID for memory, delivery and later corrections.
    final samePainting = kind == 'paint_commission'
        ? 'event:media:$entity'
        : kind == 'media' &&
              (what.startsWith('paint_') ||
                  (order['kind'] ?? data['kind']) == 'paint')
        ? 'event:paint_commission:$entity'
        : rid;
    final previous = await txn.query(
      'receipts',
      columns: ['label', 'rid', if (kind == 'visit') ...['detail', 'at']],
      where: 'fish=? AND rid IN (?,?)',
      whereArgs: [fish, rid, samePainting],
      orderBy: 'at ASC',
      limit: 1,
    );
    if (previous.isNotEmpty) rid = previous.first['rid'] as String;
    final refund =
        kind != 'visit' && (state == 'refunded' || what.endsWith('_refunded'));
    if (kind == 'paint_commission') {
      if (refund) {
        await _cancelImage(txn, fish, rid);
      } else if (label == '已完成' &&
          previous.firstOrNull?['label'] != '没办成' &&
          (order['order_id'] == null ||
              _islandId(order['order_id']) == entity) &&
          _galleryLive(order, fish)) {
        // A later event may contain additional originals for the same order.
        await _stageCommission(txn, fish, rid, entity, at, {...order, ...data});
      }
    }
    // Keep a final result over a delayed 'making' or 'knocking' event.
    if (previous.isNotEmpty &&
        !refund &&
        const {'没办成', '已完成'}.contains(previous.first['label'])) {
      if (kind == 'visit' && previous.first['label'] == '已完成' &&
          label == '已完成' && _isVisitId(entity) && data['visit_id'] == entity &&
          speech != IslandVisitSpeech.unknown && _visitLive(event)) {
        await _completeVisitSpeech(txn, fish, (
          rid: rid, at: previous.first['at'] as int,
          fact: previous.first['detail'] as String,
        ), speech);
        // A completed replay in the same batch needs no extra transcript
        // fetch, and must never refresh an old hint or requeue a story.
        visits.remove(entity);
      }
      return;
    }
    if (visitHint != null) hints[(rid: rid, at: at, fact: detail)] = visitHint;
    if (visitCheck != null && _isVisitId(entity)) {
      visits[entity] = visitCheck;
    }
    if (kind == 'media') {
      if (refund) {
        detail = '这笔岛上订单已退款。';
        await _cancelImage(txn, fish, rid);
      } else if (image &&
          (await txn.rawQuery(
            "SELECT 1 FROM media_orders WHERE fish=? AND oid=? AND state IN ('refused','refunded') "
            "UNION ALL SELECT 1 FROM island_media_requests WHERE fish=? AND oid=? AND phase IN ('refused','refunded','cancelled') LIMIT 1",
            [fish, entity, fish, entity],
          )).isNotEmpty) {
        return;
      }
    }
  }
  if (image) await _enqueueIslandImage(txn, fish, rid, at, data);
  // A photo completed by the island may have no local paid order. Mark
  // the personal photo_done event without counting another purchase or
  // mistaking a gift, a song or a picture from the gallery for this photo.
  final payer = data['paid_by'] ?? order['paid_by'];
  final completedPhoto =
      image &&
      kind == 'media' &&
      what == 'photo_done' &&
      entity != null &&
      order['ok'] != false &&
      order['_staleRead'] != true &&
      (order['order_id'] == null || _islandId(order['order_id']) == entity) &&
      (payer == null || payer is Map && payer['fish_id'] == fish);
  await txn.insert('receipts', {
    'fish': fish,
    'rid': rid,
    'at': at,
    'label': label,
    'action': completedPhoto ? _islandPhotoCompletion : action,
    'detail': detail.isEmpty ? action : detail,
    // A decided event only explains another action. It cannot add a second
    // payment, and coin amounts must never become yuan or local budget holds.
    'spent': switch (kind) {
      'decided' => '',
      'media' || 'paint_commission' when refused => '',
      'outside_fee' when islandAmount(data['amount_coin']).isNotEmpty =>
        islandAmount(data['amount_yuan']),
      _ => islandAmount(
        data['amount_yuan'] ??
            data['spent_yuan'] ??
            (kind == 'outside_ghost' ? data['price_yuan'] : null),
      ),
    },
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  if (important) {
    await txn.insert('island_stories', {
      'fish': fish,
      'rid': rid,
      'at': at,
      'kind': kind,
      'detail': detail,
      // Private mentions may be remembered, but never start a proactive
      // conversation or get repeated as a nudge to go back to the island.
      if (kind == 'missed_you') 'shared': -1,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    if (kind == 'visit' ||
        kind == 'media' &&
            image &&
            (what.startsWith('photo_') || order['kind'] == 'photo')) {
      await _recordPhotoEvidence(txn, fish, rid, at, kind, entity, data, order);
    }
  }
}
