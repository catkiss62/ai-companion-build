part of 'island_turn_policy.dart';

/// Optional actions in a live social or visit turn (outside protocol §3h).
/// There is deliberately no direct HTTP route, or fallback to old-town visit.
abstract final class IslandSocialActions {
  static const _trips = {'beach': '海边', 'pier': '码头看日落', 'aquarium': '水族馆'};
  static const _parties = {
    'cafe': '海风咖啡馆',
    'sweet': '贝壳甜品铺',
    'beach': '海边篝火',
    'square': '广场小舞台',
  };
  static const _notes = {
    '一行': (20, 10),
    '加框': (40, 30),
    '头条心意': (60, 100),
    'line': (20, 10),
    'box': (40, 30),
    'headline': (60, 100),
  };

  static bool _open(Object? menu) {
    if (menu is Map) {
      return menu.isNotEmpty &&
          menu['ok'] != false &&
          menu['on'] != false &&
          menu['stale'] != true &&
          menu['enabled'] != false &&
          islandMicros(menu['今天社交预算还剩'] ?? menu['今天还能花']) != 0;
    }
    return menu is List && menu.isNotEmpty ||
        menu is String && menu.trim().isNotEmpty;
  }

  static bool _safe(Object? value, int limit) =>
      value is String &&
      value.isNotEmpty &&
      IslandTurnPolicy.speechWord(value, limit) == value &&
      !IslandTurnPolicy._unsafeSpeech(value, boundary: false);

  static bool _keys(Map value, Set<String> allowed) =>
      value.keys.every(allowed.contains);

  /// The caller grants one spend slot. Only one standalone social action
  /// can occupy it. In particular no attached photography, song or transfer.
  static Map<String, Object?>? agency(Map packet, Map model) {
    const fields = {'trip', 'party', 'paper_note'};
    final key = fields.where((k) => model[k] != null).singleOrNull;
    if (key == null ||
        model['action'] != null && model['action'] != 'none' ||
        model.entries.any(
          (e) =>
              e.value != null &&
              !{key, 'action', 'note', 'next_wake'}.contains(e.key),
        )) {
      return null;
    }
    final cmd = model[key];
    final menu = IslandTurnPolicy.socialScene(packet)['社交'];
    if (cmd is! Map || menu is! Map || !_open(menu)) return null;
    final known = menu['朋友那边'];
    bool friend(Object? id) =>
        id is String &&
        id.isNotEmpty &&
        id != packet['fish_id'] &&
        id == IslandTurnPolicy.word(id, 64) &&
        IslandTurnPolicy._contact(known, id, unique: true);
    final Map<String, Object?> command;
    switch (key) {
      case 'trip':
        final place = cmd['place'], peer = cmd['with'];
        if (!_keys(cmd, {'place', 'with'}) ||
            !_trips.containsKey(place) ||
            peer != null && !friend(peer)) {
          return null;
        }
        command = {'place': place, 'with': ?peer};
      case 'party':
        final guests = cmd['guests'], title = cmd['title'], kind = cmd['kind'];
        if (!_keys(cmd, {'kind', 'venue', 'guests', 'title'}) ||
            !_parties.containsKey(cmd['venue']) ||
            !_safe(kind, 20) ||
            !_safe(title, 60) ||
            IslandTurnPolicy._reservedOrder.hasMatch(kind) ||
            guests is! List ||
            guests.length < 2 ||
            guests.length > 4 ||
            guests.toSet().length != guests.length ||
            !guests.every(friend)) {
          return null;
        }
        command = {
          'kind': kind,
          'venue': cmd['venue'],
          'guests': guests.cast<String>().toList(),
          'title': title,
        };
      case 'paper_note':
        final size = _notes[cmd['size']], peer = cmd['to'];
        if (!_keys(cmd, {'kind', 'size', 'to', 'text'}) ||
            !const {'祝福', '找人', 'bless', 'find'}.contains(cmd['kind']) ||
            size == null ||
            !_safe(cmd['text'], size.$1) ||
            peer != null && !friend(peer)) {
          return null;
        }
        command = {
          'kind': cmd['kind'],
          'size': cmd['size'],
          'to': ?peer,
          'text': cmd['text'],
        };
      default:
        return null;
    }
    final minutes = model['next_wake'];
    return {
      'action': 'none',
      key: command,
      if (minutes is int && minutes >= 5 && minutes <= 480)
        'next_wake': minutes,
    };
  }

  // DSH and AstrBot separate the material object from the dialogue. Never
  // use JSON quoted in a visitor's words as an offer.
  static Object? _visitMenu(Map packet) {
    final messages = packet['messages'];
    if (messages is! List) return null;
    final user = messages.reversed
        .whereType<Map>()
        .where((m) => m['role'] == 'user')
        .firstOrNull;
    final raw = user?['content'];
    if (raw is! String) return null;
    final input = raw.trim();
    if (!input.startsWith('【材料】')) {
      return IslandTurnPolicy.socialScene(packet)['能花的'];
    }
    final material = input.substring('【材料】'.length).split('\n【刚才的对话】').first;
    try {
      final obj = jsonDecode(material);
      return obj is Map ? obj['能花的'] : null;
    } on FormatException {
      return null;
    }
  }

