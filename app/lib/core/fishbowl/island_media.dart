part of 'island_service.dart';

/// A media command is never placed in a town turn. The local order endpoint
/// handles consent, spending and the per-fish weekly allowance exactly once.
const islandMediaHint =
    '若决定在岛上花钱新建一单媒体，单独返回 {"media":{"kind":"photo"}}。'
    '普通照 photo、艺术照 art 可带 with(合影好友鱼号数组)、scene(画面)；'
    '岛上点歌 song 须有 to(好友鱼号)、title，可带 singer；'
    '请画铺画画 paint 须有 venue_id(岛服给的画铺号)，可带 wish(画面)、to(好友鱼号，默认给主人)。'
    '只用岛上的公开资料，别抄私聊。看已有作品、询价、提议、否定、回忆不下单。'
    '不猜朋友或店号。等待岛服结果，未确认前不说已经完成。';

Future<void> createIslandMedia(Database db) => db.execute(
  'CREATE TABLE IF NOT EXISTS island_media_requests('
  'fish TEXT NOT NULL,ref TEXT NOT NULL,category TEXT NOT NULL,'
  'oid TEXT,phase TEXT NOT NULL,week TEXT NOT NULL,'
  'PRIMARY KEY(fish,ref), UNIQUE(fish,oid))',
);

bool _mediaId(Object? id) =>
    id is String && RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(id);

String _islandSpendDay(DateTime now) => now
    .toUtc()
    .add(const Duration(hours: 8))
    .toIso8601String()
    .substring(0, 10);

// Bills and status can briefly disagree after a purchase. Never use the
// lower number or a stale/error payload to make a second spending decision.
int? _verifiedSpend(String fish, Map status, Map bill) {
  if (status['id'] != fish ||
      status['stale'] == true ||
      !const {'ready', 'in_town'}.contains(status['state']) ||
      bill['_staleRead'] == true ||
      bill['ok'] == false ||
      bill['fish_id'] != null && bill['fish_id'] != fish ||
      bill['currency'] != null && bill['currency'] != 'CNY') {
    return null;
  }
  final today = islandMicros(bill['today']);
  final current = islandMicros(status['spent']);
  if (today == null || current == null) return null;
  return today > current ? today : current;
}

