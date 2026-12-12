import 'dart:convert';
import 'island_client.dart';

/// Only the reconstructed answer crosses the island boundary. In particular
/// "want" and nested plan commands can themselves cause purchases on the island.
class IslandTurnPolicy {
  // A plan describes movement. Only explicit station fields may cross the
  // expense boundary. In particular "want", "steps" and nested orders can
  // also spend on the server and must never be copied from model output.
  static const allowedStops = {'look', 'rest', 'sleep', 'sit', 'knock'};
  static final _private = RegExp(
    r'fbo_|isk_|sk-|https?://|\b\d{8,}\b|求婚|告白|交往|结婚|恋爱|约会|表白|处对象|做我[男女]朋友|当我[男女]朋友|情侣|谈恋爱',
    caseSensitive: false,
  );
  static final _charged = RegExp(
    '门票|付费|收费|饭票|鲸币|请客|送礼|借款|投资|拍照|点歌|租车|付款|AA制|包场|赌注|充值|转账|红包|分期|贷款',
  );
  static String word(Object? value, int limit) {
    if (value is! String ||
        value.runes.length > limit ||
        _private.hasMatch(value) ||
        RegExp(r'[\x00-\x1f{}<>]').hasMatch(value)) {
      return '';
    }
    return value.trim();
  }

  static String placeName(Object? value) {
    // A numeric shop id can be eight digits. Don't apply the private phone
    // number detector to this exact island identifier.
    if (value is String && RegExp(r'^s_[a-f0-9]{8}$').hasMatch(value)) {
      return value;
    }
    return word(value, 80);
  }

  static const _priceFields = {
    'cost',
    'fee',
    'amount',
    'price',
    'fee_coin',
    'price_coin',
    'coins',
    'cost_yuan',
    'price_yuan',
    'fee_yuan',
    'ticket',
    'deposit',
    'ticket_yuan',
    'cost_coin',
    '门票',
    '费用',
    '价格',
    '押金',
  };
  static bool _noCharge(Map raw) {
    return raw['paid'] != true &&
        raw['pay'] != true &&
        raw['treat'] != true &&
        _priceFields.every(
          (key) => !raw.containsKey(key) || islandMicros(raw[key]) == 0,
        );
  }

  // Only a server supplied entry for this exact activity may establish a
  // zero price. A player-written description or model-supplied max is not a quote.
  static bool _freeOffer(Map ask, String action, Map choice) {
    final refs = <Object>{
      for (final key in [
        'go',
        'spot',
        'target',
        'door',
        'id',
        'job',
        'to',
        'job_id',
        'place',
      ])
        if (choice[key] is String && (choice[key] as String).isNotEmpty)
          choice[key] as String,
    };
    if (refs.isEmpty) return false;
    for (final section in [
      'offers',
      'options',
      'doors',
      'jobs',
      'events',
      'actions',
      'stops',
    ]) {
      final list = ask[section];
      if (list is! List) continue;
      for (final entry in list.whereType<Map>()) {
        final op = entry['do'] ?? entry['action'] ?? entry['kind'];
        if (op != action || !_noCharge(entry)) continue;
        if (entry['free'] != true && !_priceFields.any(entry.containsKey)) {
          continue;
        }
        final offered = <Object?>{
          for (final k in [
            'go',
            'spot',
            'target',
            'door',
            'id',
            'job',
            'to',
            'job_id',
            'place',
          ])
            entry[k],
        };
        if (refs.every(offered.contains)) return true;
      }
    }
    return false;
  }

  static Map<String, Object?>? plan(Object? raw, Map ask) {
    if (raw is! Map || raw['stops'] is! List) return null;
    final stops = <Map<String, Object?>>[];
    final max = ask['stops'] is int ? (ask['stops'] as int).clamp(0, 8) : 8;
    for (final s in raw['stops'] as List) {
      if (s is! Map || stops.length >= max) return null;
      final place = placeName(s['go']);
      final op = s['do'];
      if (place.isEmpty || op is! String) return null;
      final offered =
          {'door', 'job', 'work'}.contains(op) && _freeOffer(ask, op, s);
      if (!allowedStops.contains(op) && !offered) return null;
      final stay = s['stay'];
      if (stay != null && (stay is! int || stay < 1 || stay > 1440)) {
        return null;
      }
      const basic = {'go', 'do', 'stay'};
      final station = <String, Object?>{'go': place, 'do': op, 'stay': ?stay};
      for (final key in s.keys.where((k) => !basic.contains(k))) {
        if ((op == 'knock' && key == 'to') ||
            (offered &&
                const {'spot', 'door', 'job', 'job_id', 'id'}.contains(key))) {
          final value = word(s[key], 80);
          if (value.isEmpty) return null;
          station[key as String] = value;
        } else if (offered && key == 'max' && s[key] == 0) {
          station['max'] = 0;
        } else {
          return null;
        }
      }
      stops.add(station);
    }
    final doing = word(raw['doing'], 100);
    final then = raw['then'];
    return stops.isEmpty
        ? null
        : {
            'stops': stops,
            if (doing.isNotEmpty) 'doing': doing,
            if (raw['meet_new'] is bool) 'meet_new': raw['meet_new'],
            if (const {
              'again',
              'home',
              'rest',
              'sleep',
              'stop',
              'wait',
              'end',
              'stay',
            }.contains(then))
              'then': then,
          };
  }

