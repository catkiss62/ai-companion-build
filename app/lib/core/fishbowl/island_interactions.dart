part of 'island_service.dart';

/// Counts only. A receipt for an outing cannot prove a private message was
/// delivered. Keep the submission evidence independent of the overall result.
class _IslandInteractions {
  static const labels = {
    'speech': '发言',
    'act': '附带动作',
    'phone': '私信',
    'meeting': '约见',
    'jy': '鲸遇互动',
    'note': '留给主人',
    'gift': '送礼',
    'trip': '出游',
    'party': '聚会',
    'paper_note': '登报',
    'game': '出牌',
    'reply': '店铺答复',
    'social': '社交动作',
    'world': '岛上活动',
    'actStop': '行程行动',
    'craft': '手作',
  };
  final Object? kind;
  _IslandInteractions(this.kind);
  final _planned = <String, int>{};
  final _submitted = <String, int>{};
  final _confirmed = <String, int>{};
  final _declined = <String, int>{};
  bool optOut = false;
  bool deferred = false;
  bool edited = false;
  bool attempted = false;

  static Iterable<String> _items(Object? kind, Map raw) sync* {
    if (const {'visit', 'activity', 'game'}.contains(kind)) {
      if ([
        'text',
        'say',
        'line',
        'reply',
      ].any((k) => raw[k] is String && (raw[k] as String).trim().isNotEmpty))
        yield 'speech';
      if (raw['act'] is Map && (raw['act'] as Map).isNotEmpty) yield 'act';
      if (kind == 'game' && raw.containsKey('play')) yield 'game';
      return;
    }
    if (kind != 'agency' && kind != 'jingyu') return;
    final world = raw['world'];
    if (world is Map) {
      if (const {'reply', 'replies'}.contains(world['do'])) {
        yield 'reply';
      } else if (world['do'] == 'door_step') {
        yield 'game';
      } else if (world['do'] != null) {
        yield 'world';
      }
    }
    // Count intended actions, not idle/look stops. A cheaper fallback must
    // not count as performing the second action or confirm a payment.
    final wake = raw['wake'];
    final plan = raw['plan'] ?? (wake is Map ? wake['plan'] : null);
    if (plan is Map && plan['stops'] is List) {
      for (final stop in (plan['stops'] as List).whereType<Map>().take(8)) {
        if (stop['do'] == 'act') yield 'actStop';
        if (stop['do'] == 'craft') yield 'craft';
      }
    }
    if (raw['craft'] is Map) yield 'craft';
    if (kind == 'agency' &&
        const {
          'visit',
          'club_say',
          'challenge',
          'join',
          'leave',
        }.contains(raw['action']))
      yield 'social';
    if (raw['wake'] case final Map wake) {
      if (wake['choice'] == 'answer') yield 'meeting';
      if (wake['choice'] == 'say') yield 'speech';
    }
    for (final k in ['trip', 'party', 'paper_note', 'gift']) {
      if (raw[k] != null) yield k;
    }
    if (kind == 'jingyu' &&
        raw['note'] is String &&
        (raw['note'] as String).trim().isNotEmpty)
      yield 'note';
    for (final field in ['phone', 'jy']) {
      final v = raw[field];
      for (final op in (v is List ? v : [v]).take(8)) {
        if (op == null) continue;
        if (field == 'phone' &&
            op is Map &&
            const ['answer', 'meet', 'cancel_meet'].any(op.containsKey)) {
          yield 'meeting';
        } else {
          yield field;
        }
      }
    }
  }

  Map<String, int> _count(Map data) {
    final items = <String, int>{};
    for (final key in _items(kind, data)) {
      items.update(key, (n) => n + 1, ifAbsent: () => 1);
    }
    return items;
  }

  // Rehydrate counts for a later receipt without copying any opaque data
  // (including remote field names) into user-visible text or diagnostics.
  static _IslandInteractions? resume(Object? raw) {
    final data = diagnostics(raw);
    if (data == null) return null;
    final saved = _IslandInteractions(null)
      ..deferred = data['deferred'] == true
      ..edited = data['repaired'] == true
      ..optOut = data['choice'] == 'skip'
      ..attempted = true;
    for (final key in labels.keys) {
      final item = data[key];
      if (item is! Map) continue;
      final count = item['submitted'] as int;
      saved._planned[key] = item['planned'] as int;
      if (count == 0) continue;
      saved._submitted[key] = count;
      saved._confirmed[key] = item['confirmed'] as int;
      saved._declined[key] = item['declined'] as int;
    }
    return saved;
  }

