part of 'island_service.dart';

String? _islandId(Object? value) {
  if (value is! String && value is! int) return null;
  final s = value.toString();
  return RegExp(r'^[a-zA-Z0-9_.:-]{1,128}$').hasMatch(s) ? s : null;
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
  /// Reads notifications without claiming a turn. This is also available to a
  /// synced fish whose owner has not enabled autonomous decisions.
  Future<Duration> syncEventsOnce({bool alsoReceipts = true}) async {
    final binding = await _binding();
    if (binding == null) return const Duration(seconds: 30);
    try {
      return await _readEventPage(binding);
    } finally {
      // One-shot callers still reconcile both endpoints, even if the initial
      // GET was acknowledged by the server but its response never arrived.
      if (alsoReceipts) await syncReceiptsOnce(binding['nonce'] as String);
    }
  }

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

  Future<Duration> _readEventPage(Map<String, dynamic> binding) async {
    final fish = binding['id'] as String,
        token = binding['token'] as String,
        nonce = binding['nonce'] as String;
    final owner = const Uuid().v4(), now = clock().millisecondsSinceEpoch;
    final db = await store.db;
    final state = await db.transaction((txn) async {
      final fishRows = await txn.query(
        'fish',
        columns: ['epoch', 'autonomous'],
        where: 'id=? AND enabled=1',
        whereArgs: [fish],
      );
      if (fishRows.isEmpty) return null;
      await txn.insert('island_stream', {
        'fish': fish,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      final rows = await txn.query(
        'island_stream',
        where: 'fish=? AND until_ms<=?',
        whereArgs: [fish, now],
      );
      if (rows.isEmpty) return null;
      await txn.update(
        'island_stream',
        {'owner': owner, 'until_ms': now + 120000},
        where: 'fish=?',
        whereArgs: [fish],
      );
      return {...rows.single, ...fishRows.single};
    });
    if (state == null) return const Duration(seconds: 20);
    var wait = const Duration(minutes: 1);
    try {
      final cursor = state['cursor'] as String;
      final page = await client.events(token, cursor);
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
      // Reading the first page acknowledges it remotely. Commit the events
      // together with their cursor before doing any other network work.
      if (!await activeBinding(nonce)) return wait;
      Future<bool> ownsPage(
        Transaction txn,
        String after, {
        bool firstRead = false,
      }) async {
        final rows = await txn.rawQuery(
          'SELECT f.epoch,f.autonomous FROM island_stream s JOIN fish f '
          'ON f.id=s.fish WHERE s.fish=? AND s.owner=? AND s.cursor=? AND f.enabled=1',
          [fish, owner, after],
        );
        if (rows.isEmpty) return false;
        final f = rows.single;
        // One autonomy switch leaves passive sync enabled. Never relax the
        // fence for a rebind, restore, sync off/on cycle or a receipt lookup.
        return f['epoch'] == state['epoch'] ||
            (firstRead &&
                f['epoch'] == (state['epoch'] as int) + 1 &&
                f['autonomous'] != state['autonomous']);
      }

      final after = next ?? cursor;
      final visits = <String, _VisitCheck>{};
      final saved = await db.transaction((txn) async {
        if (!await ownsPage(txn, cursor, firstRead: cursor.isEmpty)) {
          return false;
        }
        for (final item in items.whereType<Map>()) {
          await _recordIslandEvent(
            txn,
            fish,
            item,
            now: clock(),
            visits: visits,
          );
        }
        await txn.update(
          'island_stream',
          {'cursor': after},
          where: 'fish=? AND owner=?',
          whereArgs: [fish, owner],
        );
        return true;
      });
      if (!saved) return wait;
      // The cursor and provisional evidence have already committed. Never
      // hold a transaction (or lose events) while awaiting a visit transcript.
      if (visits.isNotEmpty) {
        await _confirmVisitSpeech(
          fish,
          token,
          nonce,
          visits,
          (txn) => ownsPage(txn, after),
        );
      }
      if (items.length >= 50 && after != cursor) {
        wait = const Duration(seconds: 10);
      }
    } on IslandError catch (e) {
      // The next poller may be a different engine. Persist the server's
      // deadline before releasing this event lease, even on an HTTP error.
      final retry = e.retryAfter;
      if (retry != null && retry > wait) wait = retry;
      rethrow;
    } finally {
      await db.update(
        'island_stream',
        {
          'owner': '',
          'until_ms': clock().millisecondsSinceEpoch + wait.inMilliseconds,
        },
        where: 'fish=? AND owner=?',
        whereArgs: [fish, owner],
      );
    }
    return wait;
  }
}

Future<void> _recordIslandReceipt(Transaction txn, String fish, Map r, {required DateTime now}) async {
  final row = islandReceipt(r, fish);
  if (row == null) return;
  await _observeIslandSpend(txn, fish, r, now);
  // Preserve a final state against replay of an earlier acknowledgement.
  final older = await txn.query(
    'receipts',
    columns: ['label'],
    where: 'fish=? AND rid=?',
    whereArgs: [fish, row['rid']],
  );
  if (older.isNotEmpty &&
      (older.first['label'] == '已退款' && row['label'] != '已退款' ||
          {'已完成', '没办成', '已取消'}.contains(older.first['label']) &&
              !{'已完成', '没办成', '已取消', '已退款'}.contains(row['label']))) {
    return;
  }
  await txn.insert('receipts', {
    'fish': fish,
    ...row,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  await IslandStore.spriteReceipt(txn, fish, r);
  final requested = await reconcileIslandWish(txn, fish, r);
  await reconcileIslandTurn(txn, fish, r);
  await recordIslandMediaReceipt(txn, fish, r);
  // The service's decision acknowledgment is not proof of having arrived.
  // Only grounded, completed experiences belong in memories or story offers.
  final action = row['action']?.toString() ?? '';
  final fact = IslandPhotoLibrary.safeText(
    r['facts'] ?? r['summary'] ?? row['detail'],
    240,
  );
  if (row['label'] == '已完成' &&
      fact.isNotEmpty &&
      const {
        'isle:walk',
        'isle:door',
        'isle:treat_self',
        'isle:arcade',
        'isle:sign_up',
        'isle:craft',
        'isle:harvest',
      }.contains(action)) {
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
  final due = islandEpoch(data['due']);
  final time = due == null
      ? ''
      : DateTime.fromMillisecondsSinceEpoch(due, isUtc: true)
            .add(const Duration(hours: 8))
            .toIso8601String()
            .substring(0, 16)
            .replaceFirst('T', ' ');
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
  if (const {'outside_fee', 'decided', 'service', 'isle_coin', 'social'}.contains(kind)) {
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
  final rid = entity == null ? 'event:$id' : 'event:$kind:$entity';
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
      for (final key in const [
        'facts',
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
    final subject = shop.isEmpty ? '定制的画' : '在「$shop」定制的画';
    if (refused) {
      label = '没办成';
      detail = state == 'refunded' ? '$subject没画成，已全额退款。' : '$subject没画成。';
    } else if (state == 'done' || state == 'completed') {
      label = '已完成';
      detail = '$subject已经画好了。';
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
              !const {'done', 'ended', 'finished', 'completed'}.contains(state)))) {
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
    final speech = IslandVisitSpeech.fromDialogue(fish, data, data['dialogue']);
    if (speech == IslandVisitSpeech.unknown &&
        (_completedVisit(data) ||
            (state.isEmpty && data['with'] is Map && data['dialogue'] is List))) {
      final peer = data['with'];
      visitCheck = (
        rid: rid,
        at: at,
        peer: peer is Map ? _islandId(peer['fish_id']) : null,
        summary: detail,
      );
    }
    final hasFact = detail.isNotEmpty;
    detail = speech.describe(detail);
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
    // Keep a final result over a delayed 'making' or 'knocking' event.
    final previous = await txn.query(
      'receipts',
      columns: ['label'],
      where: 'fish=? AND rid=?',
      whereArgs: [fish, rid],
      limit: 1,
    );
    final refund =
        kind != 'visit' && (state == 'refunded' || what.endsWith('_refunded'));
    if (previous.isNotEmpty &&
        !refund &&
        const {'没办成', '已完成'}.contains(previous.first['label'])) {
      return;
    }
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
  }
}