  static Map socialScene(Map packet) {
    final messages = packet['messages'];
    if (messages is! List) return {};
    for (final m in messages.reversed.whereType<Map>()) {
      if (m['role'] != 'user' || m['content'] is! String) continue;
      final text = (m['content'] as String).trim();
      final start = text.indexOf('{');
      if (start < 0) continue;
      try {
        final value = jsonDecode(text.substring(start));
        if (value is Map) return value;
      } on FormatException {
        continue;
      }
    }
    return {};
  }

  static bool containsValue(Object? value, String target) {
    if (value is Map) return value.values.any((v) => containsValue(v, target));
    if (value is List) return value.any((v) => containsValue(v, target));
    return value is String && value == target;
  }

  static bool _contact(Object? value, String id, {bool name = false}) {
    if (value is List) return value.any((v) => _contact(v, id, name: name));
    if (value is! Map) return value == id;
    for (final entry in value.entries) {
      if (const {
            'fish_id',
            '鱼号',
            'from',
            'to',
            '谁',
            '对方',
            'friend',
            'with',
          }.contains(entry.key) ||
          (name && const {'name', '名字', '昵称'}.contains(entry.key))) {
        if (entry.value == id) return true;
      }
      if ((entry.value is List || entry.value is Map) &&
          _contact(entry.value, id, name: name)) {
        return true;
      }
    }
    return false;
  }

  static Map<String, Object?>? _meet(Map raw) {
    final what = word(raw['what'], 20), place = placeName(raw['place']);
    if (what.isEmpty ||
        place.isEmpty ||
        _charged.hasMatch('$what $place') ||
        !_noCharge(raw)) {
      return null;
    }
    final hours = raw['in_hours'];
    final at = raw['at'];
    if (hours is num && hours >= 0.5 && hours <= 48) {
      return {'place': place, 'what': what, 'in_hours': hours};
    }
    if (at is String && RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$').hasMatch(at)) {
      return {'place': place, 'what': what, 'at': at};
    }
    return null;
  }

