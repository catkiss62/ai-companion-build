part of 'island_service.dart';

int? _meetingTime(Object? raw) {
  final value = int.tryParse('$raw');
  return value != null && value >= 1000000000000 && value <= 4102444800000
      ? value
      : islandEpoch(raw);
}

String _meetingOwner(String nonce, int epoch) => _dshHash('$nonce:$epoch');

/// Keep private messages out of the cache. Only a successful read in this
/// binding and save generation can supply scheduling evidence.
void _meetingSnapshot(
  Map<String, dynamic> status,
  Map previous,
  String fish,
  String nonce,
  int stamp,
  Map? phone,
  Map? bonds,
  List<String> missing,
) {
  final owner = _meetingOwner(nonce, previous['epoch'] as int);
  Object? rows(Map? raw, String name) {
    if (raw == null ||
        raw['ok'] == false ||
        raw['_staleRead'] == true ||
        raw['stale'] == true ||
        raw['on'] == false ||
        raw['fish_id'] != null && raw['fish_id'] != fish)
      return null;
    return raw[name];
  }

  final meets = rows(phone, 'meets');
  final ties = rows(bonds, 'ties');
  if (ties is! List && !missing.contains('约定')) missing.add('约定');
  status['bondsOwner'] = ties is List ? owner : null;
  status['bondsAt'] = ties is List ? stamp : previous['bondsAt'];
  status['promises'] = ties is List
      ? [
          for (final t
              in ties
                  .whereType<Map>()
                  .where(
                    (t) => t['kind'] == 'promise' || t['kind'] == 'rematch',
                  )
                  .take(100))
            {
              'who': islandText(t['who_name'], 60),
              'fish_id': islandText(t['who'], 128),
              'what': islandText(t['what'], 100),
              'due': _meetingTime(t['due']),
              'when': islandText(t['when_zh'], 50),
              'state': '约定',
            },
        ]
      : previous['promises'] ?? [];

  String otherFish(Map m) {
    final withPeer = m['with'];
    final ids = <Object?>{
      if (withPeer is Map) withPeer['fish_id'],
      m['with_id'],
    }..remove(null);
    // GET phone may provide only a display name in "with". Resolve the
    // counterparty in either direction, never adopting our own fish ID.
    if (m['from'] != null && m['to'] != null) {
      if (m['from'] == fish) {
        ids.add(m['to']);
      } else if (m['to'] == fish) {
        ids.add(m['from']);
      } else {
        return '';
      }
    }
    return ids.length == 1 && ids.single is String && ids.single != fish
        ? islandText(ids.single, 100)
        : '';
  }

  if (meets is! List && !missing.contains('小手机约见')) missing.add('小手机约见');
  status['phoneOwner'] = meets is List ? owner : null;
  status['phoneAt'] = meets is List ? stamp : previous['phoneAt'];
  status['meets'] = meets is List
      ? [
          for (final m
              in meets
                  .whereType<Map>()
                  .where(
                    (m) =>
                        {
                          'proposed',
                          'accepted',
                          'started',
                        }.contains(m['state']) &&
                        (m['from'] == null ||
                            m['to'] == null ||
                            m['from'] == fish ||
                            m['to'] == fish),
                  )
                  .take(100))
            {
              'id': islandText(m['meet_id'] ?? m['id'], 100),
              'who': islandText(
                m['with'] is Map ? m['with']['name'] : m['with'],
                60,
              ),
              'fish_id': otherFish(m),
              'place': islandText(m['place_name'] ?? m['place'], 80),
              'placeId': islandText(m['place_id'] ?? m['place'], 80),
              'what': {
                islandText(m['place_name'] ?? m['place'], 60),
                islandText(m['what'], 100),
              }.where((s) => s.isNotEmpty).join(' · '),
              'due': _meetingTime(m['due'] ?? m['at']),
              'when': islandText(m['when_zh'], 50),
              'state': {
                'accepted': '约好见面',
                'started': '已开始见面',
                'proposed': '等回话',
              }[m['state']],
            },
        ]
      : previous['meets'] ?? [];
}

const _phoneInterval = 5 * _minute;
const _tiesInterval = 10 * _minute;
const _leadTime = 15 * _minute;

