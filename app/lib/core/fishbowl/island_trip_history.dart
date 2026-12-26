part of 'island_service.dart';

const _changedRoute = '已改道';
const _unverifiedEnd = '已结束·未核实';
const _rerouteReason = '新行程已受理，原目的地未确认到达。';
const _expiryReason = '行程已结束，未取得到达回执。';
const _historicalEnds = {_changedRoute, _unverifiedEnd};
const _directWindow = Duration(hours: 2);
const _agencyWindow = Duration(hours: 6);
const _openTrips = {'处理中', '待核对', '已交回合', '已受理', '在路上', '进行中'};

String _ownerDecision(String ref) {
  if (RegExp(r'^go_[0-9a-f]{64}$').hasMatch(ref)) {
    return 'dsh:${ref.substring(3)}';
  }
  return ref.startsWith('time_dsh_') ? 'dsh:${_dshHash('timed:$ref')}' : ref;
}

// Keep the route identity local. A turn can contain several stops, but a
// receipt with a turn ID alone must not complete them all. The old title
// shows at most three destinations and is never a source of positive proof.
String? _routeProgress(Map payload, {Map? direct}) {
  if (direct != null) {
    final place = islandText(direct['to'], 80);
    return jsonEncode({
      'mode': ?IslandTravel.mode(direct),
      if (place.isNotEmpty) 'stops': [_dshHash(_canonicalAddress(place))],
    });
  }
  final wake = payload['wake'];
  final plan = wake is Map && wake['plan'] is Map ? wake['plan'] : payload['plan'];
  final stops = plan is Map ? plan['stops'] : null;
  if (stops is! List || stops.isEmpty || stops.length > 32) return null;
  final ids = <String>[];
  for (final s in stops) {
    final place = s is Map ? islandText(s['go'], 80) : '';
    if (place.isEmpty) return null;
    ids.add(_dshHash(_canonicalAddress(place)));
  }
  return jsonEncode({'stops': ids});
}

// A turn may include shop, social and movement events. A valid turn ID
// cannot by itself establish either a failed trip or a successful arrival.
// Apply the same checks to poll results, live events and immediate replies.
Future<({Map row, String request})?> _tripEvidence(
  DatabaseExecutor db, String fish, String key, int born, Map row,
  Map<String, dynamic>? travel, {
  required bool submission,
}) async {
  final link = (await db.rawQuery('''
    SELECT i.request FROM island_dsh_ids i JOIN island_dsh_effects e
      ON e.fish=i.fish AND e.request=i.request
    JOIN fish f ON f.id=i.fish AND f.epoch=e.epoch AND f.enabled=1 AND f.autonomous=1
    WHERE i.fish=? AND i.scope='decision' AND i.value=?
  ''', [fish, key])).singleOrNull;
  if (link == null) return null;
  final request = link['request'] as String;
  final stops = travel?['stops'];
  final tid = key.substring('turn:'.length);
  bool valid(Map item) {
    if (item['stale'] == true || item['_staleRead'] == true ||
        item['fish_id'] != null && item['fish_id'] != fish ||
        item['turn_id'] != null && item['turn_id'] != tid) return false;
    final at = islandEpoch(item['ts']);
    return item['ts'] == null || at != null && at >= born - 1500;
  }
  if (!valid(row)) return null;
  final parts = row['receipts'];
  final nested = row['receipt'];
  final items = parts is List && parts.isNotEmpty
      ? parts.whereType<Map>() : [if (nested is Map) nested else row];
  final eligible = <Map>[];
  for (final part in items) {
    if (!valid(part)) continue;
    final action = part['action'];
    if (!IslandTravel.itinerary(action)) {
      if (submission && identical(part, row) && action == null) {
        return (row: row, request: request);
      }
      continue;
    }
    final places = islandReceiptPlaces(part);
    if (stops is List && places.isNotEmpty &&
        !places.any((p) => stops.contains(_dshHash(_canonicalAddress(p))))) {
      continue;
    }
    final ids = <_DshId>{};
    for (final layer in [row, part]) {
      for (final field in ['receipt_id', 'turn_id', 'ref', 'order_id']) {
        final id = _dshLedgerId(layer[field]);
        if (id == null) continue;
        final scope = switch (field) {
          'receipt_id' => 'receipt',
          'order_id' => 'order',
          _ => 'wire',
        };
        ids.add((scope, id));
      }
    }
    final linked = await _dshLinked(db, fish, ids);
    if (linked.any((other) => other != request)) continue;
    eligible.add(part);
  }
  if (eligible.isEmpty) return null;
  return (row: parts is List && parts.isNotEmpty ? {...row, 'receipts': eligible} : row,
      request: request);
}