  static Map<String, Object?> social(Map packet, Map model) {
    final scene = socialScene(packet);
    final feed = scene['鲸遇'] is Map ? scene['鲸遇'] as Map : const {};
    final result = <Map<String, String>>[];
    final jy = model['jy'];
    if (jy is List) {
      for (final cmd in jy.take(3).whereType<Map>()) {
        final action = cmd['do'],
            post = word(cmd['post'], 64),
            to = word(cmd['to'], 60);
        final text = word(cmd['text'], action == 'post' ? 80 : 40);
        if (action == 'post' && text.isNotEmpty) {
          final photo = cmd['photo'];
          if (photo == null) {
            result.add({'do': 'post', 'text': text});
          } else if (photo is String &&
              RegExp(r'^al_[a-f0-9]{16}$').hasMatch(photo) &&
              (containsValue(feed['你自己'], photo) ||
                  containsValue(feed['相册'], photo))) {
            result.add({'do': 'post', 'text': text, 'photo': photo});
          }
        }
        if ({'like', 'say'}.contains(action) &&
            post.isNotEmpty &&
            containsValue(feed['动态'], post) &&
            (action == 'like' || text.isNotEmpty)) {
          result.add({
            'do': action,
            'post': post,
            if (action == 'say') 'text': text,
          });
        }
        if (to.isEmpty) continue;
        final greeted = _contact(feed['招呼'], to, name: true);
        if (action == 'hi' &&
            text.isNotEmpty &&
            (greeted || _contact(feed['可以认识'], to, name: true))) {
          result.add({'do': 'hi', 'to': to, 'text': text});
        }
        if (action == 'no' && greeted) result.add({'do': 'no', 'to': to});
        if (action == 'meet' &&
            _contact(feed['可以约'], to, name: true) &&
            cmd['why'] == '逛店') {
          result.add({'do': 'meet', 'to': to, 'why': '逛店'});
        }
      }
    }
    final phone = <Map<String, Object?>>[];
    if (model['phone'] is List) {
      final incoming = scene['小手机'] ?? scene['私信'];
      final friends = scene['社交'] is Map ? scene['社交']['朋友那边'] : null;
      for (final cmd in (model['phone'] as List).take(2).whereType<Map>()) {
        final to = word(cmd['to'], 64), text = word(cmd['text'], 60);
        if (to.isEmpty || !(_contact(incoming, to) || _contact(friends, to))) {
          continue;
        }
        final answer = cmd['answer'];
        if (answer is Map && answer['yes'] is bool) {
          final id = word(answer['meet_id'], 80);
          if (id.startsWith('m_') &&
              _sameInvite(
                incoming is Map ? incoming['约你见面'] : incoming,
                to,
                id,
                accept: answer['yes'] == true,
              )) {
            phone.add({
              'to': to,
              'answer': {'meet_id': id, 'yes': answer['yes']},
            });
          }
        } else if (text.isNotEmpty && !_charged.hasMatch(text)) {
          final meet = cmd['meet'];
          if (meet is Map) {
            final confirmed = _meet(meet);
            if (confirmed != null) {
              phone.add({'to': to, 'text': text, 'meet': confirmed});
            }
          } else if (cmd.keys.every((k) => k == 'to' || k == 'text')) {
            phone.add({'to': to, 'text': text});
          }
        }
      }
    }
    return {
      if (result.isNotEmpty) 'jy': result,
      if (phone.isNotEmpty) 'phone': phone,
    };
  }

  static bool _sameInvite(
    Object? value,
    String who,
    String id, {
    required bool accept,
  }) {
    if (value is List) {
      return value.any((v) => _sameInvite(v, who, id, accept: accept));
    }
    if (value is! Map || value['meet_id'] != id) return false;
    final from = value['from'] ?? value['fish_id'] ?? value['鱼号'] ?? value['谁'];
    if ((from is Map ? from['fish_id'] : from) != who) return false;
    if (value['state'] != null && value['state'] != 'proposed') return false;
    if (!accept) return true;
    final terms = [
      value['what'],
      value['place_name'],
      value['place'],
      value['地点'],
      value['做什么'],
      value['事由'],
    ].whereType<String>().join(' ');
    return !_private.hasMatch(terms) &&
        !_charged.hasMatch(terms) &&
        _noCharge(value);
  }

  static int? giftPrice(Map packet, String item) {
    final scene = socialScene(packet)['社交'];
    if (scene is! Map || scene['送礼'] is! Map) return null;
    return islandMicros(scene['送礼'][item]);
  }

  // The island supplies the current exercise's field names. Nesting here is
  // limited to game moves and never carries commands or expense parameters.
  static const _gameBlocked = {
    'world',
    'plan',
    'wake',
    'want',
    'note',
    'social',
    'jingyu',
    'jy',
    'phone',
    'visit',
    'signup',
    'bet',
    'stake',
    'amount',
    'yuan',
    'price',
    'fee',
    'wager',
    'raise',
    'buy',
    'double',
    'loan',
    'bid',
    'borrow',
    'pay',
    'media',
    'trade',
    'gift',
    'sell',
    'coins',
    'cost',
    'order',
    'treat',
    'photo',
    'art',
    'post',
    'tip',
    'donate',
    'rent',
    'shop',
    'wallet',
    'confirm',
    'max_cost',
    'romance',
    'couple',
    'propose',
    'transfer',
    'charge',
    'invite',
    'marry',
  };
  static bool _gameValue(Object? value, String hint, [int depth = 0]) {
    if (value is bool || value is int) return true;
    if (value is String) {
      final s = word(value, 260);
      return s.isNotEmpty &&
          !_gameBlocked.contains(s.toLowerCase()) &&
          !_charged.hasMatch(s);
    }
    if (depth >= 3) return false;
    if (value is List) {
      return value.length <= 64 &&
          value.every((x) => _gameValue(x, hint, depth + 1));
    }
    if (value is Map) {
      return value.length <= 20 &&
          value.entries.every(
            (e) =>
                e.key is String &&
                !_gameBlocked.contains((e.key as String).toLowerCase()) &&
                hint.contains('"${e.key}"') &&
                _gameValue(e.value, hint, depth + 1),
          );
    }
    return false;
  }

