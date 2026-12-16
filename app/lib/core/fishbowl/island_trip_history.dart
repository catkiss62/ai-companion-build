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
String? _routeProgress(Map payload) {
  final wake = payload['wake'];
  final plan = wake is Map ? wake['plan'] : payload['plan'];
  final stops = plan is Map ? plan['stops'] : null;
  if (stops is! List || stops.length < 2 || stops.length > 32) return null;
  final ids = <String>[];
  for (final s in stops) {
    final place = s is Map ? islandText(s['go'], 80) : '';
    if (place.isEmpty) return null;
    ids.add(_dshHash(_canonicalAddress(place)));
  }
  return jsonEncode({'stops': ids});
}

String _routeStage(
  Map<String, dynamic>? travel,
  Map row,
  String stage,
) {
  final stops = travel?['stops'];
  if (travel == null || stops is! List || stops.length < 2) {
    // Pre-upgrade route with no full stop list.
    return _successfulStages.contains(stage) ? '部分完成' : stage;
  }
  final reached = <int>{
    if (travel['reached'] is List)
      ...(travel['reached'] as List).whereType<int>(),
  };
  final seen = <String>{
    if (travel['events'] is List)
      ...(travel['events'] as List).whereType<String>(),
  };
  final rows = row['receipts'] is List
      ? (row['receipts'] as List).whereType<Map>()
      : [if (row['receipt'] is Map) row['receipt'] as Map else row];
  for (final item in rows) {
    if (!IslandTravel.itinerary(item['action']) ||
        islandReceiptStage(item) != '已到达') continue;
    final matches = islandReceiptPlaces(item)
        .map((v) => _dshHash(_canonicalAddress(v)))
        .where(stops.contains)
        .toSet();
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
  }
  travel['reached'] = reached.toList();
  travel['events'] = seen.toList();
  if (reached.length == stops.length) return '已到达';
  if (reached.isNotEmpty) return '部分完成';
  return _successfulStages.contains(stage) ? '已受理' : stage;
}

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
  if (RegExp(r'在路上|前往|路过|预计|准备去|正要去|尚未|还没|出发').hasMatch(line)) {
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
    if (exact != null) return _canonicalAddress(exact[1]!.trim()) == current;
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
    // Automatic agency plans don't necessarily have a private wish. Their
    // decision row is keyed by the real turn, and shares the agency window.
    const oldPlans = """
      SELECT d.key, i.request FROM island_decisions d
      JOIN island_dsh_ids i ON i.fish=d.fish AND i.scope='decision' AND i.value=d.key
      JOIN island_dsh_effects e ON e.fish=i.fish AND e.request=i.request
      JOIN fish f ON f.id=d.fish AND f.epoch=e.epoch
      WHERE d.fish=? AND f.enabled=1 AND f.autonomous=1 AND d.key LIKE 'turn:%'
      AND d.title LIKE '上岛行程%' AND d.at<=?
      AND d.state IN ('待核对','处理中','已受理','已交回合','进行中','在路上')
      LIMIT 30
    """;
    final planArgs = [fish, now - _agencyWindow.inMilliseconds];
    if (!pending.any((w) => w['phase'] != 'closed') &&
        (await db.rawQuery(oldPlans, planArgs)).isEmpty) return;
    await db.transaction((tx) async {
      final wishes = (await tx.rawQuery(select, scope)).toList();
      wishes.sort((a, b) => (b['born'] as int).compareTo(a['born'] as int));
      for (final plan in await tx.rawQuery(oldPlans, planArgs)) {
        if (wishes.any((w) => plan['key'] == 'turn:${w['turn_id']}' &&
            w['phase'] != 'closed' && (w['expires'] as int) > now)) continue;
        await tx.update('island_decisions', {
          'state': _unverifiedEnd, 'detail': _expiryReason,
        }, where: 'fish=? AND key=?', whereArgs: [fish, plan['key']]);
        await tx.rawUpdate("""
          UPDATE receipts SET stage=? WHERE fish=? AND action IN ('isle:plan','plan')
          AND label IN ('待核对','已受理','进行中') AND rid IN
            (SELECT value FROM island_dsh_ids WHERE fish=? AND request=? AND scope='receipt')
        """, [_unverifiedEnd, fish, fish, plan['request']]);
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
          '已到达' => '岛服确认了这趟路程。已核对目的地。',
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