  static Map<String, Object?>? visit(Map packet, Map act) {
    if (!_open(_visitMenu(packet))) return null;
    final item = act['item'];
    switch (act['kind']) {
      case 'cafe':
        if (!_keys(act, {'kind', 'shop', 'item'}) ||
            !const {'cafe', 'sweet'}.contains(act['shop']) ||
            !IslandTurnPolicy._ordinaryLabel(item)) {
          return null;
        }
        return {'kind': 'cafe', 'shop': act['shop'], 'item': item};
      case 'gift':
        final occasion = act['occasion'], words = act['words'];
        if (!_keys(act, {'kind', 'item', 'occasion', 'words'}) ||
            !IslandTurnPolicy._ordinaryLabel(item) ||
            occasion != null && !_safe(occasion, 20) ||
            words != null && !_safe(words, 80)) {
          return null;
        }
        return {
          'kind': 'gift',
          'item': item,
          'occasion': ?occasion,
          'words': ?words,
        };
      case 'trip':
        if (!_keys(act, {'kind', 'place'}) ||
            !_trips.containsKey(act['place'])) {
          return null;
        }
        return {'kind': 'trip', 'place': act['place']};
    }
    return null;
  }

  /// §3h quotes yuan per ticket for trips, per order for all other actions.
  /// Prefer this seat's price over the public tariff. Never read a model price.
  static Map<String, Object?>? spendIntent(Map turn, Map answer) {
    final visit = turn['kind'] == 'visit';
    if (!visit && turn['kind'] != 'agency') return null;
    final kind = visit
        ? (answer['act'] is Map ? answer['act']['kind'] : null)
        : const [
            'trip',
            'party',
            'paper_note',
          ].where(answer.containsKey).singleOrNull;
    if (visit && !const {'cafe', 'gift', 'trip'}.contains(kind)) return null;
    final action = visit ? answer['act'] : answer[kind];
    if (kind == null || action is! Map) return null;
    final packet = turn['packet'] as Map;
    final menu = visit
        ? _visitMenu(packet)
        : IslandTurnPolicy.socialScene(packet)['社交'];
    final quantity = kind == 'trip' && (visit || action['with'] != null)
        ? 2
        : 1;
    final (section, item, label) = switch (kind) {
      'trip' => ('出游', action['place'], _trips[action['place']]),
      'party' => ('组局', action['venue'], _parties[action['venue']]),
      'paper_note' => ('心意', action['size'], action['size']),
      'gift' => ('礼物', action['item'], action['item']),
      _ => ('请客', action['item'], action['item']),
    };
    Object? catalog;
    if (menu is Map) {
      catalog =
          menu[section] ??
          menu[kind] ??
          (kind == 'cafe' ? menu[action['shop']] : null) ??
          (kind == 'gift' ? menu['送礼'] : null);
      if (kind == 'cafe' && catalog is Map) {
        catalog =
            catalog[action['shop']] ??
            catalog[_parties[action['shop']]] ??
            catalog;
      }
    }
    final quoted = catalog is Map
        ? catalog[item] ??
              catalog[label] ??
              (IslandTurnPolicy._priceFields.any(catalog.containsKey)
                  ? catalog
                  : null)
        : catalog;
    final intent = <String, Object?>{'kind': kind, 'label': label};
    if (quoted != null) {
      final row = quoted is Map ? quoted : {'yuan': quoted};
      final prices = IslandTurnPolicy._quote([row]);
      if (prices.isNotEmpty) {
        final units =
            const {
              'total_yuan',
              'total_coin',
              'total_cents',
              'total',
              '总价',
            }.any(row.containsKey)
            ? 1
            : quantity;
        final currency = prices.containsKey('coin') ? 'coin' : 'yuan';
        final cost = islandMicros(prices[currency])! * units;
        return {...intent, currency: _amount(cost)};
      }
      // An explicit but unrecognised price is not permission to bypass the
      // spend ledger. The server receipt will establish the charged amount.
      return intent;
    }
    final cents = kind == 'paper_note' ? _notes[item]?.$2 : 2;
    return {...intent, if (cents != null) 'yuan': islandYuan(cents * quantity)};
  }

  static String _amount(int micros) {
    final fraction = (micros % 1000000)
        .toString()
        .padLeft(6, '0')
        .replaceFirst(RegExp(r'0+$'), '');
    final whole = micros ~/ 1000000;
    return fraction.isEmpty ? '$whole' : '$whole.$fraction';
  }
}