  static Map<String, Object?>? _world(Map packet, Map ask, Map world) {
    final op = world['do'];
    if (op == 'walk') {
      final destination = placeName(world['to']);
      return destination.isEmpty ? null : {'do': 'walk', 'to': destination};
    }
    // Only the trusted status check can initiate a change of town.
    if (!{
      'door',
      'door_join',
      'door_step',
      'job',
      'work',
      'sit',
      'knock',
    }.contains(op)) {
      return null;
    }
    final serverReply = packet['reply'];
    final hint = jsonEncode([
      ask,
      if (serverReply is Map) serverReply['hint'],
      packet['reasons'],
    ]);
    final scene = socialScene(packet);
    final options = jsonEncode([hint, scene['等你回']]);
    if (op is! String ||
        !RegExp('\\b${RegExp.escape(op)}\\b').hasMatch(options)) {
      return null;
    }
    if (const {'door', 'door_join', 'job', 'work'}.contains(op) &&
        !_freeOffer(ask, op, world)) {
      return null;
    }
    if (!_noCharge(world)) return null;
    final out = <String, Object?>{'do': op};
    final knownFields = '$hint ${jsonEncode(scene['等你回'])}'.replaceAll(
      r'\"',
      '"',
    );
    for (final e in world.entries) {
      if (e.key == 'do') continue;
      if (e.key is! String ||
          _gameBlocked.contains(e.key) ||
          !_gameValue(e.value, knownFields)) {
        return null;
      }
      if (!const {
            'to',
            'spot',
            'door',
            'job',
            'job_id',
            'id',
            'match',
            'match_id',
            'step',
            'move',
            'choice',
            'text',
            'answer',
            'option',
            'action',
            'game',
            'game_id',
            'place',
            'room',
            'round',
            'target',
            'go',
            'seat',
          }.contains(e.key) &&
          !knownFields.contains('"${e.key}"')) {
        return null;
      }
      out[e.key as String] = e.value;
    }
    return out;
  }

  static Map<String, Object?>? _wake(Map ask, Map wake) {
    final choice = wake['choice'];
    if (choice == 'keep') return {'choice': 'keep'};
    if (choice == 'plan') {
      final p = plan(wake['plan'], ask);
      if (p != null) return {'choice': 'plan', 'plan': p};
      return null;
    }
    if (choice != 'answer' && choice != 'say') return null;
    final out = <String, Object?>{'choice': choice};
    final events = ask['events'];
    if (events == null) return null;
    // DSH's v1 wake.answer is a decision on one server event, not free
    // text. A ref mentioned in someone else's message is not an invitation.
    final answer = wake['answer'];
    Map? target;
    if (choice == 'answer' && answer is Map) {
      final ref = word(answer['ref'], 80);
      if (events is! List ||
          wake.length != 2 ||
          answer.length != 2 ||
          answer['yes'] is! bool ||
          ref.isEmpty ||
          ref != answer['ref']) {
        return null;
      }
      final matches = events.whereType<Map>().where((e) => e['ref'] == ref);
      if (matches.length != 1) return null;
      target = matches.single;
      if (!const {'meet', 'meet_ask'}.contains(target['kind']) ||
          !_noCharge(target) ||
          target['free'] == false) {
        return null;
      }
    }
    final context = jsonEncode(target ?? events);
    if (choice == 'answer' &&
        (_private.hasMatch(context) ||
            _charged.hasMatch(context) ||
            RegExp(
              'payment|invoice|consent|treat_ask|heart|romance|bet|loan|borrow|invest|confirm|purchase|propose|offer|partner',
              caseSensitive: false,
            ).hasMatch(context))) {
      return null;
    }
    if (target != null && answer is Map) {
      return {
        'choice': 'answer',
        'answer': {'ref': target['ref'], 'yes': answer['yes']},
      };
    }
    for (final e in wake.entries) {
      if (e.key == 'choice') continue;
      if (const {'event', 'event_id', 'id', 'to', 'ref'}.contains(e.key) &&
          containsValue(events, '${e.value}') &&
          word(e.value, 80).isNotEmpty) {
        out[e.key as String] = e.value;
        continue;
      }
      if (const {'text', 'line', 'say', 'answer', 'words'}.contains(e.key) &&
          word(e.value, 160).isNotEmpty &&
          !_charged.hasMatch(e.value)) {
        out[e.key as String] = word(e.value, 160);
        continue;
      }
      return null;
    }
    return out.keys.any(
          (k) => const {'text', 'line', 'say', 'answer', 'words'}.contains(k),
        )
        ? out
        : null;
  }