/// Quotes only come from the service, never from the model, a friend's
/// message, a previous order, a spot surcharge or a starting price.
int? _mediaQuote(String kind, String venue, List<Map> pages) {
  final prices = <int>{};
  final labels = switch (kind) {
    'art' => ['艺术照', '艺术照片', 'photo_art', 'art'],
    'photo' => ['普通照', '普通照片', 'photo_plain', 'plain'],
    'song' => ['点歌', '岛内点歌', 'song'],
    _ => ['定制绘画', '请人画画', 'paint_social', 'paint'],
  };
  bool cny(Map source) =>
      (source['currency'] == null ||
          const {'CNY', '元', '人民币'}.contains(source['currency'])) &&
      source['unit'] != '鲸币';

  void add(Object? raw, {bool trustedYuan = false, bool venueMatched = false}) {
    if (raw is Map) {
      if (!cny(raw)) return;
      if (raw['venue_id'] != null && raw['venue_id'] != venue) return;
      venueMatched =
          venueMatched || raw['venue_id'] == venue && venue.isNotEmpty;
      if (raw['from'] != null || raw['price_yuan_from'] != null) {
        return;
      }
      raw =
          raw['max_total_yuan'] ?? raw['fixed_total_yuan'] ?? raw['price_yuan'];
      trustedYuan = true;
    }
    if (kind == 'paint' && !venueMatched || !trustedYuan) return;
    final price = islandMicros(raw);
    if (price != null && price > 0) prices.add(price);
  }

  void scan(Map block, {bool trustedYuan = false}) {
    if (!cny(block)) return;
    for (final key in labels) {
      add(block[key], trustedYuan: trustedYuan);
      add(block['${key}_yuan'], trustedYuan: true);
    }
    if (kind == 'paint') {
      final shops = block['画铺'] ?? block['paint_shops'];
      if (shops is Map) add(shops[venue], venueMatched: true);
      if (shops is List) {
        for (final one in shops.whereType<Map>()) {
          if (one['venue_id'] == venue) add(one);
        }
      }
    }
    final q = block['quote'];
    if (q is Map) {
      final action = q['kind'] ?? q['do'];
      if (action == 'photo' &&
              q['style'] == (kind == 'art' ? 'art' : 'plain') &&
              (kind == 'art' || kind == 'photo') ||
          action == 'song' && kind == 'song' ||
          (action == 'paint_social' || action == 'paint') && kind == 'paint') {
        add(q);
      }
    }
  }

  for (final page in pages) {
    if (!cny(page)) continue;
    scan(page, trustedYuan: page['今天还能花'] != null);
    for (final k in [
      'media',
      'prices',
      'media_prices',
      '拍照',
      'photo',
      '价目',
      '价格',
      '社交',
    ]) {
      final block = page[k];
      if (block is Map) {
        scan(block, trustedYuan: k != 'prices' && k != '价目' && k != '价格');
      }
    }
    if (kind != 'paint' && page['text'] is String) {
      // Only a complete, fixed CNY total on its own line is admissible.
      final key = labels.where((s) => RegExp('[一-龥]').hasMatch(s)).join('|');
      final p = RegExp(
        '^(?:$key)'
        r'[：:\s]+(?:整单封顶|固定总价|一口价)?[：:\s]*[¥￥]?(\d+(?:\.\d{1,6})?)\s*元(?:饭票)?[。！]?\s*$',
      );
      for (final line in (page['text'] as String).split('\n')) {
        final match = p.firstMatch(line.trim());
        if (match != null) add(match[1], trustedYuan: true);
      }
    }
  }
  if (prices.length > 1) throw const IslandError('岛服给了不同报价，我还没有下单。');
  return prices.isEmpty ? null : prices.single;
}

String _mediaSummary(String kind, String phase) {
  final name = islandQuotaLabels[kind] ?? '岛上订单';
  return switch (phase) {
    'done' => '岛服确认，$name已经完成，可以在岛上相册查看了。',
    'refunded' => '岛服确认$name已退款。',
    'refused' => '岛服没有接受这笔$name订单。',
    'cancelled' => '我停止了这笔$name订单，没有提交。',
    'making' => '岛服已接收$name订单，${kind == 'song' ? '还在找歌或制作中' : '正在制作中'}。',
    _ => '这笔$name订单的结果还没核实，我先保留额度，不重复下单。',
  };
}

String? _mediaRef(Object? input) =>
    input is String && input.startsWith('med_') && _mediaId(input)
    ? input
    : null;

String _mediaState(String phase) => switch (phase) {
  'done' => '已完成',
  'refunded' => '已退款',
  'refused' => '未办成',
  'cancelled' => '已取消',
  'making' => '已受理',
  _ => '待核实',
};