String _routeStage(
  Map<String, dynamic>? travel,
  Map row,
  String stage,
) {
  final stops = travel?['stops'];
  if (travel == null || stops is! List || stops.isEmpty) {
    // No complete stop list survived this older entry. An unrelated
    // arrival on the turn must never certify even one destination.
    return _successfulStages.contains(stage) ? '已受理' : stage;
  }
  final reached = <int>{
    if (travel['reached'] is List)
      ...(travel['reached'] as List).whereType<int>(),
  };
  final seen = <String>{
    if (travel['events'] is List)
      ...(travel['events'] as List).whereType<String>(),
  };
  final aliases = <String>{
    if (travel['aliases'] is List) ...(travel['aliases'] as List).whereType<String>(),
  };
  final rows = row['receipts'] is List
      ? (row['receipts'] as List).whereType<Map>()
      : [if (row['receipt'] is Map) row['receipt'] as Map else row];
  for (final item in rows) {
    if (!IslandTravel.itinerary(item['action']) ||
        islandReceiptStage(item) != '已到达') continue;
    final places = islandReceiptPlaces(item)
        .map((v) => _dshHash(_canonicalAddress(v))).toList();
    final matches = places.where(stops.contains).toSet();
    if (matches.length != 1) continue;
    final id = matches.single;
    final indices = [
      for (var i = 0; i < stops.length; i++)
        if (stops[i] == id) i,
    ];
    final rid = _islandId(item['receipt_id']);
    // Repeated visits require distinct receipts. A replay is not a new stop.
    if (indices.length > 1 && rid == null) continue;
    final event = _dshHash(rid ?? 'place:$id');
    if (seen.contains(event)) continue;
    final index = indices.where((i) => !reached.contains(i)).firstOrNull;
    if (index == null) continue;
    seen.add(event);
    reached.add(index);
    // The activity row stores only the first place (often a public name),
    // even when a different field in the same arrival proved the plot ID.
    if (places.first != id) aliases.add(places.first);
  }
  if (aliases.isNotEmpty) travel['aliases'] = aliases.toList();
  travel['reached'] = reached.toList();
  travel['events'] = seen.toList();
  if (reached.length == stops.length) return '已到达';
  if (reached.isNotEmpty) return '部分完成';
  return _successfulStages.contains(stage) ? '已受理' : stage;
}

// A separator alone can also introduce a qualifier like “·附近”.
final _islandPlaceActivity = RegExp(
  r'\s*(?:[·（(]\s*)?(?:正在\s*)?(?:看书|读书|翻书|选书|买书|喝茶|喝咖啡|吃饭|打工|拍照|聊天|休息|散步|等人)',
);