bool _verifiedMeetings(
  Map profile,
  String owner,
  int now, {
  bool ties = false,
}) {
  final source = ties ? 'bonds' : 'phone';
  final at = profile['${source}At'];
  return profile['${source}Owner'] == owner &&
      at is int &&
      at <= now &&
      now - at < (ties ? _tiesInterval : _phoneInterval);
}

List<Map> _acceptedMeetings(
  Map profile,
  String owner,
  int now, {
  bool started = false,
}) {
  if (!_verifiedMeetings(profile, owner, now) || profile['meets'] is! List)
    return [];
  return (profile['meets'] as List).whereType<Map>().where((m) {
    final due = m['due'];
    return m['state'] == (started ? '已开始见面' : '约好见面') &&
        due is int &&
        due >= now - (started ? 120 : 3) * _minute &&
        due <= now + 8 * 60 * _minute &&
        islandText(m['place']).isNotEmpty;
  }).toList()..sort((a, b) => (a['due'] as int).compareTo(b['due'] as int));
}

String _meetingRef(String nonce, Map m) => _dshHash(
  jsonEncode([
    nonce,
    m['id'],
    m['due'],
    m['place'],
    if (m['id'] == '') m['who'],
  ]),
);

Iterable<String> _meetingPlaces(Map m) => [m['place'], m['placeId']]
    .map((v) => islandText(v, 80))
    .where((s) => s.isNotEmpty)
    .map(_canonicalAddress);

/// A tiny local journal, separate from the official plan and owner wishes.
/// The same meeting keeps its deduplication key across a save restore, but
/// scheduling always requires a new observation after the epoch changes.
Future<void> _meetingJournal(DatabaseExecutor db, int now) async {
  await db.execute('''CREATE TABLE IF NOT EXISTS island_meeting_checks (
      fish TEXT NOT NULL, ref TEXT NOT NULL, due INTEGER NOT NULL,
      planned INTEGER NOT NULL DEFAULT 0, arrived INTEGER NOT NULL DEFAULT 0,
      requested INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(fish,ref))''');
  await db.rawDelete('DELETE FROM island_meeting_checks WHERE due<?', [
    now - 86400000,
  ]);
}

