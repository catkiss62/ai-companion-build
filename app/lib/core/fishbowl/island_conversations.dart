part of 'island_service.dart';

/// Foreground views only. The UI never receives a token or picks a visit ID.
class IslandConversationList {
  const IslandConversationList({
    required this.items,
    required this.isCurrent,
    this.loadEarlier,
    this.partial = false,
  });

  final List<IslandConversation> items;
  final Future<bool> Function() isCurrent;
  final Future<IslandConversationList> Function()? loadEarlier;
  final bool partial;
  bool get hasMore => loadEarlier != null;
  Future<IslandConversationList> earlier() async {
    final load = loadEarlier;
    return load == null ? this : await load();
  }
}

class IslandConversation {
  const IslandConversation({
    required this.title,
    required this.subtitle,
    required this.open,
    this.at,
    this.unread = 0,
  });

  final String title, subtitle;
  final int? at;
  final int unread;
  final Future<IslandTranscript> Function() open;
}

class IslandTranscript {
  const IslandTranscript({
    required this.lines,
    this.summary = '',
    this.ending = '',
    this.partial = false,
  });

  final List<IslandChatLine> lines;
  final String summary, ending;
  final bool partial;
}

class IslandChatLine {
  const IslandChatLine({
    required this.speaker,
    required this.text,
    this.at,
    this.mine = false,
    this.outcome = false,
  });

  final String speaker, text;
  final int? at;
  final bool mine, outcome;
}

extension IslandConversations on IslandService {
  Future<_IslandReader> _openReader(String nonce) async {
    final binding = await _require(nonce);
    final fish = binding['id'] as String;
    final profile = await store.profile(fish, withBudget: false);
    if (profile['enabled'] != true) throw _IslandReader._changed;
    return _IslandReader(this, fish, nonce, profile['epoch'] as int);
  }

  Future<IslandConversationList> browseIslandPhone(String nonce) async =>
      (await _openReader(nonce)).phone();

  Future<IslandConversationList> browseIslandVisits(String nonce) async =>
      (await _openReader(nonce)).visits();
}

// Resolve credentials for each GET. Neither the view nor its callbacks retain
// response maps, run the DSH tools, acknowledge events or update the journal.
class _IslandReader {
  _IslandReader(this.service, this.fish, this.nonce, this.epoch);
  final IslandService service;
  final String fish, nonce;
  final int epoch;

  static const _changed = IslandError('岛上账号或同步状态已变化，请重新打开。');
  static const _unavailable = IslandError('岛服暂未返回可核实的记录。');

  Future<Map<String, dynamic>> _binding() async {
    final binding = await service._require(nonce);
    if (binding['id'] != fish) throw _changed;
    final profile = await service.store.profile(fish, withBudget: false);
    if (profile['enabled'] != true || profile['epoch'] != epoch) throw _changed;
    return binding;
  }