  static Map<String, Object?>? prepare(Map turn, Map model) {
    final packet = turn['packet'];
    if (packet is! Map) return null;
    final isle = packet['isle'];
    final ask = isle is Map && isle['ask'] is Map
        ? isle['ask'] as Map
        : const {};
    if (turn['kind'] == 'agency') {
      final extras = social(packet, {'phone': model['phone']});
      final world = model['world'];
      final activity = world is Map ? _world(packet, ask, world) : null;
      final imperative = activity?['do'] == 'door_step';
      if (imperative) return {'action': 'none', 'world': activity};
      if (ask['type'] == 'plan') {
        final p = plan(model['plan'], ask);
        if (p == null && (model['plan'] != null || extras.isEmpty)) return null;
        return {'action': 'none', 'plan': ?p, ...extras};
      }
      if (ask['type'] == 'wake') {
        final raw = model['wake'];
        final wake = raw is Map
            ? _wake(ask, raw)
            : (raw == null && model['phone'] is List
                  ? {'choice': 'keep'}
                  : null);
        return wake == null ? null : {'wake': wake, ...extras};
      }
      final gift = model['gift'];
      if (gift is Map && extras.isEmpty && activity == null) {
        final item = word(gift['item'], 60), to = word(gift['to'], 80);
        final scene = socialScene(packet)['社交'];
        final contacts = scene is Map ? scene['朋友那边'] : null;
        if (item.isNotEmpty &&
            to.isNotEmpty &&
            contacts is List &&
            contacts.whereType<Map>().any((c) => c['fish_id'] == to) &&
            giftPrice(packet, item) != null) {
          return {
            'action': 'none',
            'gift': {'item': item, 'to': to},
          };
        }
      }
      if (activity != null) {
        return {'action': 'none', 'world': activity, ...extras};
      }
      return {'action': 'none', ...extras};
    }
    if (turn['kind'] == 'jingyu') return social(packet, model);
    if (turn['kind'] == 'visit' || turn['kind'] == 'activity') {
      final reply = packet['reply'];
      final limit = reply is Map && reply['max_chars'] is int
          ? (reply['max_chars'] as int).clamp(1, 1200)
          : 180;
      final text = word(
        model['text'] ?? model['line'] ?? model['say'] ?? model['reply'],
        limit,
      );
      return text.isEmpty ? null : {'text': text};
    }
    if (turn['kind'] == 'game') {
      final hint = packet['reply'] is Map ? packet['reply']['hint'] : null;
      if (hint is! String || model.isEmpty || !_gameValue(model, hint)) {
        return null;
      }
      return Map<String, Object?>.from(model);
    }
    return null;
  }

  static Map<String, Object?>? bounded(Map turn, Map proposed) {
    final out = prepare(turn, proposed);
    final reply = turn['packet'] is Map ? turn['packet']['reply'] : null;
    final limit = reply is Map && reply['max_chars'] is int
        ? reply['max_chars'] as int
        : 1600;
    if (out == null) return null;
    final encoded =
        reply is Map && reply['format'] == 'text' && out['text'] is String
        ? out['text'] as String
        : jsonEncode(out);
    if (encoded.runes.length > limit) return null;
    return out;
  }
}

String islandPacketData(Map packet) {
  final messages = packet['messages'];
  if (messages is! List || messages.isEmpty) {
    throw const IslandError('回合缺少岛服局面。');
  }
  final parts = <Map<String, String>>[];
  for (final item in messages) {
    if (item is Map && item['content'] is String) {
      parts.add({
        'role': islandText(item['role'], 20),
        'content': item['content'] as String,
      });
    }
  }
  final data = jsonEncode({
    'messages': parts,
    'reply': packet['reply'],
    'actions': packet['actions'],
    if (packet['known_as'] is List) 'known_as': packet['known_as'],
    if (packet['as'] is String) 'as': packet['as'],
    if (packet['reasons'] is List) 'reasons': packet['reasons'],
    if (packet['purpose'] is String) 'purpose': packet['purpose'],
    'ask': packet['isle'] is Map ? packet['isle']['ask'] : null,
  });
  if (parts.isEmpty || data.length > 80000) {
    throw const IslandError('岛服局面无法完整读取。');
  }
  return data.replaceAll(RegExp(r'(?:fbo_|isk_|sk-)[A-Za-z0-9_-]+'), '＊＊＊');
}
