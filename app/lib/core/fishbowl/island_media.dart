part of 'island_service.dart';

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

bool _mediaCny(Map source) =>
    (source['currency'] == null ||
        const {'CNY', '元', '人民币'}.contains(source['currency'])) &&
    source['unit'] != '鲸币';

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
  'paint_commission' ||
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
  bool commission = false,
  DateTime? observedAt,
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
  if (observedAt != null &&
      phase != old['phase'] &&
      const {'done', 'refunded', 'refused'}.contains(phase)) {
    // A slow order is still worth reporting when it actually finishes.
    // Duplicate receipts must not keep renewing the notification window.
    // Refund after completion is a new fact, not a replay of the photo.
    await db.rawUpdate(
      "UPDATE island_media_reports SET born=MAX(born,?),report='pending' "
      "WHERE fish=? AND ref=? AND (report='pending' OR ?=1) "
      "AND epoch=(SELECT epoch FROM fish WHERE id=? AND enabled=1)",
      [
        observedAt.millisecondsSinceEpoch,
        fish,
        ref,
        phase == 'refunded' ? 1 : 0,
        fish,
      ],
    );
  }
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
  if (released ||
      (phase == 'done' && !commission && data['pictures'] is! List)) {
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
    'done' || 'completed' when row['ok'] == true => 'done',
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
      final phase = _mediaEventPhase(row);
      if (!const {'done', 'making', 'finding', 'refunded'}.contains(phase)) {
        continue;
      }
      // Official refs need not use +578's med_ prefix. Pair the order
      // before importing outside activity to avoid a second weekly slot.
      await _observeDshReceipt(db, fish, row, DateTime.now(), album: true);
      final ref = row['ref'];
      await _mediaSettle(
        db,
        fish,
        row,
        phase as String,
        ref: _mediaRef(ref),
        source: _MediaSource.album,
      );
    }
  }
}

Object? _mediaEventPhase(Map row) => switch (row['what']) {
  'photo_done' || 'song_done' || 'paint_done' => 'done',
  'photo_refunded' || 'song_refunded' || 'paint_refunded' => 'refunded',
  _ => switch (row['state']) {
    'finding' => 'making',
    'completed' => 'done',
    _ => row['state'],
  },
};

Future<void> recordIslandMediaEvent(
  DatabaseExecutor db,
  String fish,
  Map data,
) async {
  final order = data['order'];
  final row = {if (order is Map) ...order, ...data};
  final phase = _mediaEventPhase(row);
  if (!const {'done', 'making', 'refunded'}.contains(phase)) return;
  await _mediaSettle(
    db,
    fish,
    row,
    phase as String,
    ref: _mediaRef(row['ref']),
  );
}