/// Reconcile both callbacks and the next album snapshot. Matching uses the
/// original ref or a server order id, never a coincident name or timestamp.
Future<void> _mediaSettle(
  DatabaseExecutor db,
  String fish,
  Map data,
  String phase, {
  String? ref,
}) async {
  final oid = data['order_id'];
  final payer = data['paid_by'];
  if ((data['fish_id'] != null && data['fish_id'] != fish) ||
      (payer != null && (payer is! Map || payer['fish_id'] != fish))) {
    return;
  }
  if (ref == null && !_mediaId(oid)) return;
  final rows = await db.query(
    'island_media_requests',
    where: ref == null ? 'fish=? AND oid=?' : 'fish=? AND ref=?',
    whereArgs: [fish, ref ?? oid],
    limit: 1,
  );
  if (rows.isEmpty) return;
  final old = rows.first;
  ref = old['ref'] as String;
  final kind = old['category'] as String;
  if (old['oid'] != null && oid != null && old['oid'] != oid) return;
  if (phase == 'done' && data['ok'] == false) return;
  if (old['phase'] == 'done' && phase != 'refunded' ||
      const {'cancelled', 'refused', 'refunded'}.contains(old['phase']) ||
      old['phase'] == 'making' && phase == 'unknown') {
    return;
  }
  final finalId = _mediaId(oid) ? oid as String : old['oid'] as String?;
  if (finalId != null) {
    final collisions = await db.rawQuery(
      'SELECT 1 FROM island_media_requests WHERE fish=? AND oid=? AND ref<>?',
      [fish, finalId, ref],
    );
    if (collisions.isNotEmpty) return;
    final previous = await db.query(
      'media_orders',
      where: 'fish=? AND oid=?',
      whereArgs: [fish, finalId],
    );
    if (previous.isNotEmpty && previous.single['state'] == 'refunded') {
      phase = 'refunded';
    }
    if (previous.isNotEmpty &&
        previous.single['state'] == 'done' &&
        phase == 'making') {
      phase = 'done';
    }
  }
  final released = const {'refunded', 'refused', 'cancelled'}.contains(phase);
  await db.update(
    'island_media_requests',
    {'phase': phase, 'oid': finalId},
    where: 'fish=? AND ref=?',
    whereArgs: [fish, ref],
  );
  if (finalId != null && finalId != ref || released) {
    await db.delete(
      'media_orders',
      where: 'fish=? AND oid=?',
      whereArgs: [fish, ref],
    );
  }
  if (phase == 'refused' && finalId != null && finalId != ref) {
    await db.delete(
      'media_orders',
      where: "fish=? AND oid=? AND state='making'",
      whereArgs: [fish, finalId],
    );
  }
  if (!released || phase == 'refunded') {
    await db.insert('media_orders', {
      'fish': fish,
      'oid': finalId ?? ref,
      'category': kind,
      'week': old['week'],
      'state': phase == 'done' || phase == 'refunded' ? phase : 'making',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  await db.update(
    'island_decisions',
    {'state': _mediaState(phase), 'detail': _mediaSummary(kind, phase)},
    where: 'fish=? AND key=?',
    whereArgs: [fish, ref],
  );
  final paid = islandMicros(data['spent_yuan'] ?? data['price_yuan']);
  if (released || phase == 'done') {
    await db.update(
      'island_spend_holds',
      {
        'confirmed': 1,
        if (released || paid != null && paid > 0) 'micros': released ? 0 : paid,
      },
      where: 'fish=? AND turn=?',
      whereArgs: [fish, ref],
    );
  } else if (paid != null && paid > 0) {
    await db.rawUpdate(
      'UPDATE island_spend_holds SET micros=MAX(micros,?) WHERE fish=? AND turn=? AND confirmed=0',
      [paid, fish, ref],
    );
  }
}

Future<void> recordIslandMediaReceipt(
  DatabaseExecutor db,
  String fish,
  Map row,
) async {
  final ref = _mediaRef(row['ref']);
  final payer = row['paid_by'];
  if (payer != null && (payer is! Map || payer['fish_id'] != fish)) return;
  if (row['fish_id'] != null && row['fish_id'] != fish ||
      row['_staleRead'] == true) {
    return;
  }
  final action = row['action'];
  if (!{
    'photo',
    'song',
    'paint_social',
    'paint',
    'media',
    'media:photo',
    'media:song',
    'media:paint',
    'social:photo',
    'social:song',
    'social:paint',
  }.contains(action)) {
    return;
  }
  final phase = switch (row['state']) {
    'done' when row['ok'] == true => 'done',
    'refunded' => 'refunded',
    'refused' || 'failed' || 'cancelled'
        when row['ok'] == false && islandMicros(row['spent_yuan']) == 0 =>
      'refused',
    'making' || 'finding' || 'queued' when row['ok'] == true => 'making',
    _ => null,
  };
  if (phase == null) return;
  await _mediaSettle(db, fish, row, phase, ref: ref);
  final oid = row['order_id'];
  if (!_mediaId(oid)) return;
  if (phase == 'refunded') {
    await db.update(
      'media_orders',
      {'state': 'refunded'},
      where: 'fish=? AND oid=?',
      whereArgs: [fish, oid],
    );
    return;
  }
  if (phase == 'refused') return;
  if (payer == null && (islandMicros(row['spent_yuan']) ?? 0) <= 0) return;
  if (phase == 'done') {
    await db.update(
      'media_orders',
      {'state': 'done'},
      where: "fish=? AND oid=? AND state='making'",
      whereArgs: [fish, oid],
    );
  }
  final category = switch (row['kind'] ?? action) {
    'song' || 'media:song' || 'social:song' => 'song',
    'paint' || 'paint_social' || 'media:paint' || 'social:paint' => 'paint',
    _ => switch (row['style']) {
      'plain' => 'photo',
      'art' => 'art',
      _ => 'unknown',
    },
  };
  final stamp = islandEpoch(row['created'] ?? row['ts']);
  await db.insert('media_orders', {
    'fish': fish,
    'oid': oid,
    'state': phase,
    'category': category,
    'week': stamp == null
        ? null
        : islandWeek(DateTime.fromMillisecondsSinceEpoch(stamp, isUtc: true)),
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
}

Future<void> settleIslandMedia(
  DatabaseExecutor db,
  String fish,
  Map album,
) async {
  if (album['_staleRead'] == true ||
      album['fish_id'] != null && album['fish_id'] != fish) {
    return;
  }
  for (final section in ['making', 'items', 'given_back']) {
    final list = album[section];
    if (list is! List) continue;
    for (final row in list.whereType<Map>()) {
      final phase = row['state'];
      if (!const {'done', 'making', 'finding', 'refunded'}.contains(phase)) {
        continue;
      }
      final ref = row['ref'];
      await _mediaSettle(
        db,
        fish,
        row,
        phase == 'finding' ? 'making' : phase as String,
        ref: _mediaRef(ref),
      );
    }
  }
}

Future<void> recordIslandMediaEvent(
  DatabaseExecutor db,
  String fish,
  Map data,
) async {
  final order = data['order'];
  final row = {if (order is Map) ...order, ...data};
  final phase = switch (row['what']) {
    'photo_done' || 'song_done' || 'paint_done' => 'done',
    'photo_refunded' || 'song_refunded' || 'paint_refunded' => 'refunded',
    _ => row['state'],
  };
  if (!const {'done', 'making', 'refunded'}.contains(phase)) return;
  await _mediaSettle(
    db,
    fish,
    row,
    phase as String,
    ref: _mediaRef(row['ref']),
  );
}

/// Resolve recipients against the live friends list. Neither user text nor
/// cached island names are sufficient identity for a purchase.
Map<String, Object?> _mediaWire(String kind, Map args, String ref, Map bonds) {
  String field(String name, int limit, {bool required = false}) {
    if (!required && (args[name] == null || args[name] == '')) return '';
    final text = IslandTurnPolicy.word(args[name], limit);
    if (text.isEmpty ||
        RegExp('示爱|求爱|谈恋爱|情侣|老婆|老公|结婚|嫁给|我爱你|秘密|接入码').hasMatch(text)) {
      throw const IslandError('这份订单的内容不合适或缺少必要信息，我还没提交。');
    }
    return text;
  }

  String friend(Object? name) {
    final list = bonds['friends'];
    if (list is List && name is String && name.isNotEmpty) {
      final found = list
          .whereType<Map>()
          .where(
            (row) =>
                row['friend'] != false &&
                _mediaId(row['fish_id']) &&
                (row['fish_id'] == name || row['name'] == name),
          )
          .toList();
      if (found.length == 1) return found.single['fish_id'] as String;
    }
    throw const IslandError('我没找到能核实身份的岛上朋友，这次先不下单。');
  }

  final keys = {
    'kind',
    if (kind == 'song') ...[
      'title',
      'singer',
      'to',
    ] else if (kind == 'paint') ...[
      'wish',
      'venue_id',
      'to',
    ] else ...[
      'scene',
      'with',
    ],
  };
  if (args.keys.any((k) => !keys.contains(k))) {
    throw const IslandError('订单里有不支持的选项，我没有提交。');
  }
  final result = <String, Object?>{'ref': ref};
  if (kind == 'photo' || kind == 'art') {
    final names = args['with'] ?? const [];
    if (names is! List || names.length > 8) {
      throw const IslandError('这次的合影名单还需要核实。');
    }
    result['with'] = names.map(friend).toSet().toList();
    result['style'] = kind == 'art' ? 'art' : 'plain';
    final scene = field('scene', 120);
    if (scene.isNotEmpty) result['scene'] = scene;
  } else if (kind == 'song') {
    result['to'] = friend(args['to']);
    result['title'] = field('title', 80, required: true);
    final singer = field('singer', 60);
    if (singer.isNotEmpty) result['singer'] = singer;
  } else {
    final id = args['venue_id'];
    if (!_mediaId(id)) throw const IslandError('没有真实画铺号，我没下单。');
    result['venue_id'] = id;
    final to = args['to'];
    result['to'] = to == null || to == 'owner' || to == '主人'
        ? 'owner'
        : friend(to);
    final wish = field('wish', 120);
    if (wish.isNotEmpty) result['wish'] = wish;
  }
  return result;
}

Future<bool> _reserveMedia(
  Transaction txn,
  String fish,
  String ref,
  String kind,
  int epoch,
  DateTime now,
  Map album,
  bool autonomous,
  int? quoted,
  int? serverCap,
  int spent,
  int balance,
  int socialLeft,
) async {
  final before = await txn.query(
    'island_media_requests',
    where: 'fish=? AND ref=?',
    whereArgs: [fish, ref],
  );
  if (before.isNotEmpty) return false;
  final row = (await txn.query(
    'fish',
    where: 'id=?',
    whereArgs: [fish],
  )).single;
  if (row['enabled'] != 1 ||
      row['epoch'] != epoch ||
      autonomous && row['autonomous'] != 1) {
    throw const IslandError('岛上开关或预算已改变，没发出订单。');
  }
  final local = (row['cents'] as int) * 10000;
  final cap = serverCap == null || serverCap > local ? local : serverCap;
  final limits = {
    ...islandQuotas,
    ...jsonDecode(row['quotas'] as String) as Map,
  };
  await IslandStore.mergeMediaOrders(txn, fish, album);
  final week = islandWeek(now), day = _islandSpendDay(now);
  final count = Sqflite.firstIntValue(
    await txn.rawQuery(
      "SELECT count(*) FROM media_orders WHERE fish=? AND (category=? OR category='unknown') AND (week=? OR state='making' OR week IS NULL) AND state!='refunded'",
      [fish, kind, week],
    ),
  )!;
  if (count >= limits[kind]) {
    throw const IslandError('本周这一项没有剩余次数了，待核实的订单也会占用次数。');
  }
  final pending = await txn.query(
    'island_media_requests',
    columns: ['ref'],
    where: "fish=? AND phase IN ('reserved','unknown','sending')",
    whereArgs: [fish],
    limit: 1,
  );
  if (pending.isNotEmpty) throw const IslandError('还有一笔媒体订单待核实，我没重复提交。');
  final ledger = await IslandStore.spendLedger(txn, fish, day, spent);
  final held = ledger.held, floor = ledger.floor, base = ledger.base;
  // An explicit private order may use the *server's own* hard limit as an
  // upper bound if it cannot exceed the whole app budget. Never infer a cost,
  // rewrite host limits, or opt an autonomous order into this path.
  if (quoted == null &&
      (autonomous ||
          serverCap == null ||
          serverCap > local ||
          held != 0 ||
          album['making'] is! List ||
          (album['making'] as List).isNotEmpty ||
          (await txn.query(
            'media_orders',
            columns: ['oid'],
            where: "fish=? AND state='making'",
            whereArgs: [fish],
            limit: 1,
          )).isNotEmpty ||
          floor > spent ||
          kind == 'paint')) {
    throw const IslandError('岛服没有提供可核实的总价，先不下单。');
  }
  final reserve = quoted ?? cap - base;
  if (reserve <= 0 ||
      base + reserve > cap ||
      held + reserve > balance ||
      held + reserve > socialLeft) {
    throw const IslandError('今天剩余的饭票或社交预算不足以覆盖这笔订单，我还没提交。');
  }
  await txn.insert('island_media_requests', {
    'fish': fish,
    'ref': ref,
    'category': kind,
    'week': week,
    'phase': 'reserved',
    'reserved_until': now.add(const Duration(minutes: 1)).millisecondsSinceEpoch,
  });
  await txn.insert('media_orders', {
    'fish': fish,
    'oid': ref,
    'category': kind,
    'week': week,
    'state': 'making',
  });
  await txn.insert('island_spend_holds', {
    'fish': fish,
    'turn': ref,
    'day': day,
    'base': base,
    'excess': ledger.excess,
    'micros': reserve,
  });
  return true;
}

extension IslandMedia on IslandService {
  Future<String> requestIslandMedia(
    String nonce,
    String kind,
    String messageId,
    Map args, {
    required Future<bool> Function() cancelled,
    String ownerRequest = '',
    Map? packet,
  }) async {
    final autonomous = packet != null;
    if (!islandQuotas.containsKey(kind) ||
        messageId.trim().isEmpty ||
        args['kind'] != kind ||
        autonomous != messageId.startsWith('turn:')) {
      return '这次岛上订单信息不完整，尚未提交。';
    }
    if (!autonomous && islandOwnerReadOnly(ownerRequest)) {
      return '只是询问，未提交订单。';
    }
    if (!autonomous) {
      final ask = switch (kind) {
        'photo' => RegExp('拍|合照|合影|照一张|来张照片'),
        'art' => RegExp('艺术照|写真'),
        'song' => RegExp('点歌|点一首|点首|点个歌'),
        _ => RegExp('画铺|约稿|请.*画|定制.{0,6}画'),
      };
      if (!ask.hasMatch(ownerRequest) ||
          kind == 'photo' && RegExp('艺术照|写真').hasMatch(ownerRequest) ||
          RegExp('发给我看|合影发').hasMatch(ownerRequest) &&
              !RegExp('拍[一个张]|去拍').hasMatch(ownerRequest) ||
          RegExp(
            '别拍|别点|别画|先不|不想|不用|不要|不许|不拍|禁止|多少钱|价格|报价|刚才|上次|拍过|拍了没|查一下|还没拍|听说|之前|旧照片|拍的|点的|画的|能不能拍照|可以拍照吗|付费吗',
          ).hasMatch(ownerRequest)) {
        return '我还没在岛上下单。';
      }
    }
    final binding = await _require(nonce, enabled: true);
    final fish = binding['id'] as String, token = binding['token'] as String;
    final ref =
        'med_${const Uuid().v5(Namespace.url.value, 'fishbowl/media/$fish/$messageId').replaceAll('-', '').substring(0, 24)}';
    final db = await store.db;
    final start = clock();
    final profile = await store.profile(fish);
    final epoch = profile['epoch'] as int;
    final title = islandQuotaLabels[kind]!;
    Future<String?> existing() async {
      final rows = await db.query(
        'island_media_requests',
        where: 'fish=? AND ref=?',
        whereArgs: [fish, ref],
      );
      return rows.isEmpty
          ? null
          : _mediaSummary(
              rows.single['category'] as String,
              rows.single['phase'] as String,
            );
    }

    Future<String> report(String status, String detail) async {
      try {
        if (!autonomous && const {'未办成', '已取消', '已退款'}.contains(status)) {
          await db.update(
            'island_media_reports',
            {'report': 'sent'},
            where: 'fish=? AND ref=? AND binding=?',
            whereArgs: [fish, ref, nonce],
          );
        }
        await store.decision(fish, ref, clock(), title, detail, state: status);
      } catch (_) {
        /* A failed diagnostic must not cause another charge. */
      }
      return detail;
    }

    Future<bool> stopped() async =>
        await cancelled() ||
        !await activeBinding(nonce) ||
        (await store.profile(fish))['epoch'] != epoch ||
        _islandSpendDay(clock()) != _islandSpendDay(start) ||
        clock().difference(start) > const Duration(minutes: 1);
    bool sent = false, reserved = false;
    Future<void> settle(String phase, [Map data = const {}]) =>
        db.transaction((txn) => _mediaSettle(txn, fish, data, phase, ref: ref));
    try {
      await db.transaction(
        (txn) => IslandStore.expireMediaReservations(txn, fish, start),
      );
      final known = await existing();
      if (known != null) return known;
      if (autonomous && profile['autonomous'] != true || await stopped()) {
        return '已停止下单。';
      }
      if (profile['cents'] == 0 || profile['quotas'][kind] == 0) {
        throw const IslandError('这类岛上消费已关闭。');
      }
      void check(Map page) {
        if (page['_staleRead'] == true ||
            page['ok'] == false ||
            page['fish_id'] != null && page['fish_id'] != fish) {
          throw const IslandError('岛上数据已过期或鱼号变了，我还没下单。');
        }
      }

      final responses = await Future.wait([
        for (final t in [
          IslandRead.status,
          IslandRead.settings,
          IslandRead.social,
          IslandRead.album,
          IslandRead.spending,
          if (args['to'] != null || args['with'] != null) IslandRead.bonds,
        ])
          client.read(t, token),
      ]);
      for (final page in responses) {
        check(page);
      }
      final status = islandStatus(responses[0]),
          prefs = responses[1]['settings'],
          social = responses[2],
          album = responses[3];
      final bill = responses[4];
      final spent = _verifiedSpend(fish, status, bill);
      final balance = islandMicros(status['piggy']),
          socialLeft = islandMicros(social['今天还能花']);
      if (status['isleOpen'] == false ||
          status['isleHere'] == false ||
          prefs is! Map ||
          prefs['paused'] != false ||
          !prefs.containsKey('day_cap_cents') ||
          prefs['social_day_cents'] == 0 ||
          prefs['social_day_cents_effective'] == 0 ||
          prefs['day_cap_cents'] != null &&
              (prefs['day_cap_cents'] is! int || prefs['day_cap_cents'] < 0) ||
          spent == null ||
          balance == null ||
          socialLeft == null ||
          album['items'] is! List) {
        throw const IslandError('岛服暂停了行动，或无法核实余额、相册和限额，我先不下单。');
      }
      final fields = _mediaWire(
        kind,
        args,
        ref,
        responses.length == 6 ? responses[5] : const {},
      );
      final companions = fields['with'];
      if (packet != null && companions is List && companions.isNotEmpty) {
        final directory = IslandResidents.of(client, fish, nonce);
        // Only after the island accepted the turn. A missing directory never
        // vetoes a photo or delays an answer; explicit owner orders bypass it.
        await directory.refresh(token).timeout(
          const Duration(milliseconds: 650),
          onTimeout: () {},
        );
        if (await stopped()) return '已停止下单。';
        if (directory.repeatsPhoto(
          companions,
          IslandTurnPolicy.socialScene(packet),
          responses[5],
          album,
          clock(),
        )) {
          return report('未提交', '最近刚请同一组镇民合过影，这次保留合照次数，没有下单。');
        }
      }
      final venue = fields['venue_id'] as String? ?? '';
      final pages = <Map>[social];
      if (packet != null) {
        final scene = IslandTurnPolicy.socialScene(packet);
        if (scene['社交'] is Map) pages.add(scene['社交'] as Map);
      }
      var price = _mediaQuote(kind, venue, pages);
      if (price == null && !await stopped()) {
        final guide = await client.look(token, '价');
        check(guide);
        price = _mediaQuote(kind, venue, [guide]);
      }
      if (await stopped()) return '已停止下单。';
      final cap = prefs['day_cap_cents'] as int?;
      reserved = await db.transaction((txn) async {
        final admitted = await _reserveMedia(
          txn,
          fish,
          ref,
          kind,
          epoch,
          start,
          album,
          autonomous,
          price,
          cap == null ? null : cap * 10000,
          spent,
          balance,
          socialLeft,
        );
        if (admitted && !autonomous) {
          await txn.insert('island_media_reports', {
            'fish': fish,
            'ref': ref,
            'binding': nonce,
            'epoch': epoch,
            'born': start.millisecondsSinceEpoch,
          });
        }
        return admitted;
      });
      if (!reserved) return await existing() ?? '不重复提交这笔订单。';
      if (await stopped()) {
        await settle('cancelled');
        return report('已取消', _mediaSummary(kind, 'cancelled'));
      }
      final path = kind == 'paint'
          ? 'paint_social'
          : kind == 'song'
          ? 'song'
          : 'photo';
      // Claim once, after all asynchronous cancellation checks. A recovered
      // expired lease is no longer dispatchable, even by the original worker.
      final claimed = await db.rawUpdate(
        "UPDATE island_media_requests SET phase='sending' "
        "WHERE fish=? AND ref=? AND phase='reserved' AND reserved_until>? "
        'AND EXISTS (SELECT 1 FROM fish WHERE id=? AND enabled=1 AND epoch=? '
        'AND (?=0 OR autonomous=1))',
        [fish, ref, clock().millisecondsSinceEpoch, fish, epoch, autonomous ? 1 : 0],
      );
      if (claimed != 1 || _islandSpendDay(clock()) != _islandSpendDay(start)) {
        await settle('cancelled');
        return report('已取消', _mediaSummary(kind, 'cancelled'));
      }
      sent = true;
      final ack = await client.orderMedia(token, path, fields);
      checkAck:
      {
        if (ack['_staleRead'] == true ||
            ack['fish_id'] != null && ack['fish_id'] != fish ||
            ack['ref'] != null && ack['ref'] != ref) {
          break checkAck;
        }
        if ((ack['ok'] == false || ack['why'] != null) &&
            ack['order_id'] == null &&
            !const {
              'unavailable',
              'unknown',
              'timeout',
              'duplicate',
            }.contains(ack['code']) &&
            (ack['spent_yuan'] == null ||
                islandMicros(ack['spent_yuan']) == 0)) {
          await settle('refused');
          return report('未办成', _mediaSummary(kind, 'refused'));
        }
        if (!_mediaId(ack['order_id'])) break checkAck;
        final phase = switch (ack['state']) {
          'done' when ack['ok'] != false => 'done',
          'refunded' => 'refunded',
          'making' ||
          'finding' ||
          'queued' ||
          'accepted' when ack['ok'] != false => 'making',
          _ => 'unknown',
        };
        await settle(phase, ack);
        final detail = await existing() ?? _mediaSummary(kind, 'unknown');
        return report(_mediaState(phase), detail);
      }
      await settle('unknown');
      return report('待核实', _mediaSummary(kind, 'unknown'));
    } catch (e) {
      if (sent &&
          e is IslandError &&
          (const {400, 401, 403, 404, 422, 429}.contains(e.status) ||
              const {'TOWN_RATE_LIMITED', 'rate_limited'}.contains(e.code))) {
        await settle('refused');
        return report('未办成', _mediaSummary(kind, 'refused'));
      }
      if (reserved) {
        try {
          await settle(sent ? 'unknown' : 'cancelled');
        } catch (_) {
          /* Keep persisted reservation. */
        }
      }
      if (sent) return report('待核实', _mediaSummary(kind, 'unknown'));
      return report('未提交', e is IslandError ? e.message : '暂时核实不了岛上订单，这次没有提交。');
    }
  }
}
