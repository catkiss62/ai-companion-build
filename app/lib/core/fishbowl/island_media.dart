part of 'island_service.dart';

/// Independent media orders use the dedicated submission and receipt path.
const islandMediaHint =
    '若决定在岛上花钱新建一单媒体，返回 {"media":{"kind":"photo"}}。'
    '普通照 photo、艺术照 art 可带 with(合影好友鱼号数组)、scene(画面)、occasion(场合)，确定要在成片后发鲸遇动态时加 post(配文40字以内)，另给熟客看可加 post_to=shop。'
    '按方子拍照可加 recipe（R-后10位十六进制），指定摄影店用 studio（P-后8位十六进制），二选一，按岛服实际加价计鲸币。'
    '岛上点歌 song 须有 to(好友鱼号)、title，可带 singer、words(附言20字以内)、occasion(birthday/makeup/celebrate)。'
    '请画铺画画 paint 须有 venue_id(岛服给的画铺号)，可带 wish(画面)、to(好友鱼号，默认给主人)、occasion(缘由)。'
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

bool _mediaCny(Map source) =>
    (source['currency'] == null ||
        const {'CNY', '元', '人民币'}.contains(source['currency'])) &&
    source['unit'] != '鲸币';

// Only an unambiguous rejection of this POST can return the reservation.
// Receipt / album / event settlement has a separate, order-bound path.
bool _mediaPostRefused(Map ack) {
  final status = ack['_mediaStatus'];
  if (!_mediaCny(ack) ||
      ack['ok'] != null && ack['ok'] != false ||
      ack['order_id'] != null ||
      ack['order'] != null ||
      ack['receipt_id'] != null ||
      ack['receipt'] != null ||
      ack['paid_by'] != null ||
      ack['paid'] == true ||
      [
        'amount_coin',
        'spent_coin',
      ].any((k) => ack[k] != null && islandMicros(ack[k]) != 0) ||
      [
        'studio',
        'recipe',
      ].any((k) => ack[k] is Map && (islandMicros(ack[k]['fee']) ?? 0) > 0) ||
      !const {null, 'refused', 'declined', 'rejected'}.contains(ack['state']) ||
      const [
        'spent_yuan',
        'charged_yuan',
        'paid_yuan',
        'amount_yuan',
      ].any((key) => ack[key] != null && islandMicros(ack[key]) != 0)) {
    return false;
  }
  final codes = {
    for (final key in const ['error', 'code', 'why'])
      if (ack[key] != null) ack[key],
  };
  // Unknown or conflicting codes (including why=timeout) are never a denial.
  if (codes.length > 1) return false;
  final code = codes.firstOrNull;
  if (status == 429) {
    return code == 'TOWN_RATE_LIMITED' || code == 'rate_limited';
  }
  if (status == 400 && code == 'TOWN_BAD_REQUEST' ||
      status == 401 && code == 'TOWN_OUTSIDE_CODE') {
    return true;
  }
  if (ack['ok'] != false || !const {200, 400, 403, 409, 422}.contains(status)) {
    return false;
  }
  if (code == null) {
    return const {'预算不足', '余额不足'}.contains(ack['reason']) ||
        ack['state'] != null && islandMicros(ack['spent_yuan']) == 0;
  }
  return const {
    'TOWN_BAD_REQUEST',
    'TOWN_DAY_CAP',
    'TOWN_PIGGY_SHORT',
    'TOWN_NOT_READY',
    'TOWN_RATE_LIMITED',
    'rate_limited',
    'budget',
    'day_cap',
    'no_funds',
    'off',
    'piggy_short',
    'paused',
    'refused',
  }.contains(code);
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
  void add(Object? raw, {bool trustedYuan = false, bool venueMatched = false}) {
    if (raw is Map) {
      if (!_mediaCny(raw) ||
          raw['open'] == false ||
          raw['commission'] == false) {
        return;
      }
      if (raw['venue_id'] != null && raw['venue_id'] != venue) return;
      venueMatched =
          venueMatched || raw['venue_id'] == venue && venue.isNotEmpty;
      if (raw['from'] != null || raw['price_yuan_from'] != null) {
        return;
      }
      raw =
          raw['max_total_yuan'] ??
          raw['fixed_total_yuan'] ??
          (kind == 'paint'
              ? raw['commission_yuan'] ?? raw['commission_price_yuan']
              : null) ??
          raw['price_yuan'];
      trustedYuan = true;
    }
    if (kind == 'paint' && !venueMatched || !trustedYuan) return;
    final price = islandMicros(raw);
    if (price != null && price > 0) prices.add(price);
  }

  void scan(Map block, {bool trustedYuan = false}) {
    if (!_mediaCny(block)) return;
    for (final key in labels) {
      add(block[key], trustedYuan: trustedYuan);
      add(block['${key}_yuan'], trustedYuan: true);
    }
    if (kind == 'paint') {
      final shops = block['画铺'] ?? block['paint_shops'];
      if (shops is Map) {
        add(shops[venue], venueMatched: true, trustedYuan: trustedYuan);
      }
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
    if (!_mediaCny(page)) continue;
    scan(page, trustedYuan: page['今天还能花'] != null);
    for (final k in [
      'media',
      'prices',
      'media_prices',
      '拍照点歌',
      '媒体',
      '拍照',
      'photo',
      '价目',
      '价格',
      '社交',
    ]) {
      final block = page[k];
      if (block is Map) {
        scan(block, trustedYuan: k != 'prices' && k != '价目' && k != '价格');
        if (_mediaCny(block) && k == '拍照点歌' && block['拍照'] is Map) {
          scan(block['拍照'] as Map, trustedYuan: true);
        }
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

enum _MediaSource { local, album, receipt }

String? _mediaFamily(Object? value) => switch (value) {
  'photo' ||
  'media:photo' ||
  'social:photo' ||
  'photo_done' ||
  'photo_refunded' => 'photo',
  'song' ||
  'media:song' ||
  'social:song' ||
  'song_done' ||
  'song_refunded' => 'song',
  'paint' ||
  'paint_social' ||
  'media:paint' ||
  'social:paint' ||
  'paint_done' ||
  'paint_refunded' => 'paint',
  _ => null,
};

String _mediaCategory(Map row) {
  final what = islandText(row['what']);
  return switch (_mediaFamily(row['kind']) ?? _mediaFamily(row['action'])) {
    'song' => 'song',
    'paint' => 'paint',
    _ when row['style'] == 'art' || what.contains('艺术照') => 'art',
    _ when row['style'] == 'plain' || what.contains('普通照') => 'photo',
    'photo' => 'photo_unspecified',
    _ => 'unknown',
  };
}

// The official album omits paid_by on some in-progress items. Do not
// permanently assign them to this fish. Count only unresolved IDs from the
// current snapshot that have not already been matched to a local order.
Future<int> _unassignedMaking(
  DatabaseExecutor db,
  String fish,
  String kind,
  Map album,
) async {
  final making = album['making'];
  if (making is! List) return 0;
  final ids = <String>{};
  for (final row in making.whereType<Map>()) {
    if (isGalleryRetail(row) ||
        row['paid_by'] != null ||
        !_mediaId(row['order_id']) ||
        !const {
          'making',
          'finding',
          'queued',
          'accepted',
        }.contains(row['state']) ||
        (row['fish_id'] != null && row['fish_id'] != fish)) {
      continue;
    }
    final category = _mediaCategory(row);
    if (category == kind ||
        category == 'unknown' ||
        category == 'photo_unspecified' && (kind == 'photo' || kind == 'art')) {
      ids.add(row['order_id'] as String);
    }
  }
  // Look up just the current snapshot. Never scan all historical orders.
  final pending = ids.toList();
  var unknown = pending.length;
  for (var offset = 0; offset < pending.length; offset += 200) {
    final chunk = pending.skip(offset).take(200).toList();
    unknown -= Sqflite.firstIntValue(
      await db.rawQuery(
        'SELECT count(*) FROM media_orders WHERE fish=? AND oid IN '
        '(${List.filled(chunk.length, '?').join(',')})',
        [fish, ...chunk],
      ),
    )!;
  }
  return unknown;
}

// A paid order may have been placed outside this client. Only import it
// when no local request matches: a rejected local request remains terminal
// even though its weekly slot has already been removed.
Future<void> _externalMediaOrder(
  DatabaseExecutor db,
  String fish,
  Map row,
  String phase,
  _MediaSource source,
) async {
  final oid = row['order_id'];
  if (!_mediaId(oid)) return;
  final previous = await db.query(
    'media_orders',
    where: 'fish=? AND oid=?',
    whereArgs: [fish, oid],
    limit: 1,
  );
  final old = previous.isEmpty ? null : previous.single;
  if (old == null &&
      row['paid_by'] == null &&
      !(source == _MediaSource.receipt &&
          (islandMicros(row['spent_yuan']) ?? 0) > 0) &&
      phase != 'refused' &&
      phase != 'refunded') {
    return;
  }
  if (const {'refused', 'refunded'}.contains(old?['state']) ||
      old?['state'] == 'done' && phase != 'done' && phase != 'refunded') {
    return;
  }
  final category = _mediaCategory(row);
  final stamp = islandEpoch(row['created']) ?? islandEpoch(row['ts']);
  await db.insert('media_orders', {
    'fish': fish,
    'oid': oid,
    'state': phase,
    'category':
        old == null ||
            old['category'] == 'unknown' ||
            old['category'] == 'photo_unspecified' &&
                (category == 'photo' || category == 'art')
        ? category
        : old['category'],
    // Finished photos can carry their delivery date. Keep the original
    // order week even when the album updates on a later Monday.
    'week':
        old?['week'] ??
        (stamp == null
            ? null
            : islandWeek(
                DateTime.fromMillisecondsSinceEpoch(stamp, isUtc: true),
              )),
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}

/// Reconcile both callbacks and the next album snapshot. Matching uses the
/// original ref or a server order id, never a coincident name or timestamp.
Future<void> _mediaSettle(
  DatabaseExecutor db,
  String fish,
  Map data,
  String phase, {
  String? ref,
  String? optionDetail,
  _MediaSource source = _MediaSource.local,
}) async {
  if (isGalleryRetail(data)) return;
  final oid = data['order_id'];
  final payer = data['paid_by'];
  if (data['_staleRead'] == true ||
      !_mediaCny(data) ||
      (data['fish_id'] != null && data['fish_id'] != fish) ||
      (payer != null && (payer is! Map || payer['fish_id'] != fish))) {
    return;
  }
  // The island may return an embedded order's id after the turn ACK.
  // Bind only by a trusted turn reference or the already bound order id.
  final turnId = data['turn_id'];
  final identity = turnId is String && turnId.isNotEmpty ? turnId : data['ref'];
  if (ref == null && identity is String && identity.isNotEmpty) {
    ref = _embeddedRef(identity);
  }
  if (oid == null ? ref == null : !_mediaId(oid)) return;
  if (phase == 'done' && data['ok'] == false) return;
  final keys = {'ref': ?ref, 'oid': ?oid};
  final rows = await db.query(
    'island_media_requests',
    where: 'fish=? AND (${keys.keys.map((key) => "$key=?").join(" OR ")})',
    whereArgs: [fish, ...keys.values],
    limit: 2,
  );
  if (rows.isEmpty) {
    if (source != _MediaSource.local) {
      await _externalMediaOrder(db, fish, data, phase, source);
    }
    return;
  }
  // Two different requests, or a reused ref with a different order id.
  if (rows.length != 1) return;
  final old = rows.single;
  // A receipt can precede the HTTP response. A later unnumbered refusal
  // must not erase an order that the island has already accepted.
  if (phase == 'refused' &&
      source == _MediaSource.local &&
      (old['phase'] != 'sending' || old['oid'] != null)) {
    return;
  }
  ref = old['ref'] as String;
  final kind = old['category'] as String;
  final embedded = ref.startsWith('em_');
  if (embedded && turnId is String && _embeddedRef(turnId) != ref) return;
  if ((data['ref'] != null &&
          data['ref'] != ref &&
          !(embedded &&
              (old['oid'] == oid && oid != null ||
                  identity is String && _embeddedRef(identity) == ref))) ||
      (old['oid'] != null && oid != null && old['oid'] != oid)) {
    return;
  }
  final family = kind == 'art' ? 'photo' : kind;
  for (final key in ['kind', 'action', 'what']) {
    final value = _mediaFamily(data[key]);
    if (value != null && value != family) return;
  }
  if (family == 'photo' &&
      (kind == 'art' && data['style'] == 'plain' ||
          kind == 'photo' && data['style'] == 'art')) {
    return;
  }
  if (const {'cancelled', 'refused', 'refunded'}.contains(old['phase']) ||
      old['phase'] == 'making' && phase == 'unknown') {
    return;
  }
  final done = phase == 'done';
  if (old['phase'] == 'done' && !done && phase != 'refunded') {
    // A ref-only event can beat the POST response. The acknowledgement
    // may supply its missing id, never its final price or an older phase.
    if (old['oid'] != null || oid == null || phase != 'making') return;
    phase = 'done';
  }
  final finalId = _mediaId(oid) ? oid as String : old['oid'] as String?;
  if (finalId != null) {
    final previous = await db.query(
      'media_orders',
      where: 'fish=? AND oid=?',
      whereArgs: [fish, finalId],
    );
    final stored = previous.isEmpty ? null : previous.single['state'];
    if (stored == 'refunded' || stored == 'refused') {
      phase = stored as String;
    } else if (stored == 'done' && phase != 'refunded') {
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
  // A later album delivery often omits how the photo was produced.
  // Keep the service's substitution notice until a refusal or refund.
  final summary = _mediaSummary(kind, phase);
  if (family == 'photo' && !released && optionDetail == null) {
    await db.rawUpdate(
      'UPDATE island_decisions SET state=?, detail=? || '
      "CASE WHEN instr(detail, char(10))>0 THEN substr(detail,instr(detail,char(10))) ELSE '' END "
      'WHERE fish=? AND key=?',
      [_mediaState(phase), summary, fish, ref],
    );
  } else {
    await db.update(
      'island_decisions',
      {
        'state': _mediaState(phase),
        'detail': released || optionDetail == null
            ? summary
            : '$summary\n$optionDetail',
      },
      where: 'fish=? AND key=?',
      whereArgs: [fish, ref],
    );
  }
  if (family == 'photo') {
    await _settlePhotoOption(db, fish, ref, data, phase);
  }
  if (phase == 'done' || released) {
    await _enqueueSettledIslandImage(db, fish, ref, finalId ?? '', phase);
  }
  // Completion and final pricing can arrive separately. Keep the full
  // reservation until the first verified positive final amount, then ignore
  // replayed prices. An explicit refund can still release a settled charge.
  final paid = source == _MediaSource.album && payer == null
      ? null
      : islandMicros(data['spent_yuan'] ?? data['price_yuan']);
  if (released || done && paid != null && paid > 0) {
    await db.update(
      'island_spend_holds',
      {'confirmed': 1, 'micros': released ? 0 : paid},
      where: released
          ? 'fish=? AND turn=?'
          : 'fish=? AND turn=? AND confirmed=0',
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
  final action = row['action'];
  final parent = row['turn_id'] ?? row['ref'];
  if (ref == null &&
      parent is String &&
      parent.isNotEmpty &&
      (row['order'] is Map || row['media'] is Map || row['photo'] is Map)) {
    await _embeddedReceipt(db, fish, parent, row);
  }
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
  await _mediaSettle(
    db,
    fish,
    row,
    phase,
    ref: ref,
    source: _MediaSource.receipt,
  );
}

Future<void> settleIslandMedia(
  DatabaseExecutor db,
  String fish,
  Map album,
) async {
  if (album['_staleRead'] == true ||
      album['ok'] == false ||
      !_mediaCny(album) ||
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
        source: _MediaSource.album,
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
    _ => row['state'] == 'finding' ? 'making' : row['state'],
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
Map<String, Object?> _mediaWire(
  String kind,
  Map args,
  String ref,
  Map bonds,
  String? request,
) {
  String field(String name, int limit, {bool required = false}) {
    final explicit =
        request == null || !const {'post', 'words', 'occasion'}.contains(name)
        ? null
        : _requestedCaption(request, name);
    final raw = explicit ?? args[name];
    if (!required && (raw == null || raw == '')) return '';
    // A catalog title is not an invitation. Still reject keys, contact
    // details and control characters, including those labelled as a title.
    if (name == 'title' || name == 'singer') {
      if (raw is String &&
          raw.trim().isNotEmpty &&
          raw.runes.length <= limit &&
          !RegExp(
            r'[\x00-\x1f{}<>]|fbo_|isk_|sk-|https?://|www\.|\d{8,}|接入码|密码|验证码|密钥|联系方式|手机号|聊天记录',
            caseSensitive: false,
          ).hasMatch(raw)) {
        return raw.trim();
      }
    } else {
      final text = IslandTurnPolicy.speechWord(raw, limit);
      if (text.isNotEmpty &&
          !RegExp(r'我的?秘密|私密|保密|不能外传|不许外传|银行卡|验证码|接入码').hasMatch(text)) {
        return text;
      }
    }
    throw const IslandError('这份订单的内容不合适或缺少必要信息，我还没提交。');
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
      'words',
      'occasion',
    ] else if (kind == 'paint') ...[
      'wish',
      'occasion',
      'venue_id',
      'to',
    ] else ...[
      'scene',
      'with',
      'recipe',
      'studio',
      'post',
      'post_to',
      'occasion',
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
    _photoOptions(
      args,
      result,
      request == null ? null : _withoutCaptions(request),
    );
    final scene = field('scene', 120);
    if (scene.isNotEmpty) result['scene'] = scene;
    final occasion = field('occasion', 20);
    if (occasion.isNotEmpty) result['occasion'] = occasion;
    // A request to take a photo or send it privately does not imply
    // publication. An autonomous post is the fish's own public decision.
    if (request == null || _photoPublication(request)) {
      final post = field('post', 40);
      final audience = args['post_to'];
      if (audience != null &&
          (post.isEmpty ||
              audience != 'shop' ||
              request != null && !_includeShopRegulars(request))) {
        throw const IslandError('未确认要额外分享给熟客，没提交这笔拍照订单。');
      }
      if (post.isNotEmpty) {
        result['post'] = post;
        if (audience == 'shop') result['to'] = 'shop';
      } else if (request != null) {
        throw const IslandError('要拍照并发动态，还需要一条配文，未提交。');
      }
    }
  } else if (kind == 'song') {
    result['to'] = friend(args['to']);
    result['title'] = field('title', 80, required: true);
    final singer = field('singer', 60);
    if (singer.isNotEmpty) result['singer'] = singer;
    final words = field('words', 20);
    if (words.isNotEmpty) result['words'] = words;
    final occasion = field('occasion', 20);
    if (occasion.isNotEmpty) {
      result['occasion'] = switch (occasion.toLowerCase()) {
        '生日' || '生日快乐' || 'birthday' => 'birthday',
        '和好' || '和解' || 'makeup' => 'makeup',
        '庆祝' || '恭喜' || '祝福' || 'celebrate' => 'celebrate',
        _ => throw const IslandError('点歌场合可选生日、和好或庆祝，没有发出订单。'),
      };
    }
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
    final occasion = field('occasion', 20);
    if (occasion.isNotEmpty) result['occasion'] = occasion;
  }
  return result;
}

// POST song first charges ¥1 and refunds the difference later. This is a
// minimum reservation, never a substitute for a quote or a server cap.
int _mediaReserveMicros(String kind, int? quoted, int fallback) {
  final amount = quoted ?? fallback;
  return kind == 'song' && amount < 1000000 ? 1000000 : amount;
}

// The host's bill includes exchanges into the wallet. Its daily limit
// still applies to that bill, but the app counts coins only when spent.
// Without wallet evidence keep the pre-wallet accounting for this day.
Future<int?> _walletLocalLeft(
  DatabaseExecutor db,
  String fish,
  DateTime now, {
  String? except,
}) async {
  if (!await IslandCoinLedger.active(db, fish, now)) return null;
  final summary = await IslandCoinLedger.summary(db, fish, now, except: except);
  return summary['localLeftMicros'] as int;
}

Future<void> _dateUndatedMedia(
  DatabaseExecutor db,
  String fish,
  String week,
) async {
  await db.rawUpdate(
    "UPDATE media_orders SET week=? WHERE fish=? AND week IS NULL AND state='done'",
    [week, fish],
  );
}

Future<bool?> _reserveMedia(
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
  int? ownerLimit,
  String beforeBill,
  _PhotoOption? option,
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
  final limits = {
    ...islandQuotas,
    ...jsonDecode(row['quotas'] as String) as Map,
  };
  final week = islandWeek(now), day = _islandSpendDay(now);
  // An older order may have settled while these responses were in flight
  // or while reconciling the album above. Commit that correction, but never
  // combine a pre-payment remote bill with a post-payment local ledger.
  if (beforeBill != await IslandStore.settledSnapshot(txn, fish, day)) {
    return null;
  }
  final count = Sqflite.firstIntValue(
    await txn.rawQuery(
      "SELECT count(*) FROM media_orders WHERE fish=? AND "
      "(category=? OR category='unknown' OR (category='photo_unspecified' AND ? IN ('photo','art'))) "
      "AND (week=? OR state='making' OR week IS NULL) AND state NOT IN ('refunded','refused')",
      [fish, kind, kind, week],
    ),
  )!;
  if (count >= limits[kind]) {
    throw const IslandError('本周这一项没有剩余次数了，待核实的订单也会占用次数。');
  }
  if (count + await _unassignedMaking(txn, fish, kind, album) >= limits[kind]) {
    throw const IslandError('岛上还有未标明付款人的在制订单，等相册确认后再核对这类名额。');
  }
  final pending = await txn.query(
    'island_media_requests',
    columns: ['ref'],
    where:
        "fish=? AND category=? AND phase IN ('reserved','unknown','sending')",
    whereArgs: [fish, kind],
    limit: 1,
  );
  if (pending.isNotEmpty) {
    throw const IslandError('这类订单还有一笔未核实，可以在活动窗核对，我没重复提交。');
  }
  final ledger = await IslandStore.spendLedger(txn, fish, day, spent);
  final held = ledger.held, floor = ledger.floor, base = ledger.base;
  final localLeft = await _walletLocalLeft(txn, fish, now) ?? (local - base);
  final serverLeft = serverCap == null ? null : serverCap - base;
  // The official social budget covers all three media APIs. An unquoted
  // order can fit when even the entire remaining hard cap fits our limits.
  // The song endpoint separately guarantees a ¥1 deposit with change back.
  final socialBound =
      socialLeft > 0 &&
      socialLeft <= localLeft &&
      held == 0 &&
      socialLeft <= balance &&
      (serverLeft == null || socialLeft <= serverLeft);
  if (quoted == null &&
      !socialBound &&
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
  final reserve = _mediaReserveMicros(
    kind,
    quoted,
    socialBound ? socialLeft : (serverLeft ?? 0),
  );
  if (ownerLimit != null && reserve > ownerLimit) {
    throw const IslandError('这笔订单的预扣金额会超过你说的上限，没有提交。');
  }
  if (reserve <= 0 ||
      reserve > localLeft ||
      serverLeft != null && reserve > serverLeft ||
      held + reserve > balance ||
      held + reserve > socialLeft) {
    throw const IslandError('今天剩余的饭票或社交预算不足以覆盖这笔订单，我还没提交。');
  }
  if (option != null) {
    await option.reserve(
      txn,
      fish,
      ref,
      epoch,
      now,
      reserve,
      localLeft,
      ownerLimit,
    );
  }
  await txn.insert('island_media_requests', {
    'fish': fish,
    'ref': ref,
    'category': kind,
    'week': week,
    'phase': 'reserved',
    'reserved_until': now
        .add(const Duration(minutes: 1))
        .millisecondsSinceEpoch,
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
    if (!autonomous &&
        islandOwnerReadOnly(
          _withoutCaptions(ownerRequest).replaceAll(RegExp('《[^《》]*》'), '曲名'),
        )) {
      return '只是询问，未提交订单。';
    }
    if (!autonomous && !islandOwnerOrdersMedia(kind, ownerRequest)) {
      return '我还没在岛上下单。';
    }
    final binding = await _require(nonce, enabled: true);
    final fish = binding['id'] as String, token = binding['token'] as String;
    final ref =
        'med_${const Uuid().v5(Namespace.url.value, 'fishbowl/media/$fish/$messageId').replaceAll('-', '').substring(0, 24)}';
    final db = await store.db;
    final start = clock();
    final profile = await store.profile(fish, withBudget: false);
    final epoch = profile['epoch'] as int;
    final title = islandQuotaLabels[kind]!;
    bool sent = false, reserved = false;
    Future<({String state, String detail})?> existing() async {
      final rows = await db.query(
        'island_media_requests',
        where: 'fish=? AND ref=?',
        whereArgs: [fish, ref],
      );
      if (rows.isEmpty) return null;
      final phase = rows.single['phase'] as String;
      return (
        state: _mediaState(phase),
        detail: _mediaSummary(rows.single['category'] as String, phase),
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
        // Once sent, only the settlement transaction can move this entry
        // forward. A late acknowledgement must not overwrite a newer event.
        if (!sent) {
          await store.decision(
            fish,
            ref,
            clock(),
            title,
            detail,
            state: status,
          );
        }
      } catch (_) {
        /* A failed diagnostic must not cause another charge. */
      }
      return detail;
    }

    Future<String> reportSent() async {
      try {
        final saved = await existing();
        if (saved != null) return report(saved.state, saved.detail);
      } catch (_) {
        // Do not retry a POST when its result cannot be read.
      }
      return _mediaSummary(kind, 'unknown');
    }

    Future<bool> stopped() async =>
        await cancelled() ||
        !await activeBinding(nonce) ||
        (await store.profile(fish, withBudget: false))['epoch'] != epoch ||
        _islandSpendDay(clock()) != _islandSpendDay(start) ||
        clock().difference(start) > const Duration(minutes: 1);
    Future<void> settle(String phase, [Map data = const {}]) =>
        db.transaction((txn) => _mediaSettle(txn, fish, data, phase, ref: ref));
    try {
      await db.transaction(
        (txn) => IslandStore.expireMediaReservations(txn, fish, start),
      );
      final known = await existing();
      if (known != null) return known.detail;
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

      final beforeBill = await IslandStore.settledSnapshot(
        db,
        fish,
        _islandSpendDay(start),
      );
      final responses = await Future.wait([
        for (final t in [
          IslandRead.status,
          IslandRead.settings,
          IslandRead.social,
          IslandRead.album,
          IslandRead.spending,
          if (args['to'] != null || args['with'] != null) IslandRead.bonds,
        ])
          t == IslandRead.album
              ? _readIslandAlbum(fish, token)
              : client.read(t, token),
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
          prefs['social_day_cents'] == 0 ||
          prefs['social_day_cents_effective'] == 0 ||
          prefs['day_cap_cents'] != null &&
              (prefs['day_cap_cents'] is! int || prefs['day_cap_cents'] < 0) ||
          spent == null ||
          balance == null ||
          socialLeft == null ||
          !_mediaCny(social) ||
          album['items'] is! List) {
        throw const IslandError('岛服暂停了行动，或无法核实余额、相册和限额，我先不下单。');
      }
      final fields = _mediaWire(
        kind,
        args,
        ref,
        responses.length == 6 ? responses[5] : const {},
        autonomous ? null : ownerRequest,
      );
      if (!autonomous) {
        _checkMediaDetails(
          kind,
          ownerRequest,
          fields,
          responses.length == 6 ? responses[5] : const {},
        );
      }
      // The choice to revisit the same companions belongs to the fish.
      // Only the actual weekly quotas and spending ledger gate a new photo.
      final venue = fields['venue_id'] as String? ?? '';
      final optionKey = fields['recipe'] != null ? 'recipe' : 'studio';
      final option = fields[optionKey] == null
          ? null
          : _PhotoOption(optionKey, fields[optionKey] as String);
      final pages = <Map>[social];
      if (packet != null) {
        final scene = IslandTurnPolicy.socialScene(packet);
        if (scene['社交'] is Map) pages.add(scene['社交'] as Map);
        if (scene['拍照点歌'] is Map && _mediaCny(scene)) {
          pages.add({'拍照点歌': scene['拍照点歌']});
        }
      }
      var price = _mediaQuote(kind, venue, pages);
      if (price == null &&
          kind == 'song' &&
          social['点歌'] == null &&
          !social.containsKey('media_prices') &&
          !social.containsKey('prices')) {
        // The official base song endpoint precharges exactly ¥1 and refunds
        // any difference. No optional surcharges are sent by _mediaWire.
        price = 1000000;
      }
      for (final page in pages) {
        option?.inspect(page);
      }
      if ((price == null || option != null && option.fee == null) &&
          !await stopped()) {
        final guide = await client.look(token, '价');
        check(guide);
        price ??= _mediaQuote(kind, venue, [guide]);
        option?.inspect({...guide, 'topic': '价'});
      }
      if (kind == 'paint' && price == null && !await stopped()) {
        final directory = await client.paintShops(token);
        check(directory);
        final shops =
            directory['shops'] ??
            directory['venues'] ??
            directory['paint_shops'] ??
            directory['画铺'];
        if (shops is List &&
            shops.whereType<Map>().any(
              (shop) =>
                  shop['venue_id'] == venue &&
                  (shop['open'] == false ||
                      shop['commission'] == false ||
                      shop['accepting'] == false),
            )) {
          throw const IslandError('这家画铺暂不接定制，没有下单。');
        }
        if (_mediaCny(directory) && (shops is List || shops is Map)) {
          price = _mediaQuote(kind, venue, [
            {'画铺': shops},
          ]);
        }
      }
      final cappedInCoins =
          !autonomous &&
          _withoutCaptions(
            ownerRequest,
          ).replaceAll(RegExp('《[^《》]*》'), '').contains('鲸币');
      Map? wallet;
      if (option != null) {
        if (!option.verified && !await stopped()) {
          final shops = await client.look(
            token,
            '店',
            filters: {'query': option.id},
          );
          check(shops);
          option.inspect({...shops, 'topic': '店'});
        }
        if (!option.verified &&
            (autonomous ||
                !ownerRequest.toLowerCase().contains(
                  option.id.toLowerCase(),
                ))) {
          throw const IslandError('这次还没在岛服核实选中的摄影店或方子，没有下单。');
        }
      }
      if ((option != null && option.fee != 0 || cappedInCoins) &&
          !await stopped()) {
        final budget = await IslandCoinLedger.summary(db, fish, start);
        if (budget['coinRateDay'] == null) {
          wallet = await client.read(IslandRead.myIsland, token);
          check(wallet);
        }
      }
      if (await stopped()) return '已停止下单。';
      // A fresh per-fish exchange is wallet funding, not a local purchase.
      // Keep the server's own day cap based on its unmodified bill.
      await _cacheWallet(fish, epoch, start, wallet, bill);
      // Charge an undated completed order against one week only. This must
      // survive when its final slot subsequently blocks the new reservation.
      await db.transaction((txn) async {
        await IslandStore.mergeMediaOrders(txn, fish, album);
        await _dateUndatedMedia(txn, fish, islandWeek(start));
      });
      if (await stopped()) return '已停止下单。';
      final cap = prefs['day_cap_cents'] as int?;
      final admission = await db.transaction((txn) async {
        final rate = cappedInCoins
            ? (await IslandCoinLedger.summary(txn, fish, start))['coinRateDay']
            : null;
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
          autonomous
              ? null
              : _ownerOrderLimit(ownerRequest, islandMicros(rate)),
          beforeBill,
          option,
        );
        if (admitted == true && !autonomous) {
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
      if (admission == null) {
        // The gateway may replay the same bill for 15 seconds. Do not spin
        // or issue a second order based on that cached response.
        return report('未提交', '刚有其他订单结算，岛上账单还在更新。这笔没下单，稍后可重新核对。');
      }
      reserved = admission;
      if (!reserved) return (await existing())?.detail ?? '不重复提交这笔订单。';
      await report('待核实', _mediaSummary(kind, 'unknown'));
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
      final claimed = await db.transaction((txn) async {
        final claimed = await txn.rawUpdate(
          "UPDATE island_media_requests SET phase='sending' "
          "WHERE fish=? AND ref=? AND phase='reserved' AND reserved_until>? "
          'AND EXISTS (SELECT 1 FROM fish WHERE id=? AND enabled=1 AND epoch=? '
          'AND (?=0 OR autonomous=1))',
          [
            fish,
            ref,
            clock().millisecondsSinceEpoch,
            fish,
            epoch,
            autonomous ? 1 : 0,
          ],
        );
        if (claimed == 1 && option != null) {
          final mark = await txn.rawUpdate(
            "UPDATE island_coin_orders SET phase='sent',sent_at=? WHERE fish=? AND turn=? AND phase='reserved' AND epoch=? AND expires>?",
            [
              clock().millisecondsSinceEpoch,
              fish,
              ref,
              epoch,
              clock().millisecondsSinceEpoch,
            ],
          );
          if (mark != 1) throw const IslandError('附加费用的预留状态已经改变，未下单。');
        }
        return claimed;
      });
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
            ack['ref'] != null && ack['ref'] != ref ||
            ack['style'] != null && ack['style'] != fields['style'] ||
            const ['kind', 'action'].any(
              (key) =>
                  ack[key] != null &&
                  _mediaFamily(ack[key]) != _mediaFamily(path),
            )) {
          break checkAck;
        }
        if (_mediaPostRefused(ack)) {
          await settle('refused');
          return reportSent();
        }
        if (ack['_mediaStatus'] != 200 || !_mediaId(ack['order_id'])) {
          break checkAck;
        }
        final phase = switch (ack['state']) {
          'done' when ack['ok'] != false => 'done',
          'refunded' => 'refunded',
          'making' ||
          'finding' ||
          'queued' ||
          'accepted' when ack['ok'] != false => 'making',
          _ => 'unknown',
        };
        final notices = <String>[];
        if (phase == 'making' || phase == 'done') {
          if (option != null) notices.add(_photoOptionDetail(option, ack));
          if (fields.containsKey('post')) {
            notices.add(
              ack['post_skipped'] != null && ack['post_skipped'] != false
                  ? '岛服未接受随照片发布动态的请求，照片订单保留。'
                  : '已附带鲸遇动态请求，是否发布以岛服后续回执为准。',
            );
          } else if (args['post'] != null &&
              (kind == 'photo' || kind == 'art')) {
            notices.add('只按要求拍照，没有公开发布。');
          }
        }
        final notice = notices.isEmpty ? null : notices.join('');
        await db.transaction(
          (txn) => _mediaSettle(
            txn,
            fish,
            ack,
            phase,
            ref: ref,
            optionDetail: notice,
          ),
        );
        final summary = await reportSent();
        if (notice != null && summary == _mediaSummary(kind, phase)) {
          return summary + notice;
        }
        return summary;
      }
      await settle('unknown');
      return reportSent();
    } catch (e) {
      if (reserved) {
        try {
          await settle(sent ? 'unknown' : 'cancelled');
        } catch (_) {
          /* Keep persisted reservation. */
        }
      }
      if (sent) return reportSent();
      return report('未提交', e is IslandError ? e.message : '暂时核实不了岛上订单，这次没有提交。');
    }
  }
}