// A target or passing reference in a paragraph is not a location fix. The
// snapshot is read by the normal refresh; never launch another look request.
bool _atCurrentDestination(
  String fish,
  String destination,
  int born,
  int expires,
  int? snapshotAt,
  Map? status,
  Map? look,
) {
  if (snapshotAt == null || snapshotAt <= born || snapshotAt > expires ||
      status == null || status['fish_id'] != fish ||
      status['_staleRead'] == true || status['stale'] == true ||
      status['ok'] == false || destination.isEmpty) return false;
  final isle = status['isle'];
  bool moving(Map source) =>
      const ['moving', 'traveling', 'travelling', 'en_route', 'in_transit']
          .any((key) => source[key] == true || source[key] == 1) ||
      const {'moving', 'traveling', 'en_route', 'in_transit'}
          .contains(source['state']) ||
      source['to'] != null && source['to'] != '';
  if (isle is! Map || isle['here'] != true ||
      moving(status) || moving(isle) || isle['stale'] == true ||
      isle['_staleRead'] == true || look != null && moving(look)) return false;
  final current = _canonicalAddress(destination);
  final line = islandText(status['now_line'], 160);
  if (RegExp(r'在路上|前往|赶往|路过|预计|准备去|正要去|尚未|还没|出发').hasMatch(line)) {
    return false;
  }
  final places = <String>{};
  for (final source in [isle, if (look != null) look]) {
    if (source['ok'] == false || source['_staleRead'] == true ||
        source['stale'] == true || source['moving'] == true ||
        source['in_transit'] == true ||
        source['fish_id'] != null && source['fish_id'] != fish) continue;
    final stamp = source['as_of'] ?? source['now_at'] ?? source['ts'] ??
        (identical(source, isle) ? status['now_at'] : null);
    final at = stamp == null ? snapshotAt : islandEpoch(stamp);
    if (at == null || at <= born || at > snapshotAt + 1500 ||
        snapshotAt - at > 90000) continue;
    final loc = source['current_place'] ?? source['current_location'] ?? source['where'];
    if (loc == null) continue;
    if (loc is Map && moving(loc)) return false;
    final names = islandReceiptPlaces({'where': loc});
    if (names.isEmpty) continue;
    if (!names.map(_canonicalAddress).contains(current)) return false;
    places.add(current);
  }
  final lineAt = islandEpoch(status['now_at']);
  if (lineAt != null && lineAt > born && lineAt <= snapshotAt + 1500 &&
      snapshotAt - lineAt <= 90000) {
    final exact = RegExp(r'^(?:你|我)?(?:当前|现在|正)?(?:在|已到达|已抵达)\s*([^，。！；\n]+)[。！]?$')
        .firstMatch(line);
    if (exact != null) {
      final stated = _canonicalAddress(exact[1]!.trim());
      if (stated == current) return true;
      // A line like “在书店看书” can describe the activity at a verified
      // location. Never infer it from a prefix alone (“书店街”, “书店附近”).
      return places.isNotEmpty &&
          stated.startsWith(current) &&
          _islandPlaceActivity.matchAsPrefix(stated, current.length) != null;
    }
  }
  return places.isNotEmpty;
}

// The public place appended by the receipt parser has priority over its
// descriptive text. A sentence mentioning a different stop is not proof.
bool _storedTripMatches(String detail, String to) {
  if (to.isEmpty) return false;
  final last = detail.split(' · ').last.trim();
  if (last.startsWith('地点：')) {
    return _canonicalAddress(last.substring(3).trim()) == _canonicalAddress(to);
  }
  if (detail.contains('地点：')) return false;
  return RegExp('^(?:已经|已)(?:到达|抵达)\\s*${RegExp.escape(to)}' r'[。！]?$')
      .hasMatch(last);
}

// Close the old acceptance line separately from the original accounting
// fields. A plan may contain other movements and purchases on the same turn.
Future<void> _syncTripReceipts(
  DatabaseExecutor tx,
  String fish, String request, int born,
  Map<String, dynamic>? travel, {
  required bool direct, required bool arrived, required bool expired,
}) async {
  final stops = travel?['stops'];
  final reached = travel?['reached'];
  final verified = arrived && stops is List && stops.isNotEmpty &&
      reached is List && List.generate(stops.length, (i) => i).every(reached.contains);
  if (!verified && !expired) return;
  final rows = await tx.rawQuery('''
    SELECT r.rid,r.detail,r.action,COALESCE(r.stage,r.label) AS current_stage
    FROM island_dsh_ids i JOIN receipts r ON r.fish=i.fish AND r.rid=i.value
    WHERE i.fish=? AND i.request=? AND i.scope='receipt' AND r.at>=?
    AND r.label IN ('待核对','已受理','进行中','在路上')
  ''', [fish, request, born - 1500]);
  for (final row in rows) {
    final action = row['action'];
    if (!IslandTravel.itinerary(action) || direct != IslandTravel.movement(action)) continue;
    final current = row['current_stage'];
    if (!_openTrips.contains(current) && current != _unverifiedEnd) continue;
    final last = (row['detail'] as String).split(' · ').last.trim();
    final place = last.startsWith('地点：')
        ? _dshHash(_canonicalAddress(last.substring(3).trim())) : null;
    final aliases = travel?['aliases'];
    final conflicting = place != null && stops is List && !stops.contains(place) &&
        !(aliases is List && aliases.contains(place));
    final end = verified && !conflicting ? '已到达' : _unverifiedEnd;
    if (current == end || end == _unverifiedEnd && !expired) continue;
    await tx.update('receipts', {'stage': end},
        where: 'fish=? AND rid=?', whereArgs: [fish, row['rid']]);
  }
}