  void proposal(Map data) {
    final current = _count(data);
    for (final e in current.entries) {
      if ((_planned[e.key] ?? 0) < e.value) _planned[e.key] = e.value;
    }
    if ((data['phone'] is List && (data['phone'] as List).length > 2) ||
        (data['jy'] is List && (data['jy'] as List).length > 3)) {
      deferred = true;
    }
    optOut =
        kind == 'jingyu' &&
        _planned.isEmpty &&
        (data.isEmpty ||
            data.keys.every(
              (k) =>
                  const {'phone', 'jy'}.contains(k) &&
                  data[k] is List &&
                  (data[k] as List).isEmpty,
            ));
  }

  void sent(Map payload) {
    attempted = true;
    _submitted.addAll(_count(payload));
  }

  // Only an explicit outcome for that item is evidence. A bare {ok:true}
  // confirms receipt of the envelope, not execution, readership, or consent.
  void confirm(Map receipt) {
    if (!attempted) return;
    final fields = receipt['fields'];
    if (fields is List) {
      final accepted = <String, int>{}, rejected = <String, int>{};
      for (final row in fields.whereType<Map>()) {
        final field = row['field'];
        final key = field == 'say' ? 'speech' : field;
        if (key is! String || !_submitted.containsKey(key)) continue;
        if (const {
              'sent',
              'done',
              'accepted',
              'noted',
            }.contains(row['state']) &&
            row['ok'] != false) {
          accepted.update(key, (n) => n + 1, ifAbsent: () => 1);
        } else if (row['ok'] == false ||
            const {
              'failed',
              'refused',
              'cannot',
              'declined',
            }.contains(row['state'])) {
          rejected.update(key, (n) => n + 1, ifAbsent: () => 1);
        }
      }
      // A duplicate receipt must not confirm another message. Do not
      // assign a conflicting or excess result to an arbitrary recipient.
      for (final key in _submitted.keys) {
        final ok = accepted[key] ?? 0, fail = rejected[key] ?? 0;
        if (ok + fail > _submitted[key]! ||
            ok < (_confirmed[key] ?? 0) ||
            fail < (_declined[key] ?? 0))
          continue;
        _confirmed[key] = ok;
        _declined[key] = fail;
      }
    }
  }

  bool get filtered =>
      _planned.entries.any((e) => (_submitted[e.key] ?? 0) < e.value);
  bool get noAction => attempted && _submitted.isEmpty && _planned.isNotEmpty;
  String get description {
    if (optOut && attempted) return '这次她主动没有互动。';
    final details = <String>[];
    for (final key in {..._planned.keys, ..._submitted.keys}) {
      final total = _submitted[key] ?? 0, left = (_planned[key] ?? 0) - total;
      final ok = (_confirmed[key] ?? 0).clamp(0, total);
      final fail = (_declined[key] ?? 0).clamp(0, total - ok);
      final label = labels[key]!;
      final parts = <String>[];
      void add(int n, String text) {
        if (n > 0) parts.add('$text${total + left > 1 ? " $n 项" : ""}');
      }

      add(ok, '岛服确认');
      add(fail, '岛服拒绝');
      add(total - ok - fail, '已提交');
      add(
        left,
        deferred && const {'phone', 'jy', 'meeting'}.contains(key)
            ? '因重复或限发未交'
            : '未提交',
      );
      if (parts.isNotEmpty) details.add('$label${parts.join("、")}');
    }
    return details.isEmpty ? '' : '${details.join("，")}。';
  }

  String? encoded(JingyuIssue? issue) {
    if (_planned.isEmpty && _submitted.isEmpty && !optOut)
      return issue?.encoded;
    return jsonEncode({
      if (issue != null) ...jsonDecode(issue.encoded) as Map,
      'interaction': {
        if (optOut) 'choice': 'skip',
        if (deferred) 'deferred': true,
        if (edited) 'repaired': true,
        for (final key in {..._planned.keys, ..._submitted.keys})
          key: [
            _planned[key] ?? 0,
            _submitted[key] ?? 0,
            _confirmed[key] ?? 0,
            _declined[key] ?? 0,
          ],
      },
    });
  }

  static Map<String, Object>? diagnostics(Object? raw) {
    if (raw is! String || raw.length > 1024) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['interaction'] is! Map) return null;
      final map = decoded['interaction'] as Map;
      final out = <String, Object>{
        if (map['choice'] == 'skip') 'choice': 'skip',
        if (map['deferred'] == true) 'deferred': true,
        if (map['repaired'] == true) 'repaired': true,
      };
      for (final key in labels.keys) {
        final row = map[key];
        if (row is List &&
            row.length == 4 &&
            row.every(
              (n) =>
                  n is int &&
                  n >= 0 &&
                  n <=
                      (const {
                            'actStop',
                            'craft',
                            'phone',
                            'jy',
                            'meeting',
                          }.contains(key)
                          ? 8
                          : 3),
            )) {
          out[key] = {
            'planned': row[0],
            'submitted': row[1],
            'confirmed': row[2],
            'declined': row[3],
          };
        }
      }
      return out.isEmpty ? null : out;
    } on FormatException {
      return null;
    }
  }
}
