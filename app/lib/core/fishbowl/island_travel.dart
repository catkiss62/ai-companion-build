part of 'island_client.dart';

/// A walk is a movement command. Its verb alone does not tell us how the
/// fish travelled. Keep the original action/ref intact for reconciliation.
abstract final class IslandTravel {
  static const fields = {
    'how',
    'mode',
    'travel_mode',
    'transport',
    'departed_at',
    'departure_ts',
    'depart_ts',
    'started_at',
    'arrived_at',
    'arrival_ts',
    'arrived_ts',
    'eta_seconds',
    'eta_sec',
    'eta_min',
    'eta_minutes',
    'eta_ts',
    'eta',
    'eta_at',
    'estimated_arrival_at',
    'estimated_seconds',
    'travel_seconds',
    'elapsed_seconds',
    'duration_seconds',
    'duration_sec',
    'travel_minutes',
    'duration_min',
  };
  static bool movement(Object? action) =>
      const {'walk', 'isle:walk', 'drive', 'isle:drive'}.contains(action);

  static bool itinerary(Object? action) =>
      movement(action) || const {'plan', 'isle:plan'}.contains(action);

  /// A completed movement can be reported without prose. A charge on its
  /// own, e.g. parking on the same ref, is not evidence of arrival.
  // A cached ACK must not undo a stronger timeline stage established by a
  // later snapshot. Monetary values and the original receipt label stay intact.
  static void retainHistory(Map? prior, Map<String, Object?> incoming) {
    if (!itinerary(incoming['action']) || !itinerary(prior?['action']) ||
        movement(incoming['action']) != movement(prior?['action'])) return;
    if (const {'已到达', '已改道', '已结束·未核实'}.contains(prior?['stage']) &&
        const {'待核对', '已受理', '在路上', '进行中'}.contains(
          incoming['stage'] ?? incoming['label'],
        )) {
      incoming['stage'] = prior?['stage'];
    }
  }

  static bool hasArrivalEvidence(Map row) {
    if (islandMovementUnverified(row)) return false;
    final at = _epoch(row, ['arrived_at', 'arrived_ts', 'arrival_ts']);
    final recorded = islandEpoch(row['ts']);
    if (at != null && recorded != null && at <= recorded + 1500) return true;
    // Without a state, only a declarative past-tense statement on a
    // successful, identified receipt qualifies. A mention of arrival does not.
    return row['ok'] == true &&
        row['receipt_id'] != null &&
        recorded != null &&
        RegExp(r'(?:^|[\s，。；：])(?:已经|已)(?:抵达|到达|走到)[^？?]*$')
            .hasMatch(islandMovementEvidence(row));
  }

  static bool arrived(Map row) =>
      !islandMovementUnverified(row) &&
      (row['state'] == 'arrived' ||
          row['code'] == 'arrived' ||
          islandArrivalStated(row) ||
          hasArrivalEvidence(row));

  static bool completedTrip(Map row) {
    if (row['action'] != null && !movement(row['action'])) return false;
    if (arrived(row)) return true;
    return const {'done', 'completed'}.contains(row['state'] ?? row['code']) &&
        !islandMovementUnverified(row) &&
        row['paid'] != true &&
        !const [
          'spent_coin',
          'amount_coin',
          'spent_yuan',
          'amount_yuan',
        ].any((k) => row[k] != null && islandMicros(row[k]) != 0);
  }

  static String? mode(Map row) {
    for (final key in ['how', 'travel_mode', 'transport', 'mode']) {
      final v = row[key];
      if (v is! String) continue;
      switch (v.trim().toLowerCase()) {
        case '开车':
        case '驾车':
        case '自驾':
        case '自驾车':
        case 'drive':
        case 'driving':
        case 'car':
          return '驾车';
        case '步行':
        case '走路':
        case '徒步':
        case '走':
        case 'foot':
        case 'walk':
        case 'walking':
        case 'on_foot':
          return '步行';
      }
    }
    if (const {'drive', 'isle:drive'}.contains(row['action'] ?? row['do'])) {
      return '驾车';
    }
    return null;
  }

  static String title(Map world) {
    final place = islandText(world['to'], 40);
    return [mode(world) ?? '前往', if (place.isNotEmpty) place].join(' · ');
  }

  static String goal(Map world, String place) {
    final via = mode(world);
    return via == null ? '前往$place' : '$via去$place';
  }

  static int? _epoch(Map row, List<String> keys) {
    for (final key in keys) {
      final v = row[key];
      if (v == null) continue;
      final n = num.tryParse('$v');
      if (n == null || !n.isFinite) continue;
      final ms = islandEpoch(n >= 1000000000000 ? n / 1000 : n);
      if (ms != null && ms >= 1000000000000) return ms;
    }
    return null;
  }