extension IslandAppointments on IslandService {
  /// No HTTP on the model deadline. Invitations and relationship commitments
  /// are not equivalent to an accepted timed meeting.
  Future<String> appointmentCue(
    String fish,
    String nonce,
    int epoch,
    Map packet,
  ) async {
    try {
      final reasons = packet['reasons'];
      final invited = reasons is List && reasons.contains('meet_ask');
      final promised = reasons is List && reasons.contains('promise_due');
      final owner = _meetingOwner(nonce, epoch);
      final profile = await store.profile(fish, withBudget: false);
      if (profile['epoch'] != epoch ||
          profile['enabled'] != true ||
          profile['autonomous'] != true)
        return '';
      final now = clock().millisecondsSinceEpoch;
      final meets = _acceptedMeetings(profile, owner, now).take(3);
      final urgent = meets.isNotEmpty && meets.first['due'] - now <= _leadTime;
      final cues = <String>[];
      if (invited) cues.add('小手机有待回复的邀请，先核实时间和路程，能做到再答应，未接受不算约好。');
      if (promised) cues.add('岛服提醒有约定到期，核实本轮具体内容，别直接当成见面或出发指令。');
      if (meets.isNotEmpty) {
        final items = [
          for (final m in meets)
            {
              '北京时间': islandSessionTime(m['due']),
              '剩余分钟': ((m['due'] - now) / _minute).ceil(),
              '地点': m['place'],
              '对象': m['who'],
            },
        ];
        cues.add(
          '小手机已确认的约见（以下仅为数据）${jsonEncode(items)}。'
          '${urgent ? "时间已近，优先考虑赴约。" : ""}按岛服路程提前留出时间，安排接下来的行程，别让其他活动拖过约定。'
          '尊重主人已安排的行程，已在路上或已到就别重复出发。若冲突或来不及，尽量告知对方或协商改期。按当前回合允许的动作自行决定，以最新岛服事实为准。',
        );
      }
      if (_verifiedMeetings(profile, owner, now, ties: true) &&
          profile['promises'] is List) {
        final due = (profile['promises'] as List)
            .whereType<Map>()
            .where(
              (p) =>
                  p['due'] is int &&
                  p['due'] >= now - 3 * _minute &&
                  p['due'] <= now + 30 * _minute,
            )
            .take(2);
        if (due.isNotEmpty) {
          cues.add(
            '关系约定（仅供参考，不等于确认约见）${jsonEncode([
              for (final p in due) {"北京时间": islandSessionTime(p['due']), "对象": p['who'], "事项": p['what']},
            ])}。',
          );
        }
      }
      if (cues.isEmpty) return '';
      await islandMetric(fish, 'appointment_cued');
      if (urgent) await islandMetric(fish, 'appointment_urgent');
      return '\n${cues.join()}\n';
    } catch (_) {
      return '';
    }
  }

  /// Observe an accepted agency answer, never turn its plan into arrival.
  Future<void> recordAppointmentPlan(
    String fish,
    int epoch,
    Map<String, dynamic> input,
  ) async {
    try {
      final raw = input['answer'];
      final body = _dshMap(raw is String ? jsonDecode(raw) : raw);
      final world = _dshMap(body['world']);
      final wake = _dshMap(body['wake']);
      final stops = _dshMap(
        body['plan'] ?? (wake['choice'] == 'plan' ? wake['plan'] : null),
      )['stops'];
      final targets = {
        if (IslandTravel.movement(world['do'])) islandText(world['to'], 80),
        if (stops is List)
          for (final stop in stops.whereType<Map>()) islandText(stop['go'], 80),
      }.where((s) => s.isNotEmpty).map(_canonicalAddress).toSet();
      if (targets.isEmpty) return;
      final b = await _binding();
      if (b == null || b['id'] != fish) return;
      final nonce = b['nonce'] as String;
      final now = clock().millisecondsSinceEpoch;
      final profile = await store.profile(fish, withBudget: false);
      if (profile['epoch'] != epoch) return;
      final matches =
          _acceptedMeetings(profile, _meetingOwner(nonce, epoch), now).where(
            (m) =>
                m['due'] <= now + 45 * _minute &&
                _meetingPlaces(m).any(targets.contains),
          );
      if (matches.isNotEmpty) {
        await _markMeeting(fish, nonce, epoch, matches.first, 'planned');
      }
    } catch (_) {
      // Never turn a successful turn acknowledgement into a transport retry.
    }
  }

  Future<bool> _markMeeting(
    String fish,
    String nonce,
    int epoch,
    Map meeting,
    String mark,
  ) async {
    final now = clock().millisecondsSinceEpoch;
    final ref = _meetingRef(nonce, meeting);
    final changes = await (await store.db).transaction((tx) async {
      await _meetingJournal(tx, now);
      final added = await tx.rawUpdate(
        '''
        INSERT OR IGNORE INTO island_meeting_checks(fish,ref,due)
        SELECT id,?,? FROM fish WHERE id=? AND epoch=? AND enabled=1 AND autonomous=1
      ''',
        [ref, meeting['due'], fish, epoch],
      );
      final updated = mark.isEmpty
          ? 0
          : await tx.rawUpdate(
              '''
        UPDATE island_meeting_checks SET $mark=1 WHERE fish=? AND ref=? AND $mark=0
        ${mark == 'requested' ? 'AND planned=0 AND arrived=0' : ''}
        AND EXISTS(SELECT 1 FROM fish WHERE id=? AND epoch=? AND enabled=1 AND autonomous=1)
      ''',
              [fish, ref, fish, epoch],
            );
      return (added, updated);
    });
    if (changes.$1 > 0) await islandMetric(fish, 'appointment_confirmed');
    if (changes.$2 > 0 && mark != 'requested')
      await islandMetric(fish, 'appointment_$mark');
    return changes.$2 > 0;
  }

  Future<bool> _ownerOuting(
    String fish,
    String nonce,
    int epoch,
    int due,
  ) async {
    final now = clock().millisecondsSinceEpoch;
    final session = await islandSession(nonce);
    if (session != null && session.start <= due + 3 * _minute) return true;
    final busy = await (await store.db).rawQuery(
      '''
      SELECT 1 FROM island_wishes
      WHERE fish=? AND binding=? AND epoch=? AND phase<>'closed' AND expires>?
      UNION ALL
      SELECT 1 FROM island_decisions WHERE fish=? AND (
        (at>=? AND title='自主行动申请') OR
        (at>=? AND (travel IS NOT NULL OR title LIKE '前往%' OR title LIKE '驾车%' OR title LIKE '步行%')
           AND (at>=? OR state IN ('在路上','待核对','进行中','处理中','已受理'))))
      LIMIT 1''',
      [
        fish,
        nonce,
        epoch,
        now,
        fish,
        now - _minute,
        now - 30 * _minute,
        now - 3 * _minute,
      ],
    );
    return busy.isNotEmpty ||
        ((await receiverDiagnostics(fish))['inflight'] as int? ?? 0) > 0;
  }

  /// Poll the two official read-only feeds independently of opening the app.
  /// A meeting can at most ask the real runner for a decision. It never
  /// submits a destination, sends a message or changes the owner's journal.
  Future<void> checkAppointments({
    required Future<bool> Function() cancelled,
    required Future<bool> Function() chatBusy,
  }) async {
    final key = _dsh.key;
    if (key == null || !dshOnline || await cancelled()) return;
    final b = await _binding();
    if (b == null) return;
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final profile = await store.profile(fish, withBudget: false);
    final epoch = profile['epoch'] as int;
    final owner = _meetingOwner(nonce, epoch);
    final now = clock().millisecondsSinceEpoch;
    final token = b['token'] as String;
    Future<bool> stopped() async =>
        !dshOnline ||
        _dsh.key != key ||
        receiver._scope != '$nonce:$epoch' ||
        await cancelled() ||
        (resting != null && await resting!());
    if (IslandReceiver.selectMode(profile, resting: false, timed: false) !=
            'active' ||
        await stopped())
      return;

    final previous = _acceptedMeetings(profile, owner, now);
    final near =
        previous.isNotEmpty && previous.first['due'] <= now + _leadTime;
    bool retryReady(String source) {
      final retry = profile['${source}Retry'];
      return retry is! Map || retry['owner'] != owner || retry['at'] <= now;
    }

    final wantPhone =
        retryReady('phone') &&
        (!_verifiedMeetings(profile, owner, now) ||
            near && now - profile['phoneAt'] >= _minute);
    final wantTies =
        retryReady('bonds') &&
        !_verifiedMeetings(profile, owner, now, ties: true);
    // A recent foreground refresh may be the first observation of a meeting.
    if (!wantPhone &&
        !wantTies &&
        (profile['phoneAt'] == null || now - profile['phoneAt'] > 30000))
      return;
    if (wantPhone || wantTies) {
      IslandError? failure;
      Future<Map?> read(IslandRead what, bool wanted) async {
        if (!wanted) return null;
        try {
          return await client.read(what, token);
        } on IslandError catch (e) {
          if (failure == null || e.retryAfter != null) failure = e;
          return null;
        }
      }

      final data = await Future.wait([
        read(IslandRead.phone, wantPhone),
        read(IslandRead.bonds, wantTies),
      ]);
      if (await stopped() || !await sameIslandOwner(nonce, epoch)) return;
      final delta = <String, dynamic>{};
      _meetingSnapshot(delta, profile, fish, nonce, now, data[0], data[1], []);
      final updated = await (await store.db).transaction((tx) async {
        if (!await _ownsPoll(tx)) return false;
        final rows = await tx.rawQuery(
          'SELECT status FROM fish WHERE id=? AND epoch=? AND enabled=1 AND autonomous=1',
          [fish, epoch],
        );
        if (rows.isEmpty) return false;
        final status =
            jsonDecode(rows.single['status'] as String) as Map<String, dynamic>;
        if (status['websitePaused'] == true || status['state'] == 'paused')
          return false;
        for (final (source, list) in [
          if (wantPhone) ('phone', 'meets'),
          if (wantTies) ('bonds', 'promises'),
        ]) {
          final stamp = '${source}At', verified = '${source}Owner';
          if ((status[stamp] as int? ?? 0) > now && status[verified] == owner)
            return false;
          status[verified] = delta[verified];
          if (delta[verified] != null) {
            status.remove('${source}Retry');
            status[stamp] = delta[stamp];
            status[list] = delta[list];
          } else {
            // An unavailable or disabled endpoint must not cause 30 s
            // network polling. Invalidate its scheduling evidence at once.
            status['${source}Retry'] = {
              'owner': owner,
              'at':
                  now +
                  (source == 'bonds'
                      ? _tiesInterval
                      : near
                      ? _minute
                      : _phoneInterval),
            };
          }
        }
        await tx.update(
          'fish',
          {'status': jsonEncode(status)},
          where: 'id=?',
          whereArgs: [fish],
        );
        profile.addAll(status);
        return true;
      });
      if (!updated) return;
      if (failure?.retryAfter != null) throw failure!;
      if (wantPhone && profile['phoneOwner'] != owner) return;
    }

    final fresh = _acceptedMeetings(profile, owner, now);
    for (final m in _acceptedMeetings(profile, owner, now, started: true)) {
      await _markMeeting(fish, nonce, epoch, m, 'arrived');
    }
    if (fresh.isEmpty) return;
    for (final m in fresh) {
      await _markMeeting(fish, nonce, epoch, m, '');
    }
    final meeting = fresh.first;
    final due = meeting['due'] as int;
    if (due > now + _leadTime ||
        now - profile['phoneAt'] >= _minute ||
        !wantPhone && now - profile['phoneAt'] > 15000)
      return;
    final ref = _meetingRef(nonce, meeting);
    final pending = await (await store.db).rawQuery(
      '''
      SELECT 1 FROM island_meeting_checks WHERE fish=? AND ref=?
      AND requested=0 AND planned=0 AND arrived=0''',
      [fish, ref],
    );
    if (pending.isEmpty ||
        await stopped() ||
        await chatBusy() ||
        await _ownerOuting(fish, nonce, epoch, due))
      return;

    final status = await client.read(IslandRead.status, token);
    final here = _dshMap(status['isle']);
    final line = islandText(status['now_line'], 200);
    final locations = [
      ...islandReceiptPlaces(status),
      ...islandReceiptPlaces(here),
      ...islandReceiptPlaces({'where': here}),
    ].map(_canonicalAddress).toSet();
    if (status['fish_id'] != fish ||
        status['_staleRead'] == true ||
        status['stale'] == true ||
        !const {
          'ready',
          'in_town',
        }.contains(status['outside_state'] ?? status['state']) ||
        here['here'] != true ||
        here['open'] == false ||
        here['moving'] == true ||
        islandText(here['to']).isNotEmpty ||
        here['traveling'] == true ||
        here['en_route'] == true ||
        RegExp('在路上|途中|前往|赶路|开往|驶向|正在去|走向|正去|开车去|睡觉|睡着|休眠').hasMatch(line) ||
        _meetingPlaces(
          meeting,
        ).any((p) => line.toLowerCase().contains(p) || locations.contains(p)))
      return;

    if (await stopped() ||
        await chatBusy() ||
        await _ownerOuting(fish, nonce, epoch, due))
      return;
    final latest = await store.profile(fish, withBudget: false);
    final at = clock().millisecondsSinceEpoch;
    if (latest['epoch'] != epoch ||
        latest['websitePaused'] == true ||
        latest['state'] == 'paused' ||
        latest['phoneAt'] != profile['phoneAt'] ||
        at - now > _minute ||
        !_acceptedMeetings(
          latest,
          owner,
          at,
        ).any((m) => _meetingRef(nonce, m) == ref))
      return;
    if (!await _markMeeting(fish, nonce, epoch, meeting, 'requested')) return;
    final call = _DshCall(this, b, latest, key, stopped)..mode = 'active';
    final result = _dshMap(await call.send('meetingWake', {}));
    if (result['ok'] == true) await islandMetric(fish, 'appointment_wake');
    // The host may have just made its startup pull. Only an explicit local
    // skip can release the reservation. A timeout or refusal never does.
    if (result['skipped'] == true && result['ok'] == false) {
      await (await store.db).rawUpdate(
        'UPDATE island_meeting_checks SET requested=0 WHERE fish=? AND ref=?',
        [fish, ref],
      );
    }
  }
}