// An indexed, scoped lookup shared by the activity and decisions views.
// Re-read inside the transaction only if the initial check found work.
extension _IslandTripHistory on IslandService {
  Future<void> _repairIslandTravel(
    String fish,
    String nonce, {
    Map? status,
    Map? look,
    int? snapshotAt,
  }) async {
    final db = await store.db;
    final now = clock().millisecondsSinceEpoch;
    final scope = [fish, nonce];
    const select = '''
      SELECT w.*, r.at AS receipt_at, r.action AS receipt_action,
             r.stage AS receipt_stage, r.label AS receipt_label,
             r.detail AS receipt_detail
      FROM island_wishes w JOIN fish f ON f.id=w.fish
      LEFT JOIN receipts r ON r.fish=w.fish AND r.rid=w.receipt AND w.receipt<>''
      WHERE w.fish=? AND w.binding=? AND w.epoch=f.epoch
        AND f.enabled=1 AND f.autonomous=1 AND w.kind IN ('go','walk')
      ORDER BY w.expires DESC LIMIT 40
    ''';
    final pending = await db.rawQuery(select, scope);
    // Direct autonomous movement also has a turn rather than a private
    // wish. Revisit terminal decisions when their ACK arrived out of order.
    const plans = """
      SELECT d.key,d.state,d.title,d.at,d.travel,i.request FROM island_decisions d
      JOIN island_dsh_ids i ON i.fish=d.fish AND i.scope='decision' AND i.value=d.key
      JOIN island_dsh_effects e ON e.fish=i.fish AND e.request=i.request
      JOIN fish f ON f.id=d.fish AND f.epoch=e.epoch
      WHERE d.fish=? AND f.enabled=1 AND f.autonomous=1 AND d.key LIKE 'turn:%'
      AND (d.title LIKE '上岛行程%' OR d.travel IS NOT NULL)
      AND (d.at <= CASE WHEN d.title LIKE '上岛行程%' THEN ? ELSE ? END OR d.state='已到达')
      AND (d.state IN ('待核对','处理中','已受理','已交回合','进行中','在路上')
        OR EXISTS (SELECT 1 FROM island_dsh_ids x JOIN receipts r
          ON x.fish=r.fish AND x.value=r.rid WHERE x.fish=i.fish AND x.request=i.request
          AND x.scope='receipt' AND r.at>=d.at-1500
          AND r.label IN ('待核对','已受理','进行中','在路上')
          AND ((d.title LIKE '上岛行程%' AND r.action IN ('plan','isle:plan'))
            OR (d.title NOT LIKE '上岛行程%' AND r.action IN ('walk','isle:walk','drive','isle:drive')))
          AND COALESCE(r.stage,r.label) IN ('待核对','已受理','进行中','在路上')))
      ORDER BY d.at DESC LIMIT 30
    """;
    final planArgs = [fish, now - _agencyWindow.inMilliseconds, now - _directWindow.inMilliseconds];
    if (!pending.any((w) => w['phase'] != 'closed') &&
        (await db.rawQuery(plans, planArgs)).isEmpty) return;
    await db.transaction((tx) async {
      final wishes = (await tx.rawQuery(select, scope)).toList();
      wishes.sort((a, b) => (b['born'] as int).compareTo(a['born'] as int));
      for (final plan in await tx.rawQuery(plans, planArgs)) {
        final direct = !(plan['title'] as String).startsWith('上岛行程');
        final born = plan['at'] as int;
        final expired = born <= now - (direct ? _directWindow : _agencyWindow).inMilliseconds;
        if (plan['state'] != '已到达' && wishes.any((w) => plan['key'] == 'turn:${w['turn_id']}' &&
            w['phase'] != 'closed' && (w['expires'] as int) > now)) continue;
        if (expired && _openTrips.contains(plan['state'])) {
          await tx.update('island_decisions', {
            'state': _unverifiedEnd, 'detail': _expiryReason,
          }, where: 'fish=? AND key=?', whereArgs: [fish, plan['key']]);
        }
        await _syncTripReceipts(tx, fish, plan['request'] as String, born,
            IslandTravel.decode(plan['travel']), direct: direct,
            arrived: plan['state'] == '已到达', expired: expired);
      }
      final decisions = {
        for (final d in await tx.rawQuery(
          'SELECT key,state FROM island_decisions WHERE fish=?',
          [fish],
        ))
          d['key']: d['state'],
      };
      Map? latest;
      for (final w in wishes) {
        final ref = w['ref'] as String;
        final decision = _ownerDecision(ref);
        final state = decisions[decision];
        final born = w['born'] as int, expires = w['expires'] as int;
        final to = w['target'] != '' ? w['target'] as String : w['destination'] as String;
        final direct = w['kind'] == 'walk';
        final newer = latest;
        if (direct && to.isNotEmpty &&
            (const {'在路上', '已到达', '已受理', '进行中'}.contains(state) ||
             (w['result'] as String).startsWith('岛服确认了这趟路程。'))) {
          latest = w;
        }
        if (w['phase'] == 'closed' ||
            const {'未办成', '已退款', '已取消', '平台代写', '平台代走'}.contains(state)) {
          continue;
        }
        final uniqueReceipt = w['receipt'] != '' &&
            wishes.where((other) => other['receipt'] == w['receipt']).length == 1;
        final linked = uniqueReceipt &&
            IslandTravel.movement(w['receipt_action']) &&
            (w['receipt_at'] as int) >= born - 1500;
        final detail = linked ? w['receipt_detail'] as String : '';
        final storedArrival = linked && w['receipt_stage'] == '已到达' &&
            _storedTripMatches(detail, to);
        final changed = newer != null && direct && to.isNotEmpty &&
            (newer['born'] as int) > born && (newer['born'] as int) < expires &&
            _canonicalAddress((newer['target'] != '' ? newer['target']
                : newer['destination']) as String) != _canonicalAddress(to);
        final here = direct && uniqueReceipt &&
            (w['receipt_action'] == null || linked) &&
            !_terminalStages.contains(state) &&
            wishes.every(
          (other) => other['ref'] == ref || (other['born'] as int) < born,
        ) && _atCurrentDestination(fish, to, born, expires, snapshotAt, status, look);
        final String end;
        if (storedArrival || here) {
          end = '已到达';
        } else if (changed) {
          end = _changedRoute;
        } else if (expires <= now) {
          end = _unverifiedEnd;
        } else {
          continue;
        }
        final reason = switch (end) {
          '已到达' => '岛服确认了这趟路程。所在地点：$to。',
          _changedRoute => _rerouteReason,
          _ => _expiryReason,
        };
        final liveArrival = end == '已到达' && now < expires &&
            !changed && w['report'] == '';
        final resultAt = storedArrival ? w['receipt_at'] : now;
        await tx.update('island_wishes', {
          'phase': 'closed', 'result': reason,
          'report': liveArrival ? 'pending' : '',
          'result_at': resultAt,
        }, where: "fish=? AND ref=? AND phase<>'closed'", whereArgs: [fish, ref]);
        if (liveArrival && ref.startsWith('time_')) {
          await tx.rawUpdate(
            "UPDATE island_sessions SET arrived=1 WHERE ref=? AND state='running'",
            [ref],
          );
        }
        if (end == '已到达') {
          await tx.rawUpdate(
            'UPDATE island_stories SET shared=-1 WHERE fish=? AND rid=? AND shared=0',
            [fish, "confirmed:${w['receipt']}"],
          );
        }
        if (_openTrips.contains(state)) {
          await tx.update('island_decisions', {
            'state': end, 'detail': reason,
          }, where: 'fish=? AND key=?', whereArgs: [fish, decision]);
        }
        if (linked && _openTrips.contains(w['receipt_stage'] ?? w['receipt_label'])) {
          await tx.update('receipts', {'stage': end},
              where: 'fish=? AND rid=?', whereArgs: [fish, w['receipt']]);
        }
      }
    });
  }
}
