part of 'island_service.dart';

/// Only a compact task summary is stored. Like the island receipts these are
/// device-local and remain keyed by fish, binding, epoch and source message.
Future<void> createIslandWishes(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_wishes (
      ref TEXT PRIMARY KEY, fish TEXT NOT NULL, binding TEXT NOT NULL,
      epoch INTEGER NOT NULL, born INTEGER NOT NULL, expires INTEGER NOT NULL,
      kind TEXT NOT NULL, aim TEXT NOT NULL, destination TEXT NOT NULL,
      phase TEXT NOT NULL, result TEXT NOT NULL DEFAULT '',
      attempts INTEGER NOT NULL DEFAULT 0, retry_at INTEGER NOT NULL DEFAULT 0,
      receipt TEXT NOT NULL DEFAULT ''
    )
  ''');
  // Also called on the 6 -> 7 upgrade. Existing requests keep their source
  // message identity. An old 'asked' waits one minute from its original call.
  final columns = (await db.rawQuery(
    'PRAGMA table_info(island_wishes)',
  )).map((r) => r['name']).toSet();
  for (final c in const {
    'turn_id': "TEXT NOT NULL DEFAULT ''",
    'turn_ref': "TEXT NOT NULL DEFAULT ''",
    'target': "TEXT NOT NULL DEFAULT ''",
    'place_alias': "TEXT NOT NULL DEFAULT ''",
    'scene': "TEXT NOT NULL DEFAULT ''",
    'pulled': 'INTEGER NOT NULL DEFAULT 0',
    'result_at': 'INTEGER NOT NULL DEFAULT 0',
    'report': "TEXT NOT NULL DEFAULT ''",
  }.entries) {
    if (!columns.contains(c.key)) {
      await db.execute(
        'ALTER TABLE island_wishes ADD COLUMN ${c.key} ${c.value}',
      );
    }
  }
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_agency_guard (
      fish TEXT PRIMARY KEY, owner TEXT NOT NULL DEFAULT '',
      until_ms INTEGER NOT NULL DEFAULT 0, wake_ms INTEGER NOT NULL DEFAULT 0,
      epoch INTEGER NOT NULL DEFAULT 0)
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS island_wishes_fish ON island_wishes(fish,binding,epoch,expires)',
  );
}

// Display length only. The plugin and its shared policy own the action.
String _wishText(Object? value, int n) => islandText(value, n);

final _isleNumber = RegExp(
  r'(?<![A-Za-z0-9_-])(?:[BLA]-\d{2,5}(?:[-_][0-9A-Za-z]{1,4})?|s_[0-9a-f]{8})(?![A-Za-z0-9_-])',
  caseSensitive: false,
);

// DSH ground.js distinguishes public plot IDs from actual addresses.
// P-/O-/F- field numbers should survive private notes but cannot be walked to.
String _canonicalAddress(String place) {
  final m = RegExp(
    r'^([BLA])-(\d{2,5})([-_][0-9A-Za-z]{1,4})?$',
    caseSensitive: false,
  ).firstMatch(place);
  if (m != null) {
    return '${m[1]!.toUpperCase()}-${m[2]!.padLeft(4, '0')}${m[3] ?? ''}';
  }
  return place.toLowerCase();
}

// A building number in a compound address identifies the requested stop. It
// does not prove that the other words in the request are its registered name.
String _tripPlace(String value) {
  final number = _isleNumber.allMatches(value).singleOrNull?[0];
  return number != null && number.toUpperCase().startsWith('B-')
      ? _canonicalAddress(number)
      : value.trim();
}

final _buildingId = RegExp(
  r'^B-\d{2,5}(?:[-_][0-9A-Za-z]{1,4})?$',
  caseSensitive: false,
);

// A short-lived directory scoped to this DSH binding. Only the verified
// counterpart of this particular stop survives with a pending trip.
class _TripAliases {
  final _rows = <String, ({String name, DateTime at, int epoch})>{};
  void clear() => _rows.clear();

  String spot(_DshCall call, String place) {
    final original = _tripPlace(place);
    if (_buildingId.hasMatch(original)) return original;
    return other(call, original) ?? original;
  }

  String? other(_DshCall call, String place) {
    final now = call.service.clock();
    _rows.removeWhere(
      (_, row) =>
          row.epoch != call.epoch ||
          row.at.isAfter(now) ||
          now.difference(row.at) >= const Duration(minutes: 15),
    );
    final key = _canonicalAddress(_tripPlace(place));
    final name = _rows[key]?.name;
    final byName = name == null ? key : _canonicalAddress(name);
    final matching = _rows.entries
        .where((p) => _canonicalAddress(p.value.name) == byName)
        .singleOrNull;
    if (matching == null) return null;
    return name ?? matching.key;
  }

  // Do not infer a pair from an area map, a plot, neighboring shops,
  // captions/vision output, or a name accompanying a number in owner prose.
  Future<void> observe(_DshCall call, Map read, Map row) async {
    if (read['topic'] != '样子' ||
        row['ok'] != true ||
        row['_staleRead'] == true ||
        row['stale'] == true)
      return;
    final requested = _canonicalAddress(
      _tripPlace(islandText(read['spot'], 80)),
    );
    if (requested.isEmpty) return;
    final matches = <(String, String)>{};
    void pair(Object? rawId, Object? rawName) {
      if (rawId is! String || rawName is! String) return;
      final id = _canonicalAddress(rawId.trim()), name = rawName.trim();
      if (!_buildingId.hasMatch(id) ||
          name.isEmpty ||
          name != islandText(name, 60) ||
          _isleNumber.hasMatch(name) ||
          name.contains('://'))
        return;
      matches.add((id, name));
    }

    for (final item in [
      row,
      row['building'],
      row['where'],
      row['spot'],
    ].whereType<Map>()) {
      pair(item['building_id'] ?? item['building'], item['building_name']);
      pair(item['id'], item['name']);
      pair(item['spot_id'], item['spot_name']);
      pair(item['place_id'], item['place_name']);
    }
    // The text-only protocol may return a title like “西峰城堡 · B-0837”.
    // Only an exact title qualifies, never a free-text mention or a caption.
    final text = row['text'];
    if (text is String) {
      final title = text.trim().split('\n').first;
      final parts = title.split(RegExp(r'\s+·\s+|[（(]'));
      if (parts.length == 2) {
        final right = parts.last.replaceFirst(RegExp(r'[）)]$'), '');
        pair(right, parts.first);
        pair(parts.first, right);
      }
    }
    final hit = matches.singleOrNull;
    if (hit == null ||
        requested != hit.$1 && requested != _canonicalAddress(hit.$2) ||
        await call.stopped())
      return;
    final now = call.service.clock();
    _rows[hit.$1] = (name: hit.$2, at: now, epoch: call.epoch);
    while (_rows.length > 64) {
      _rows.remove(_rows.keys.first);
    }
    // The appearance read can finish after dispatch. It can only attach an
    // alias to an already tracked stop, never close a trip or start another.
    // A conflicting number or rename invalidates previous aliases too.
    try {
      final db = await call.service.store.db;
      final alias = other(call, hit.$1);
      await db.rawUpdate(
        '''
        UPDATE island_wishes SET place_alias=CASE
          WHEN ? IS NULL THEN ''
          WHEN destination=? COLLATE NOCASE THEN ?
          WHEN destination=? COLLATE NOCASE THEN ? ELSE '' END
        WHERE fish=? AND binding=? AND epoch=? AND phase<>'closed' AND expires>?
          AND (destination COLLATE NOCASE IN (?,?) OR place_alias COLLATE NOCASE IN (?,?))
      ''',
        [
          alias,
          hit.$1,
          hit.$2,
          hit.$2,
          hit.$1,
          call.fish,
          call.nonce,
          call.epoch,
          now.millisecondsSinceEpoch,
          hit.$1,
          hit.$2,
          hit.$1,
          hit.$2,
        ],
      );
    } catch (_) {
      // A local bookkeeping failure must not consume the read or replay a walk.
    }
  }
}

bool _tripPlaceMatches(Iterable<String> places, String target, String? alias) {
  final expected = {
    _canonicalAddress(_tripPlace(target)),
    if (alias != null && alias.isNotEmpty) _canonicalAddress(alias),
  };
  final ids = expected.where(_buildingId.hasMatch);
  final actual = places.map((p) => _canonicalAddress(_tripPlace(p))).toSet();
  if (ids.isNotEmpty && actual.any(_buildingId.hasMatch)) {
    return actual.where(_buildingId.hasMatch).every(expected.contains);
  }
  return actual.any(expected.contains);
}

String _tripDisplay(String target, String? alias) =>
    alias != null &&
        alias.isNotEmpty &&
        _buildingId.hasMatch(_tripPlace(target))
    ? alias
    : target;

bool _timedGo(_DshCall call) =>
    call.message.startsWith('time_dsh_') &&
    call.effect == 'timed:${call.message}';

String _tripRef(_DshCall call) =>
    _timedGo(call) ? call.message : 'go_${_dshHash(call.effect)}';

String _tripTag(Map context) {
  final tag = context['tripTag'];
  return tag is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(tag)
      ? 'journal_$tag'
      : '';
}

String? _submittedDestination(Map wish, Map submitted) {
  final wake = submitted['wake'];
  final plan = wake is Map && wake['plan'] is Map
      ? wake['plan']
      : submitted['plan'];
  final stops = plan is Map ? plan['stops'] : null;
  final world = submitted['world'];
  final destinations = <String>{
    if (world is Map && world['do'] == 'walk') _wishText(world['to'], 80),
    if (stops is List)
      for (final stop in stops.whereType<Map>()) _wishText(stop['go'], 80),
  }..remove('');
  final named = wish['destination'] as String;
  if (named.isNotEmpty) {
    return destinations.any(
          (p) => _tripPlaceMatches([p], named, wish['place_alias'] as String?),
        )
        ? named
        : null;
  }
  final mentioned = destinations.where(
    (p) => (wish['aim'] as String).contains(p),
  );
  return mentioned.singleOrNull ?? destinations.singleOrNull;
}

extension IslandWishes on IslandService {
  // Read the existing tracker without acknowledging, extending or rechecking a trip.
  Future<List<Map<String, Object>>> _tripDiagnostics(
    String fish,
    String nonce,
    int epoch,
  ) async {
    final rows = await (await store.db).rawQuery(
      """
      SELECT born, kind, phase, report, expires, ref GLOB 'time_dsh_*' AS timed,
        receipt <> '' AS linked, turn_id <> '' AS has_turn,
        CASE
          WHEN result LIKE '岛服确认了这趟路程。%' THEN 'arrived'
          WHEN result LIKE '岛服回执：%' AND phase='closed' THEN 'negative'
          WHEN result LIKE '已出发，%' THEN 'departed'
          WHEN result LIKE '打算已提交，%' THEN 'accepted'
          WHEN phase='closed' THEN 'closed'
          ELSE 'unconfirmed' END AS outcome
      FROM island_wishes WHERE fish=? AND binding=? AND epoch=? AND kind IN ('walk','go')
      ORDER BY born DESC LIMIT 10
    """,
      [fish, nonce, epoch],
    );
    final now = clock().millisecondsSinceEpoch;
    return [
      for (final row in rows)
        {
          'at': row['born'] as int,
          'path': row['kind'] == 'walk' ? 'direct' : 'agency',
          'timed': row['timed'] == 1,
          'turn': row['has_turn'] == 1,
          'receipt': row['linked'] == 1,
          'expired': (row['expires'] as int) <= now,
          'phase':
              const {
                'dsh_pending',
                'dsh_started',
                'submitting',
                'walking',
                'uncertain',
                'closed',
              }.contains(row['phase'])
              ? row['phase'] as String
              : 'unknown',
          'outcome': row['outcome'] as String,
          'report': const {'pending', 'sent', 'failed'}.contains(row['report'])
              ? row['report'] as String
              : 'none',
        },
    ];
  }

  /// A local receipt subscription. Nothing here starts a turn or replays it.
  /// Reserve before POST so a concurrently delivered event can win.
  Future<void> _prepareDshTrip(
    _DshCall call,
    String path,
    Map input,
    Map ctx,
    _DshTurn? turn,
  ) async {
    final go = call.owner && path == 'agency';
    final world = input['world'];
    final walk =
        call.owner &&
        path == 'isle/act' &&
        world is Map &&
        IslandTravel.movement(world['do']);
    final turnId = _islandId(turn?.raw['turn_id']);
    final tag = _tripTag(ctx);
    if (!walk && !go && (call.owner || turnId == null)) return;
    try {
      final now = clock().millisecondsSinceEpoch;
      await (await store.db).transaction((tx) async {
        final scope = [call.fish, call.nonce, call.epoch];
        if (!call.owner) {
          // Identify a specific pending plan by the journal entry consumed
          // by this turn. Clock proximity and similar text cannot link it.
          final matches = await tx.rawQuery(
            '''
            SELECT * FROM island_wishes WHERE fish=? AND binding=? AND epoch=?
            AND kind='go' AND expires>? AND phase<>'closed'
            AND (turn_id=? OR (turn_id='' AND turn_ref=? AND turn_ref<>''))
          ''',
            [...scope, now, turnId, tag],
          );
          if (matches.length != 1) return;
          final wish = matches.single;
          final answer = input['answer'];
          final body = answer is String
              ? _wireObject(utf8.encode(answer))
              : _dshMap(answer);
          final target = _submittedDestination(wish, body);
          final ref = _islandId(turn?.packet['ref']);
          await tx.update(
            'island_wishes',
            {
              'turn_id': turnId,
              'turn_ref': ?ref,
              'target': ?target,
              'phase': 'submitting',
              'result': '已接到岛上回合，等待行程回执。',
            },
            where: 'ref=?',
            whereArgs: [wish['ref']],
          );
          return;
        }
        final ownerRef = _tripRef(call);
        final remote = _islandId(input['ref']) ?? tag;
        if (_timedGo(call)) {
          final destination = walk
              ? _wishText(world['to'], 60)
              : _wishText(call.approved['plan'], 110);
          final alias = _dsh.tripAliases.other(
            call,
            walk ? destination : IslandTimeRequest.destinationOf(destination),
          );
          await tx.rawUpdate(
            "UPDATE island_wishes SET turn_ref=?,kind=?,phase='submitting',aim=COALESCE(?,aim),place_alias=COALESCE(?,place_alias) "
            "WHERE ref=? AND fish=? AND binding=? AND epoch=? AND phase='dsh_started'",
            [
              remote,
              walk ? 'walk' : 'go',
              walk
                  ? IslandTravel.goal(world, _wishText(world['to'], 60))
                  : null,
              alias,
              ownerRef,
              ...scope,
            ],
          );
          return;
        }
        final plan = _wishText(call.approved['plan'], 110);
        final place = _tripPlace(
          walk
              ? _wishText(world['to'], 60)
              : IslandTimeRequest.destinationOf(
                  plan,
                  request: _wishText(call.approved['wish'], 200),
                ),
        );
        final goal = walk
            ? IslandTravel.goal(world, place)
            : plan.isNotEmpty
            ? plan
            : '已记录上岛提议';
        // dshReserve only allows this same logical action through again
        // after a terminal negative result. A closed trip must not swallow
        // the new ref, arrival and report. Keep the original billing links.
        await tx.delete(
          'island_wishes',
          where:
              "ref=? AND fish=? AND binding=? AND epoch=? AND phase='closed'",
          whereArgs: [ownerRef, ...scope],
        );
        await tx.insert('island_wishes', {
          'ref': ownerRef,
          'fish': call.fish,
          'binding': call.nonce,
          'epoch': call.epoch,
          'born': now,
          'expires': now + Duration(hours: walk ? 2 : 6).inMilliseconds,
          'kind': walk ? 'walk' : 'go',
          'phase': 'submitting',
          'aim': goal,
          'destination': place,
          'place_alias': _dsh.tripAliases.other(call, place) ?? '',
          'turn_ref': remote,
          'result': '正在提交行程，尚未确认出发。',
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      });
    } catch (_) {
      // Recording trouble cannot veto a plugin action.
    }
  }

  Future<void> _trackDshTrip(
    _DshCall call,
    String path,
    Map input,
    Map row,
    String outcome,
    Map ctx,
    _DshTurn? turn,
  ) async {
    if (call.owner &&
        path != 'agency' &&
        (path != 'isle/act' ||
            !IslandTravel.movement(_dshMap(input['world'])['do']))) {
      return;
    }
    final turnId = _islandId(turn?.raw['turn_id']);
    if (!call.owner && turnId == null) return;
    try {
      await (await store.db).transaction((tx) async {
        final now = clock().millisecondsSinceEpoch;
        final rows = await tx.rawQuery(
          "SELECT * FROM island_wishes WHERE fish=? AND binding=? AND epoch=? AND expires>? AND phase<>'closed' AND ${call.owner ? "ref=?" : "kind='go' AND turn_id=?"}",
          [
            call.fish,
            call.nonce,
            call.epoch,
            now,
            call.owner ? _tripRef(call) : turnId,
          ],
        );
        if (rows.length != 1) return;
        final w = rows.single;
        final ref = w['ref'] as String;
        final receipt = _dshMap(row['receipt']);
        final rc = receipt.isEmpty ? row : receipt;
        final tid = _islandId(rc['turn_id'] ?? row['turn_id']);
        if (tid != null && w['turn_id'] != '' && w['turn_id'] != tid) return;
        final rid = _islandId(rc['receipt_id']);
        final remote = _islandId(rc['ref'] ?? row['ref']);
        final stale =
            w['phase'] == 'walking' ||
            call.owner && w['turn_id'] != '' && tid == null;
        if (!stale) {
          await tx.update(
            'island_wishes',
            {
              'turn_id': ?tid,
              if (remote != null && (tid != null || _tripTag(ctx).isEmpty))
                'turn_ref': remote,
              if (rid != null && w['receipt'] == '') 'receipt': rid,
              'result': switch (call.stage) {
                '在路上' => '已出发，尚未确认到达。',
                '已受理' || '已交回合' => '打算已提交，是否到达需看岛上回执。',
                _ => '行程进展待核实。',
              },
            },
            where: 'ref=?',
            whereArgs: [ref],
          );
        }
        for (final item in [
          rc,
          if (row['receipts'] is List)
            ...(row['receipts'] as List).whereType<Map>(),
        ]) {
          if (item['turn_id'] != null &&
              (tid ?? turnId) != null &&
              _islandId(item['turn_id']) != (tid ?? turnId)) {
            continue;
          }
          final attached = {
            ...item,
            if (item['turn_id'] == null && (turnId ?? tid) != null)
              'turn_id': turnId ?? tid,
          };
          await reconcileIslandWish(
            tx,
            call.fish,
            attached,
            observedAt: clock(),
          );
        }
        if (stale || !call.owner || path != 'isle/act') return;
        // A direct walk may finish synchronously with no separate timestamped
        // receipt. The HTTP operation itself identifies this one destination.
        // No ID or event is invented; a bare 'ok' is still just an ACK.
        final place = w['destination'] as String;
        final alias = w['place_alias'] as String?;
        final where = islandReceiptPlaces(rc);
        if (where.isNotEmpty && !_tripPlaceMatches(where, place, alias)) {
          return;
        }
        final arrived =
            call.stage == '已到达' ||
            call.stage == '已完成' && IslandTravel.completedTrip(rc);
        if (!arrived && outcome != 'refused' && !call.refused) return;
        final written = await tx.rawUpdate(
          "UPDATE island_wishes SET phase='closed',result=?,result_at=?,report='pending' "
          "WHERE ref=? AND phase<>'closed'",
          [
            arrived
                ? '岛服确认了这趟路程。所在地点：${_tripDisplay(place, alias)}。'
                : '岛服回执：没办成。${_decisionReason(rc)}',
            now,
            ref,
          ],
        );
        if (written == 1 && arrived && _timedGo(call)) {
          await tx.rawUpdate(
            "UPDATE island_sessions SET arrived=1 WHERE ref=? AND state='running'",
            [ref],
          );
        }
      });
    } catch (_) {
      // A lost acknowledgement must not give the runner permission to resend.
    }
  }

  /// Restore cannot rewind server activity. Keep message fingerprints,
  /// retire pending work instead of reviving an old intention.
  Future<void> dropIslandWishes() async {
    await (await store.db).update('island_wishes', {
      'phase': 'closed',
      'result': '读档后，旧打算不再发起。',
      'aim': '',
      'destination': '',
      'place_alias': '',
      'scene': '',
      'report': 'sent',
    }, where: "phase <> 'closed' OR report='pending'");
  }

  Future<List<Map<String, Object?>>> _liveWishes(String nonce) async {
    final b = await _require(nonce, enabled: true);
    return (await store.db).rawQuery(
      '''
      SELECT w.* FROM island_wishes w JOIN fish f ON f.id=w.fish
      WHERE w.fish=? AND w.binding=? AND w.epoch=f.epoch AND f.enabled=1
      AND f.autonomous=1 AND w.expires>? AND w.phase<>'closed'
      ORDER BY w.born DESC
    ''',
      [b['id'], nonce, clock().millisecondsSinceEpoch],
    );
  }

  Future<String> islandPrivateStatus(
    String nonce, {
    bool includeResult = false,
  }) async {
    final rows = await _liveWishes(nonce);
    if (includeResult && !rows.any((r) => r['kind'] != 'suggest')) {
      final b = await _require(nonce, enabled: true);
      final closed = await (await store.db).rawQuery(
        '''
        SELECT w.ref,w.result FROM island_wishes w JOIN fish f ON f.id=w.fish
        WHERE w.fish=? AND w.binding=? AND w.epoch=f.epoch AND f.enabled=1
        AND f.autonomous=1 AND w.phase='closed' AND w.kind IN ('go','walk')
        AND w.result_at>? AND w.report IN ('sent','pending')
        AND NOT EXISTS (SELECT 1 FROM island_wishes newer WHERE
        newer.fish=w.fish AND newer.binding=w.binding AND newer.epoch=w.epoch
        AND newer.kind<>'suggest' AND newer.rowid>w.rowid)
        LIMIT 1
      ''',
        [
          b['id'],
          nonce,
          clock().subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
        ],
      );
      if (closed.isNotEmpty) {
        return '回执标识：${closed.first['ref']}\n${closed.first['result']}';
      }
    }
    return rows
        .map(
          (row) =>
              '${row['kind'] == 'suggest' ? '你的建议' : '我的打算'}：${row['aim']}。${row['result']}',
        )
        .join(' ');
  }

  Future<void> reportConsumed(String nonce, String ref) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return;
    await (await store.db).rawUpdate(
      '''
      UPDATE island_wishes SET report='sent',scene='' WHERE fish=? AND binding=? AND ref=?
      AND phase='closed' AND report='pending' AND epoch=(SELECT epoch FROM fish
      WHERE id=island_wishes.fish AND enabled=1 AND autonomous=1)
    ''',
      [b['id'], nonce, ref],
    );
  }

  /// An immediate movement result and a late report must share the same
  /// completion marker. A mere request or a changed account consumes nothing.
  Future<void> acknowledgeTrips(
    String nonce,
    Set<String> effects,
    bool Function(String) covered,
  ) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return;
    final db = await store.db;
    await db.transaction((txn) async {
      for (final id in effects) {
        final ref = 'go_${_dshHash(id)}';
        final rows = await txn.rawQuery(
          "SELECT result,destination,place_alias FROM island_wishes w JOIN fish f ON w.fish=f.id "
          "WHERE w.ref=? AND w.fish=? AND w.binding=? AND w.epoch=f.epoch "
          "AND w.phase='closed' AND w.report='pending' AND f.enabled=1 AND f.autonomous=1",
          [ref, b['id'], nonce],
        );
        if (rows.length != 1) continue;
        final result = rows.single['result'] as String;
        final alias = rows.single['place_alias'] as String;
        final destination = rows.single['destination'] as String;
        final placeId = _buildingId.hasMatch(destination) ? destination : alias;
        // A chat can confirm the same verified destination by its number.
        if (covered(result) ||
            (alias.isNotEmpty &&
                _buildingId.hasMatch(placeId) &&
                result.startsWith('岛服确认了这趟路程。所在地点：') &&
                covered('岛服确认了这趟路程。所在地点：$placeId。'))) {
          await txn.rawUpdate(
            "UPDATE island_wishes SET report='sent',scene='' WHERE ref=?",
            [ref],
          );
        }
      }
    });
  }

  /// Only a running timed session created under DSH can start a plan.
  /// Claim before crossing the host boundary. The official plugin owns
  /// request pacing and any later turn, never this local status table.
  Future<void> startDshSession({
    required Future<bool> Function() cancelled,
    required String sessionRef,
  }) async {
    if (await cancelled()) return;
    final b = await _binding();
    if (b == null) return;
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final db = await store.db;
    final ms = clock().millisecondsSinceEpoch;
    final row = await db.transaction((tx) async {
      final rows = await tx.rawQuery(
        '''
        SELECT w.*,s.go_args FROM island_wishes w
        JOIN island_sessions s ON s.ref=w.ref AND s.fish=w.fish
          AND s.binding=w.binding AND s.epoch=w.epoch
        JOIN fish f ON f.id=w.fish AND f.epoch=w.epoch
        WHERE w.ref=? AND w.fish=? AND w.binding=? AND w.expires>?
          AND s.state='running' AND s.heartbeat>0 AND s.end_ms>?
          AND f.enabled=1 AND f.autonomous=1 AND w.phase='dsh_pending'
      ''',
        [sessionRef, fish, nonce, ms, ms],
      );
      if (rows.isEmpty) return null;
      await tx.rawUpdate(
        "UPDATE island_wishes SET phase='dsh_started',result=? WHERE ref=?",
        ['发起打算的结果待核实。', sessionRef],
      );
      await tx.rawUpdate("UPDATE island_sessions SET go_args='' WHERE ref=?", [
        sessionRef,
      ]);
      return rows.single;
    });
    if (row == null) return;
    Future<bool> stopped() async =>
        await cancelled() ||
        !await sameIslandOwner(nonce, row['epoch'] as int) ||
        !await sessionActive(ref: sessionRef);
    if (await stopped()) {
      // The call has not crossed into the host yet. Only this pre-dispatch
      // claim can be released for the next live lease.
      await db.transaction((tx) async {
        final reset = await tx.rawUpdate(
          "UPDATE island_wishes SET phase='dsh_pending' WHERE ref=? AND binding=? AND phase='dsh_started' AND epoch=?",
          [sessionRef, nonce, row['epoch']],
        );
        if (reset == 1 && row['go_args'] != '') {
          await tx.rawUpdate(
            "UPDATE island_sessions SET go_args=? WHERE ref=? AND state='running'",
            [row['go_args'], sessionRef],
          );
        }
      });
      return;
    }
    Map<String, dynamic> outcome;
    try {
      final aim = row['aim'] as String;
      final destination = row['destination'] as String;
      final saved = row['go_args'] as String;
      final args = saved.isNotEmpty
          ? _dshMap(jsonDecode(saved))
          : {
              'plan': destination.isEmpty || aim.contains(destination)
                  ? aim
                  : '$aim（$destination）',
            };
      outcome = await dshInvoke(
        nonce,
        IslandTimeRequest.walkDestination(args) == null
            ? 'fishbowl_town_go'
            : 'fishbowl_isle_act',
        args,
        messageId: sessionRef,
        effectId: 'timed:$sessionRef',
        cancelled: stopped,
      );
    } catch (_) {
      return; // Outcome unknown. Never replay the request.
    }
    if (await stopped()) return;
    final receipt = outcome['receipt'];
    String id(String field) =>
        receipt is Map ? _islandId(receipt[field]) ?? '' : '';
    await db.update(
      'island_wishes',
      {
        'result': outcome['submitted'] == true
            ? '已向插件提出打算，是否到达需看岛上回执。'
            : '这次尚未核实出发。',
        'turn_id': id('turn_id'),
        'turn_ref': id('ref'),
        'receipt': id('receipt_id'),
      },
      where: "ref=? AND phase='dsh_started' AND epoch=? AND binding=?",
      whereArgs: [sessionRef, row['epoch'], nonce],
    );
  }
}

/// A stop's arrival is evidence about that stop, not the whole outing. The
/// activity overview may retain the stop's receipt in the timeline without
/// promoting the owner's request for a *different* stop to "arrived".
Future<bool> _foreignTripStop(DatabaseExecutor tx, String fish, Map row) async {
  if (!IslandTravel.itinerary(row['action'])) return false;
  final places = islandReceiptPlaces(row);
  if (places.isNotEmpty && IslandTravel.movement(row['action'])) {
    // A direct drive can also share its ref with an intermediate stop.
    // Keep this check in sync with the destination check on the wish.
    final ref = _islandId(row['ref']);
    final rid = _islandId(row['receipt_id']);
    if (ref != null || rid != null) {
      final direct = await tx.rawQuery(
        "SELECT destination,place_alias FROM island_wishes WHERE fish=? AND kind='walk' "
        "AND (ref=? OR turn_ref=? OR receipt=?)",
        [fish, ref, ref, rid],
      );
      if (direct.any(
        (r) =>
            r['destination'] is String &&
            r['destination'] != '' &&
            !_tripPlaceMatches(
              places,
              r['destination'] as String,
              r['place_alias'] as String?,
            ),
      )) {
        return true;
      }
    }
  }
  final tid = _islandId(row['turn_id']);
  if (tid == null) return false;
  final wishes = await tx.rawQuery(
    "SELECT target,destination,place_alias FROM island_wishes WHERE fish=? AND turn_id=? AND kind='go'",
    [fish, tid],
  );
  if (wishes.isEmpty) return false;
  if (wishes.length != 1) return true;
  final wish = wishes.single;
  final to = wish['target'] != '' ? wish['target'] : wish['destination'];
  if (to is! String || to.isEmpty) return places.isNotEmpty;
  final alias = wish['place_alias'] as String?;
  if (places.isNotEmpty) return !_tripPlaceMatches(places, to, alias);
  return IslandTravel.movement(row['action']) &&
      !islandMovementEvidence(row).contains(to) &&
      (alias == null ||
          alias.isEmpty ||
          !islandMovementEvidence(row).contains(alias));
}

/// Strict attribution by receipt, private idempotency ref, or the exact
/// decision turn/packet reference. Never infer identity from matching text.
Future<bool> reconcileIslandWish(
  Transaction txn,
  String fish,
  Map raw, {
  DateTime? observedAt,
}) async {
  final r = islandReceipt(raw, fish);
  if (r == null ||
      !IslandTravel.itinerary(r['action']) ||
      {'平台代写', '平台代走'}.contains(r['label'])) {
    return false;
  }
  final ref = _islandId(raw['ref']) ?? '';
  final turn = _islandId(raw['turn_id']) ?? '';
  final at = r['at'] as int;
  final rows = await txn.rawQuery(
    '''
    SELECT w.*,(w.epoch=f.epoch AND f.enabled=1 AND f.autonomous=1) AS current_wish
    FROM island_wishes w JOIN fish f ON f.id=w.fish
    WHERE w.fish=? AND w.born<=? AND w.expires>=? AND w.kind IN ('go','walk')
    AND ((w.receipt<>'' AND w.receipt=?) OR w.ref=? OR
        (w.turn_id<>'' AND w.turn_id=?) OR (w.turn_ref<>'' AND w.turn_ref=?))
    AND (?='' OR w.turn_id='' OR w.turn_id=?)
    ''',
    [fish, at + 1500, at, r['rid'], ref, turn, ref, turn, turn],
  );
  if (rows.length != 1) return false;
  final row = rows.single;
  final label = r['label'],
      target = islandText(
        row['target'] != '' ? row['target'] : row['destination'],
        80,
      );
  final failed = label == '没办成' || label == '已取消';
  final where = islandReceiptPlaces(raw);
  final alias = row['place_alias'] as String?;
  final details = islandText(r['detail'], 140);
  final exact = target.isNotEmpty && _tripPlaceMatches(where, target, alias);
  final walk = IslandTravel.movement(r['action']);
  // A multi-stop decision shares one turn_id. Completing a different stop
  // does not prove that this target was reached or refused.
  if (!exact &&
      where.isNotEmpty &&
      target.isNotEmpty &&
      (walk || row['receipt'] != r['rid'])) {
    return false;
  }
  if (row['phase'] == 'closed' || row['current_wish'] != 1) {
    // Never revive a stale task or tell its result through a second channel.
    // Other detours in this turn keep their normal story eligibility.
    return row['receipt'] == r['rid'] || ref == row['ref'] || exact;
  }
  final direct =
      row['kind'] == 'walk' &&
      (row['receipt'] == r['rid'] ||
          row['ref'] == ref ||
          ref.isNotEmpty && row['turn_ref'] == ref);
  final said = islandMovementEvidence(raw);
  final named =
      target.isNotEmpty &&
      where.isEmpty &&
      islandArrivalStated(raw) &&
      [target, if (alias != null && alias.isNotEmpty) alias].any(
        (p) => _isleNumber.hasMatch(p)
            ? _isleNumber
                  .allMatches(said)
                  .any(
                    (m) =>
                        _canonicalAddress(m[0]!) ==
                        _canonicalAddress(_tripPlace(p)),
                  )
            : said.contains(p),
      );
  // A turn id covers all stops. A walk without a target is sufficient only
  // for a single direct order carrying its original receipt/ref. A plan's
  // "where" can describe a destination that has only been queued.
  if (walk && !direct && !exact && !named) return false;
  final arrived =
      label == '已完成' &&
      !islandMovementUnverified(raw) &&
      (walk
          ? (direct || exact || named) && IslandTravel.completedTrip(raw)
          : (islandArrivalStated(raw) && (exact || named)));
  if (arrived && (row['ref'] as String).startsWith('time_')) {
    await txn.rawUpdate(
      "UPDATE island_sessions SET arrived=1 WHERE ref=? AND state='running'",
      [row['ref']],
    );
  }
  final confirmed = failed || arrived;
  final reason = failed
      ? '岛服回执：$label。$details'
      : arrived
      ? '岛服确认了这趟路程。${exact || named || direct && target.isNotEmpty ? '所在地点：${_tripDisplay(target, alias)}。' : ''}$details'
      : label == '进行中'
      ? '岛上的行程进行中，尚未确认到达。'
      : '岛服已接收行程，实际位置仍待核对。';
  await txn.update(
    'island_wishes',
    {
      'phase': confirmed ? 'closed' : 'walking',
      'result': reason,
      'receipt': r['rid'],
      if (confirmed) ...{'report': 'pending', 'result_at': at},
      'retry_at': at + 60000,
    },
    where: 'ref=?',
    whereArgs: [row['ref']],
  );
  final ownerRef = row['ref'] as String;
  final decision = RegExp(r'^go_[0-9a-f]{64}$').hasMatch(ownerRef)
      ? 'dsh:${ownerRef.substring(3)}'
      : ownerRef.startsWith('time_dsh_')
      ? 'dsh:${_dshHash('timed:$ownerRef')}'
      : ownerRef;
  final stage = arrived ? '已到达' : islandReceiptStage(raw);
  await _updateDecision(
    txn,
    fish,
    decision,
    raw,
    stage,
    observedAt: observedAt,
  );
  if (confirmed) {
    await txn.rawUpdate(
      "UPDATE island_stories SET shared=-1 WHERE fish=? AND rid=? AND shared=0",
      [fish, "confirmed:${r['rid']}"],
    );
  }
  return true;
}