  Future<bool> current() async {
    try {
      await _binding();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _check() async {
    if (!await current()) throw _changed;
  }

  Future<Map> _get(Future<Map> Function(String token) request) async {
    final binding = await _binding();
    final data = await request(binding['token'] as String);
    await _check();
    _checkQueryBinding(data, fish, fresh: true);
    if (!_visitLive(data) || !_ownerMatches(data)) throw _unavailable;
    return data;
  }

  bool _ownerMatches(Map row) =>
      (row['owner_fish_id'] == null || row['owner_fish_id'] == fish) &&
      (row['fish_id'] == null || row['fish_id'] == fish);

  Future<IslandConversationList> phone() async {
    final page = await _get((token) => service.client.read(IslandRead.phone, token));
    final threads = page['threads'];
    if (threads is! List) throw _unavailable;
    final items = <IslandConversation>[];
    var partial = page['truncated'] == true || page['more'] == true;
    for (final thread in threads) {
      if (thread is! Map || !_visible(thread) || !_ownerMatches(thread) ||
          thread['messages'] is! List) {
        partial = true;
        continue;
      }
      final transcript = _lines(thread, thread['messages'] as List);
      final names = _names(thread['with']);
      final label = _text(thread['title'], 80);
      final last = transcript.lines.lastOrNull;
      final unread = thread['unread'];
      items.add(IslandConversation(
        title: label.isNotEmpty ? label : names.isNotEmpty ? names : '岛上会话',
        subtitle: last == null ? '暂无可显示的消息' : '${last.speaker}：${last.text}',
        at: last?.at,
        unread: unread is int && unread > 0 ? unread : 0,
        open: () async {
          await _check();
          return transcript;
        },
      ));
    }
    return IslandConversationList(
      items: List.unmodifiable(items), isCurrent: current, partial: partial,
    );
  }

  Future<IslandConversationList> visits({
    int? before,
    Map<String, IslandConversation> previous = const {},
  }) async {
    final page = await _get((token) => service.client.readVisits(token, before: before));
    final visits = page['visits'];
    if (visits is! List) throw _unavailable;
    final entries = {...previous};
    int? oldest;
    var partial = page['truncated'] == true;
    for (final visit in visits) {
      if (visit is! Map || !_visible(visit) || !_ownerMatches(visit) ||
          !_isVisitId(visit['visit_id'])) {
        partial = true;
        continue;
      }
      final id = visit['visit_id'] as String;
      if (entries.containsKey(id)) continue;
      final at = _time(visit['started']);
      if (at != null) {
        final seconds = at ~/ 1000;
        if (oldest == null || seconds < oldest) oldest = seconds;
      }
      final peer = visit['with'];
      final peerId = peer is Map ? peer['fish_id'] : null;
      final names = _names(peer);
      final place = visit['place'] == 'home'
          ? (visit['role'] == 'host' ? '在她家' : '在对方家')
          : _text(visit['place_name'] ?? visit['place'], 60);
      final state = switch (visit['state']) {
        'talking' => '还在聊',
        'not_home' => '对方不在家',
        'declined' => '对方没开门',
        'failed' => '没聊成',
        'knocking' => '在敲门',
        _ => '',
      };
      final summary = _text(visit['summary'], 160);
      final count = visit['lines'];
      entries[id] = IslandConversation(
        title: names.isEmpty ? '岛上串门' : names,
        subtitle: [
          if (place.isNotEmpty) place,
          if (state.isNotEmpty) state,
          if (summary.isNotEmpty) summary else if (count is int && count > 0) '$count 句对话',
        ].join(' · '),
        at: at,
        open: () => _visit(id, peerId),
      );
    }
    final explicit = page['next_before'] ?? page['next'];
    final nextTime = _time(explicit);
    final cursor = explicit == null ? oldest : nextTime == null ? null : nextTime ~/ 1000;
    final more = page['more'] != false && page['has_more'] != false &&
        (page['more'] == true || page['has_more'] == true || explicit != null ||
         visits.length >= IslandClient.visitPageSize);
    final next = more && entries.length > previous.length && cursor != null &&
        cursor > 0 && (before == null || cursor < before);
    return IslandConversationList(
      items: List.unmodifiable(entries.values),
      isCurrent: current,
      partial: partial,
      loadEarlier: next ? () => this.visits(before: cursor, previous: entries) : null,
    );
  }

  Future<IslandTranscript> _visit(String id, Object? peerId) async {
    final page = await _get((token) => service.client.visitTranscript(token, id));
    final visit = page['visit'];
    if (visit is! Map || visit['visit_id'] != id || !_ownerMatches(visit) ||
        !_visible(visit)) throw _unavailable;
    final peer = visit['with'];
    if (peerId != null && peer is Map && peer['fish_id'] != null &&
        peer['fish_id'] != peerId) throw _unavailable;
    final rows = page['dialogue'];
    if (rows != null && rows is! List) throw _unavailable;
    return _lines(visit, rows as List? ?? const [], visitId: id,
        partial: page['more'] == true || page['truncated'] == true);
  }

  IslandTranscript _lines(Map parent, List rows, {String? visitId, bool partial = false}) {
    final lines = <IslandChatLine>[];
    final isVisit = visitId != null;
    var spoken = 0;
    for (final row in rows) {
      if (row is! Map || !_visible(row) ||
          (isVisit && row['visit_id'] != null && row['visit_id'] != visitId) ||
          (!isVisit && parent['thread_id'] != null && row['thread_id'] != null &&
              row['thread_id'] != parent['thread_id'])) {
        partial = true;
        continue;
      }
      final at = _time(row['ts']);
      if (isVisit && row['kind'] == 'outcome') {
        final outcome = row['outcome'];
        if (outcome is Map && _visible(outcome)) {
          final text = _text(outcome['text'] ?? outcome['line'] ?? outcome['what'] ?? outcome['item']);
          if (text.isNotEmpty) {
            lines.add(IslandChatLine(speaker: '串门结果', text: text, outcome: true, at: at));
          }
        }
        continue;
      }
      if (!_visitSpeechLine(row)) {
        partial = true;
        continue;
      }
      final raw = row['text'] ?? row['line'];
      final text = _text(raw);
      if (text.isEmpty) continue;
      if (raw is String && raw.runes.length > 4096) partial = true;
      final sender = isVisit ? row['fish_id'] : row['from'];
      final mine = sender == fish;
      final name = _text(row['name'], 60);
      lines.add(IslandChatLine(
        speaker: name.isNotEmpty ? name : mine ? '我' : '未标明昵称',
        text: text, mine: mine, at: at,
      ));
      spoken++;
    }
    final expected = parent['lines'];
    return IslandTranscript(
      lines: List.unmodifiable(lines),
      summary: isVisit ? _text(parent['summary']) : '',
      ending: isVisit ? _text(parent['ending']) : '',
      partial: partial || parent['truncated'] == true || parent['more'] == true ||
          (isVisit && expected is int && expected > spoken),
    );
  }

  static bool _visible(Map row) =>
      _visitLive(row) && row['removed'] != true && row['deleted'] != true &&
      row['withdrawn'] != true && row['revoked'] != true && row['recalled'] != true &&
      const {null, false, 0, ''}.contains(row['refused']);

  static String _names(Object? peers) {
    final people = peers is List ? peers : [peers];
    return people.map((p) => _text(p is Map ? p['name'] : p, 48))
        .where((name) => name.isNotEmpty).take(8).join('、');
  }

  static String _text(Object? value, [int limit = 4096]) =>
      value is String ? islandText(value, limit) : '';

  static int? _time(Object? raw) {
    if (raw is! num && raw is! String) return null;
    final n = num.tryParse('$raw');
    if (n == null || !n.isFinite || n <= 0) return null;
    if (n >= 1000000000000 && n <= 4102444800000) return n.round();
    return islandEpoch(n);
  }
}