  static int? _duration(Map row, List<String> sec, List<String> min) {
    for (final k in [...sec, ...min]) {
      final n = num.tryParse('${row[k]}');
      if (n == null || !n.isFinite || n <= 0) continue;
      final ms = n * (min.contains(k) ? 60000 : 1000);
      if (ms >= 1 && ms <= const Duration(days: 30).inMilliseconds) {
        return ms.round();
      }
    }
    return null;
  }

  static String _span(int ms) {
    final d = Duration(milliseconds: ms);
    if (d.inSeconds < 1) return '不足 1 秒';
    if (d.inMinutes < 1) return '${d.inSeconds} 秒';
    if (d.inHours < 1) {
      final s = d.inSeconds % 60;
      return '${d.inMinutes} 分钟${s == 0 ? "" : " $s 秒"}';
    }
    final min = d.inMinutes % 60;
    return '${d.inHours} 小时${min == 0 ? "" : " $min 分钟"}';
  }

  static Map<String, dynamic>? decode(Object? raw) {
    if (raw is! String) return null;
    try {
      final data = jsonDecode(raw);
      return data is Map<String, dynamic> ? data : null;
    } on FormatException {
      return null;
    }
  }

  /// Only normalized display data, never a raw tool or receipt. An estimate
  /// stays an estimate. An acknowledgement timestamp is not departure.
  static Map<String, dynamic> merge(
    Map<String, dynamic> before,
    Map raw,
    String stage, {
    int? observedAt,
  }) {
    if (raw['_staleRead'] == true || raw['stale'] == true) return before;
    final row = {...raw, if (raw['receipt'] is Map) ...raw['receipt'] as Map};
    if (row['ok'] == false ||
        row['_staleRead'] == true ||
        row['stale'] == true ||
        row['action'] != null && !movement(row['action'])) {
      return before;
    }
    final via = mode(row);
    final start = _epoch(row, [
      'departed_at',
      'departure_ts',
      'depart_ts',
      'started_at',
    ]);
    final eta = _epoch(row, [
      'eta_at',
      'eta_ts',
      'eta',
      'estimated_arrival_at',
    ]);
    final expected = _duration(
      row,
      ['eta_sec', 'eta_seconds', 'estimated_seconds'],
      ['eta_min', 'eta_minutes'],
    );
    final done = stage == '已到达' || stage == '已完成' && completedTrip(row);
    final end = done
        ? _epoch(row, ['arrived_at', 'arrived_ts', 'arrival_ts', 'ts'])
        : null;
    final elapsed = done
        ? _duration(
            row,
            [
              'travel_seconds',
              'elapsed_seconds',
              'duration_seconds',
              'duration_sec',
            ],
            ['duration_min', 'travel_minutes'],
          )
        : null;
    return {
      ...before,
      'mode': ?via,
      'start': ?start,
      'eta': ?eta,
      'expected': ?expected,
      'end': ?end,
      'elapsed': ?elapsed,
      if (done && before['received'] == null) 'received': ?observedAt,
    };
  }

  static String timing(Map data, String state, {int? submitted, int? now}) {
    final start = data['start'] as int?;
    if (state == '已到达' || state == '已完成') {
      final end = data['end'] as int?, received = data['received'] as int?;
      final duration = data['elapsed'] as int?;
      if (duration != null) return '实际用时 ${_span(duration)}';
      if (start != null &&
          end != null &&
          end > start &&
          (received == null || end <= received + 60000)) {
        return '实际用时 ${_span(end - start)}';
      }
      if (submitted != null && received != null && received >= submitted) {
        return '提交至回执 ${_span(received - submitted)}';
      }
      return '';
    }
    if (!const {'在路上', '进行中', '已受理', '已交回合', '处理中'}.contains(state)) return '';
    final eta = data['eta'] as int?, expected = data['expected'] as int?;
    final labels = <String>[];
    if (eta != null) {
      final bj = DateTime.fromMillisecondsSinceEpoch(
        eta,
        isUtc: true,
      ).add(const Duration(hours: 8));
      final t = bj.toIso8601String().substring(11, 16);
      labels.add('预计 ${bj.month}月${bj.day}日 $t 抵达（北京时间）');
    } else if (expected != null) {
      labels.add('岛服预计 ${_span(expected)}');
    }
    if (now != null && submitted != null && now >= submitted) {
      if (start != null && start <= now) {
        labels.add('出发后已过 ${_span(now - start)}');
      } else {
        labels.add('提交后已过 ${_span(now - submitted)}');
      }
    }
    return labels.join(' · ');
  }

  static String receiptInfo(Map row, String stage) {
    if (!movement(row['action']) ||
        !const {'已完成', '已到达', '在路上', '进行中', '已受理'}.contains(stage)) {
      return '';
    }
    final data = merge({}, row, stage);
    final label = timing(data, stage);
    return [
      if (data['mode'] != null) data['mode'],
      if (label.isNotEmpty) label,
    ].join(' · ');
  }
}
