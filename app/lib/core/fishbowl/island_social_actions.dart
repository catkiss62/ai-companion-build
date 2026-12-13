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

  // §3h has a fixed tariff for these small goods. A live per-fish quote
  // still uses the separate confirmed CNY gift path; a hidden, stale, empty,
  // malformed or explicitly closed catalog is not a missing price.
  static const _fixedGifts = {
    '贺卡',
    '一束小花',
    '贝壳风铃',
    '小夜灯',
    '星星瓶',
    '鲸鱼抱枕',
    '八音盒',
  };

  static Map<String, String> giftQuote(Object? price) =>
      IslandTurnPolicy._quote([price is Map ? price : {'yuan': price}]);

  static bool _catalogGift(Map menu, String item) {
    if (!_fixedGifts.contains(item) || !_open(menu)) return false;
    for (final key in ['送礼', '礼物', 'gift']) {
      if (!menu.containsKey(key)) continue;
      final entries = menu[key];
      if (entries is List && entries.contains(item)) continue;
      if (entries == true) continue;
      return false;
    }
    return true;
  }

  static Map<String, Object?>? gift(Map packet, Map gift, bool allowSpend) {
    final menu = IslandTurnPolicy.socialScene(packet)['社交'];
    final item = gift['item'], to = gift['to'];
    if (menu is! Map ||
        !_open(menu) ||
        !_keys(gift, {'item', 'to', 'occasion', 'words'}) ||
        item is! String ||
        item.isEmpty ||
        item != IslandTurnPolicy.word(item, 60) ||
        to is! String ||
        to.isEmpty ||
        to == packet['fish_id'] ||
        to != IslandTurnPolicy.word(to, 80) ||
        !IslandTurnPolicy._contact(menu['朋友那边'], to, unique: true) ||
        (IslandTurnPolicy.giftPrice(packet, item) == null &&
            !(allowSpend && _catalogGift(menu, item))))
      return null;
    final occasion = gift['occasion'], words = gift['words'];
    // Do not turn an invalid personalized gift into a paid blank card.
    if (occasion != null && occasion != '' && !_safe(occasion, 20) ||
        words != null && words != '' && !_safe(words, 80))
      return null;
    return {
      'item': item,
      'to': to,
      if (occasion != null && occasion != '') 'occasion': occasion,
      if (words != null && words != '') 'words': words,
    };
  }

  // Validate an extension by its live capability and argument roles, not by
  // enumerating each new social verb in Dart. Never treat prose in the scene,
  // model-supplied free flags or a stale guide as a capability. Existing paid
  // operations, profile changes and control fields always keep their own routes.
  // Match operation tokens, not substrings of an event id, place or
  // message. For instance island_chat, postcard and friend_update are not
  // land, card or date commands.
  static final _protectedVerb = RegExp(
    r'(?:^|_)(?:avatar|portrait|profile|rename|account|settings|owner|card|sprite|'
    r'heart|marry|marriage|wedding|romance|romantic|couple|crush|love|date|dating|confess|matchmake|proposal|propose|'
    r'pay|payment|cost|money|order|coin|fee|paid|charge|buy|sell|sale|land|lot|lease|shop|hire|'
    r'keeper|loan|borrow|lend|debt|trade|bank|credit|fund|invest|investment|rent|transfer|'
    r'gift|media|song|photo|camera|album|paint|studio|draw|gallery|recipe|'
    r'bet|bid|auction|treat|party|trip|paper|vehicle|car|house|build|business|'
    r'confirm|consent|auth|toggle|code|script|password|token|delete|remove|'
    r'block|report|ban|eject|kick|admin|manage|change|reset|disable|enable|'
    r'fx|set|sign|signup|join|game|open|close|do|act|plan|walk|go|door|work|job|'
    r'world|wake|visit|phone|jingyu|jy|meet|invite|promise|status|none)(?:_|$)',
  );
  static const _refs = {
    'target',
    'to',
    'fish_id',
    'ref',
    'post',
    'post_id',
    'activity_id',
    'event_id',
    'club_id',
    'id',
    'place',
    'spot',
    'go',
    'item_id',
    'group_id',
  };
  static const _words = {
    'say',
    'text',
    'words',
    'line',
    'intent',
    'message',
    'title',
    'topic',
  };

  static bool _peer(Map packet, String id) {
    if (id == packet['fish_id']) return false;
    final scene = IslandTurnPolicy.socialScene(packet);
    final social = scene['社交'];
    return IslandTurnPolicy._contact(scene['带你的鱼'], id, unique: true) ||
        IslandTurnPolicy._contact(scene['朋友'], id, unique: true) ||
        social is Map &&
            IslandTurnPolicy._contact(social['朋友那边'], id, unique: true) ||
        IslandTurnPolicy._phoneContact(
          islandInbox(scene, jingyu: false),
          id,
          packet['fish_id'],
        );
  }

  // The town's visit action is only available on a live seat. Its
  // 可以去串门 directory is independent of the friends or DM lists. Prefer
  // the ID when an exact name is listed. The official turn also accepts an
  // unlisted nickname, never an unknown ID, the current fish or quoted JSON.
  static String? _visitTarget(Map packet, String target, List<Map> offers) {
    final scene = IslandTurnPolicy.socialScene(packet);
    if (target == packet['fish_id'] || target == packet['as']) return null;
    final social = scene['社交'];
    final matches = <String>{};
    var named = 0;
    for (final pool in [
      scene['可以去串门'],
      scene['朋友'],
      scene['带你的鱼'],
      if (social is Map) social['朋友那边'],
    ]) {
      for (final row in pool is List ? pool : [pool]) {
        if (row is String && row == target) {
          if (identical(pool, scene['可以去串门']) &&
              RegExp(r'^f[0-9_-][a-zA-Z0-9_-]*$').hasMatch(row)) {
            matches.add(row);
          } else {
            named++;
          }
          continue;
        }
        if (row is! Map) continue;
        final id = row['fish_id'] ?? row['鱼号'];
        final name = row['name'] ?? row['名字'] ?? row['昵称'];
        if (target != id && target != name) continue;
        if (id == packet['fish_id'] && id != null ||
            name == packet['as'] && name != null ||
            row['fish_id'] != null &&
                row['鱼号'] != null &&
                row['fish_id'] != row['鱼号'] ||
            IslandTurnPolicy._isGroup(row) ||
            row['stale'] == true ||
            row['_staleRead'] == true ||
            row['enabled'] == false ||
            row['blocked'] == true ||
            row['can_visit'] == false ||
            row['ok'] == false ||
            row['refused'] == true ||
            row['on'] == false)
          return null;
        if (id == null) {
          named++;
        } else if (id is String &&
            RegExp(r'^[a-zA-Z0-9_-]{1,80}$').hasMatch(id)) {
          matches.add(id);
        } else {
          return null;
        }
      }
    }
    if (matches.isNotEmpty) return matches.singleOrNull;
    if (named > 1) return null;
    if (_peer(packet, target) || offers.any((row) => row['target'] == target))
      return target;
    if (RegExp(
          r'^(?:f(?:[0-9]|[_:-])|[a-z]+[_:])',
          caseSensitive: false,
        ).hasMatch(target) ||
        !RegExp(r'^[\p{L}\p{N}·・._-]{1,12}$', unicode: true).hasMatch(target) ||
        RegExp(r'^\d+$').hasMatch(target) ||
        const {
          '我',
          '自己',
          '主人',
          '她',
          '他',
          '它',
          '对方',
          '朋友',
          '大家',
          '全部',
          '所有人',
        }.contains(target)) {
      return null;
    }
    return target;
  }

  static Map<String, Object?>? offered(
    Map packet,
    Map ask,
    Map input,
    String tag,
  ) {
    final op = input[tag];
    if (op is! String || !RegExp(r'^[a-z][a-z0-9_]{1,47}$').hasMatch(op))
      return null;
    final visiting = tag == 'action' && op == 'visit';
    final club = tag == 'action' && op == 'club_join';
    if (!visiting &&
        !club &&
        (_protectedVerb.hasMatch(op) ||
            const {'partner', 'reply', 'replies'}.contains(op)))
      return null;
    final options = [
      packet['actions'],
      packet['offers'],
      ask['actions'],
      ask['offers'],
      ask['options'],
    ];
    final rows = <Map>[];
    bool named = false;
    for (final list in options.whereType<List>()) {
      for (final row in list) {
        if (row == op && identical(list, packet['actions'])) named = true;
        if (row is Map &&
            (row[tag] ?? row['action'] ?? row['do'] ?? row['kind']) == op) {
          rows.add(row);
        }
      }
    }
    if (rows.isEmpty && !named) return null;
    // A name alone (legacy actions catalog) grants no generic execution.
    // §3 defines the field shape of a visit. Others need a structured
    // social offer. Match references against one row only.
    final output = <String, Object?>{tag: op};
    for (final e in input.entries) {
      final k = e.key, v = e.value;
      if (k == tag ||
          v == null ||
          tag == 'action' && const {'next_wake', 'note'}.contains(k))
        continue;
      if (visiting &&
          k == 'plan' &&
          v is Map &&
          v.keys.every(const {'hours', 'doing'}.contains)) {
        // Legacy scheduling metadata can accompany a visit. Rebuild it
        // separately so no nested action gets forwarded with the greeting.
        continue;
      }
      if (_words.contains(k)) {
        final line = IslandTurnPolicy._line(v, 120);
        if (line.isEmpty) return null;
        output[k as String] = line;
      } else if (_refs.contains(k) &&
          v is String &&
          v.isNotEmpty &&
          IslandTurnPolicy.word(v, 80) == v &&
          !IslandTurnPolicy._unsafeSpeech(v, boundary: false) &&
          (!const {'target', 'to', 'fish_id'}.contains(k) ||
              v != packet['fish_id'])) {
        output[k as String] = v;
      } else {
        return null;
      }
    }
    if (visiting &&
        (output['target'] == null ||
            !output.keys.every(
              const {'action', 'target', 'place', 'intent', 'say'}.contains,
            )))
      return null;
    if (visiting) {
      final target = _visitTarget(packet, output['target'] as String, rows);
      if (target == null) return null;
      output['target'] = target;
      final plan = input['plan'];
      if (plan is Map &&
          plan['hours'] is num &&
          (plan['hours'] as num) >= 0.5 &&
          (plan['hours'] as num) <= 8 &&
          IslandTurnPolicy._line(plan['doing'], 30).isNotEmpty) {
        output['plan'] = {
          'hours': plan['hours'],
          'doing': IslandTurnPolicy._line(plan['doing'], 30),
        };
      }
    }
    if (rows.isEmpty) return visiting ? output : null;
    final matches = rows
        .where(
          (row) =>
              _refs.every((key) => row[key] == null || row[key] == output[key]),
        )
        .toList();
    if (matches.length != 1) return null;
    final offer = matches.single;
    if (offer['enabled'] == false ||
        offer['ok'] == false ||
        offer['stale'] == true ||
        offer['on'] == false ||
        !IslandTurnPolicy._freeMeeting(offer) ||
        offer['restricted'] == true ||
        offer['requires_confirmation'] == true ||
        offer['requires_payment'] == true)
      return null;
    if (!visiting && !IslandTurnPolicy._explicitlyFree(offer)) {
      // An unpriced utterance has no spend authority. Require a live social
      // role and plain message/recipient arguments. Never infer that another
      // ambiguous, unpriced action (e.g. a ticket) is free.
      const metadata = {
        'do',
        'action',
        'kind',
        'category',
        'type',
        'scope',
        'label',
        'name',
        'description',
        'hint',
        'on',
        'enabled',
        'ok',
        'stale',
        'free',
        'paid',
        'pay',
        'requires_payment',
        'requires_confirmation',
        'restricted',
      };
      const recipients = {
        'target',
        'to',
        'fish_id',
        'post',
        'post_id',
        'club_id',
      };
      if (club ||
          !output.keys.any(
            (k) => _words.contains(k) || recipients.contains(k),
          ) ||
          output.keys.any(
            (k) => k != tag && !_words.contains(k) && !recipients.contains(k),
          ) ||
          offer.entries.any(
            (e) =>
                !(metadata.contains(e.key) ||
                    _refs.contains(e.key) ||
                    _words.contains(e.key)) ||
                e.value is Map ||
                e.value is List,
          ))
        return null;
    }
    if (!visiting &&
        !club &&
        ![offer['category'], offer['type'], offer['scope'], offer['kind']].any(
          const {
            'social',
            'interaction',
            'friend',
            'chat',
            '社交',
            '互动',
          }.contains,
        ))
      return null;
    for (final key in output.keys.where(_refs.contains)) {
      if (offer[key] == output[key] ||
          visiting && (key == 'place' || key == 'target'))
        continue;
      if (!const {'to', 'target', 'fish_id'}.contains(key) ||
          !_peer(packet, output[key] as String))
        return null;
    }
    return output;
  }

  /// An optional photo belongs to this outing. It must not be reissued as
  /// a second /photo request, and shares the app's normal weekly quota.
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
    final photo = cmd['photo'];
    if (photo != null && !const {'plain', 'art'}.contains(photo)) return null;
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
        if (!_keys(cmd, {'place', 'with', 'photo'}) ||
            !_trips.containsKey(place) ||
            peer != null && !friend(peer)) {
          return null;
        }
        command = {'place': place, 'with': ?peer, 'photo': ?photo};
      case 'party':
        final guests = cmd['guests'], title = cmd['title'], kind = cmd['kind'];
        if (!_keys(cmd, {'kind', 'venue', 'guests', 'title', 'photo'}) ||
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
          'photo': ?photo,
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

  static bool inviteAllowed(Map packet, Map act, bool canSpend) {
    final game = act['game'];
    if (game is! String ||
        !RegExp(r'^[A-Za-z0-9_\-\u3400-\u9fff]{1,40}$').hasMatch(game) ||
        !IslandTurnPolicy._ordinaryLabel(game)) {
      return false;
    }
    final offers = packet['offers'];
    if (offers is List) {
      final offered = offers.whereType<Map>().where(
        (row) => row['kind'] == 'invite',
      );
      final matches = offered.where((row) => row['game'] == game);
      if (offered.isNotEmpty &&
          (matches.isEmpty || matches.any((r) => !_open(r)))) {
        return false;
      }
    }
    return canSpend ||
        act['treat'] != true &&
            IslandTurnPolicy._freeOffer(packet, 'invite', act);
  }

  static Map<String, Object?>? visit(Map packet, Map act) {
    final menu = _visitMenu(packet);
    if (!_open(menu)) return null;
    final item = act['item'];
    final kind = act['kind'];
    // The counterpart is bound to this visit. Do not allow model-supplied
    // recipients, price fields, references or a nested order in an act.
    bool fields(Set<String> allowed) =>
        _keys(act, {'kind', ...allowed}) &&
        allowed.every(
          (k) =>
              !act.containsKey(k) ||
              _safe(act[k], switch (k) {
                'words' || 'wish' || 'scene' => 80,
                'title' => 60,
                'venue_id' => 64,
                _ => 32,
              }),
        );
    bool available(String section) {
      if (menu is! Map) return true;
      final entry = _section(menu, kind, section);
      if (entry != null) return entry is Map ? _open(entry) : entry != false;
      if (kind == 'meal') return true;
      final offers = packet['offers'];
      return offers is List &&
          offers.whereType<Map>().any(
            (row) => row['kind'] == kind && _open(row),
          );
    }

    switch (kind) {
      case 'meal':
        if (!available('吃饭') ||
            !fields({'shop', 'item', 'dish'}) ||
            item != null && !IslandTurnPolicy._ordinaryLabel(item)) {
          return null;
        }
        return Map<String, Object?>.from(act);
      case 'photo':
        if (!available('拍照') ||
            !_keys(act, {'kind', 'style', 'pay', 'scene', 'occasion'}) ||
            !const {null, 'me'}.contains(act['pay']) ||
            !const {null, 'plain', 'art'}.contains(act['style']) ||
            act['scene'] != null && !_safe(act['scene'], 80) ||
            act['occasion'] != null && !_safe(act['occasion'], 20)) {
          return null;
        }
        return Map<String, Object?>.from(act);
      case 'song':
        if (!available('点歌') ||
            !fields({'title', 'singer', 'words', 'occasion'}) ||
            act['title'] == null ||
            act['occasion'] == 'confess') {
          return null;
        }
        return Map<String, Object?>.from(act);
      case 'paint':
        if (!available('请人画画') ||
            !fields({'venue_id', 'wish', 'occasion'}) ||
            act['venue_id'] is! String ||
            !RegExp(r'^[A-Za-z0-9_\-]{1,64}$').hasMatch(act['venue_id'])) {
          return null;
        }
        return Map<String, Object?>.from(act);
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

  /// Return a media category only for an actual new generation, never an
  /// album attachment, a gallery purchase or an invitation to take a photo.
  static Object? _section(Map menu, Object? kind, String label) {
    final direct = menu[kind] ?? menu[label];
    if (direct != null) return direct;
    final aliases = switch (kind) {
      'photo' => ['普通照', '艺术照', '合照', '拍照点歌', '拍照价格'],
      'song' => ['拍照点歌', '点歌价格'],
      'paint' => ['画画', '绘画', '画铺', '画画价格'],
      _ => const <String>[],
    };
    for (final alias in aliases) {
      if (menu[alias] != null) return menu[alias];
    }
    return null;
  }

  static String? embeddedCategory(Map answer) {
    final act = answer['act'];
    if (act is Map) {
      if (act['kind'] == 'photo') {
        return act['style'] == 'art' ? 'art' : 'photo';
      }
      if (const {'song', 'paint'}.contains(act['kind'])) {
        return act['kind'] as String;
      }
    }
    for (final key in ['trip', 'party']) {
      final social = answer[key];
      if (social is Map && social['photo'] != null) {
        return social['photo'] == 'art' ? 'art' : 'photo';
      }
    }
    if (answer['jy'] is List &&
        (answer['jy'] as List).whereType<Map>().any(
          (x) => x['do'] == 'post' && x['photo'] == 'new',
        )) {
      return 'photo';
    }
    return null;
  }

  static Map<String, Object?>? _visitCharge(Map packet, Map act) {
    final op = act['kind'];
    if (op == 'invite') {
      if (act['treat'] != true &&
          IslandTurnPolicy._freeOffer(packet, 'invite', act)) {
        return null;
      }
      final offers = IslandTurnPolicy._offers(packet, 'invite', act);
      final offer = offers.singleOrNull;
      final charge = <String, Object?>{'kind': 'invite', 'label': '邀局'};
      if (offer == null) return charge;
      if (offer.containsKey('seat_fee')) {
        // Only a per-seat price with an explicit unit can be doubled for a
        // treat. Never assume an unlabelled fee means yuan or whale coins.
        final quote = IslandTurnPolicy._quote([
          {
            'fee': offer['seat_fee'],
            for (final key in ['unit', 'currency', '币种'])
              if (offer.containsKey(key)) key: offer[key],
          },
        ]);
        if (quote.isNotEmpty) {
          final amount = islandMicros(quote.values.single)!;
          charge[quote.keys.single] = _amount(
            amount * (act['treat'] == true ? 2 : 1),
          );
        }
        return charge;
      }
      return {
        ...charge,
        ...IslandTurnPolicy._quote([offer]),
      };
    }
    final label = switch (op) {
      'meal' => '吃饭',
      'photo' => '拍照',
      'song' => '点歌',
      'paint' => '请人画画',
      _ => null,
    };
    if (label == null) return null;
    final menu = _visitMenu(packet);
    final entry = menu is Map ? _section(menu, op, label) : null;
    final quote = IslandTurnPolicy._quote([
      if (entry is Map) entry else if (entry != null) {'yuan': entry},
    ]);
    return {
      'kind': embeddedCategory({'act': act}) ?? op,
      'label': label,
      ...quote,
      if (op == 'song' &&
          (islandMicros(quote['yuan']) ?? 0) < 1000000 &&
          quote['coin'] == null)
        'yuan': '1',
    };
  }

  /// §3h quotes yuan per ticket for trips, per order for all other actions.
  /// Prefer this seat's price over the public tariff. Never read a model price.
  static Map<String, Object?>? spendIntent(Map turn, Map answer) {
    final visit = turn['kind'] == 'visit';
    if (turn['kind'] == 'jingyu' && embeddedCategory(answer) == 'photo') {
      return {'kind': 'photo', 'label': '鲸遇现拍'};
    }
    if (visit && answer['act'] is Map && turn['packet'] is Map) {
      final charge = _visitCharge(turn['packet'], answer['act']);
      if (charge != null) return charge;
    }
    if (!visit && turn['kind'] != 'agency') return null;
    if (!visit && answer['gift'] is Map) {
      final item = answer['gift']['item'], packet = turn['packet'];
      if (item is! String || packet is! Map) return null;
      final menu = IslandTurnPolicy.socialScene(packet)['社交'];
      if (menu is! Map || !_catalogGift(menu, item)) return null;
      return {'kind': 'gift', 'label': item, 'yuan': '0.02'};
    }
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
