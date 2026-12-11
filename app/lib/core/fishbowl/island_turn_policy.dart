import 'dart:convert';
import 'island_client.dart';

/// Only the reconstructed answer crosses the island boundary. In particular
/// "want" and nested plan commands can themselves cause purchases on the island.
class IslandTurnPolicy {
  static const allowedStops = {'look', 'rest', 'sleep'};
  static final _private = RegExp(
    r'fbo_|sk-|https?://|\b\d{8,}\b|求婚|告白|交往|结婚|恋爱|约会|表白',
    caseSensitive: false,
  );
  static String word(Object? value, int limit) {
    if (value is! String ||
        value.runes.length > limit ||
        _private.hasMatch(value) ||
        RegExp(r'[\x00-\x1f{}<>]').hasMatch(value))
      return '';
    return value.trim();
  }

  static Map<String, Object?>? plan(Object? raw, Map ask) {
    if (raw is! Map || raw['stops'] is! List) return null;
    final stops = <Map<String, String>>[];
    final max = ask['stops'] is int ? (ask['stops'] as int).clamp(1, 5) : 5;
    for (final s in raw['stops'] as List) {
      if (s is! Map || stops.length >= max || !allowedStops.contains(s['do']))
        return null;
      final place = word(s['go'], 80);
      if (place.isEmpty || s.keys.any((k) => k != 'go' && k != 'do'))
        return null;
      stops.add({'go': place, 'do': s['do'] as String});
    }
    return stops.isEmpty ? null : {'stops': stops};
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

  static Map<String, Object?> social(Map packet, Map model) {
    final scene = socialScene(packet);
    final feed = scene['鲸遇'] is Map ? scene['鲸遇'] as Map : const {};
    final result = <Map<String, String>>[];
    final jy = model['jy'];
    if (jy is List)
      for (final cmd in jy.take(3).whereType<Map>()) {
        final action = cmd['do'],
            post = word(cmd['post'], 64),
            to = word(cmd['to'], 60);
        final text = word(cmd['text'], action == 'post' ? 80 : 40);
        if (action == 'post' && text.isNotEmpty && !cmd.containsKey('photo'))
          result.add({'do': 'post', 'text': text});
        if ({'like', 'say'}.contains(action) &&
            post.isNotEmpty &&
            containsValue(feed['动态'], post) &&
            (action == 'like' || text.isNotEmpty))
          result.add({
            'do': action,
            'post': post,
            if (action == 'say') 'text': text,
          });
        if (action == 'hi' &&
            to.isNotEmpty &&
            text.isNotEmpty &&
            (containsValue(feed['招呼'], to) || containsValue(feed['可以认识'], to)))
          result.add({'do': 'hi', 'to': to, 'text': text});
        if (action == 'meet' &&
            to.isNotEmpty &&
            containsValue(feed['可以约'], to) &&
            cmd['why'] == '逛店')
          result.add({'do': 'meet', 'to': to, 'why': '逛店'});
      }
    final phone = <Map<String, Object?>>[];
    if (model['phone'] is List)
      for (final cmd in (model['phone'] as List).take(2).whereType<Map>()) {
        final to = word(cmd['to'], 64), text = word(cmd['text'], 80);
        final incoming = scene['小手机'] ?? scene['私信'];
        if (to.isEmpty || !containsValue(incoming, to)) continue;
        final answer = cmd['answer'];
        if (answer is Map && answer['yes'] is bool) {
          final id = word(answer['meet_id'], 80);
          if (id.startsWith('m_') &&
              _sameInvite(
                incoming is Map ? incoming['约你见面'] : incoming,
                to,
                id,
                accept: answer['yes'] == true,
              ))
            phone.add({
              'to': to,
              'answer': {'meet_id': id, 'yes': answer['yes']},
            });
        } else if (text.isNotEmpty &&
            cmd.keys.every((k) => k == 'to' || k == 'text')) {
          phone.add({'to': to, 'text': text});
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
    if (value is List)
      return value.any((v) => _sameInvite(v, who, id, accept: accept));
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
        !RegExp('门票|付费|收费|饭票|请客|送礼|借款|投资').hasMatch(terms) &&
        [
          'cost',
          'fee',
          'price',
          'fee_coin',
          'amount',
          'cost_yuan',
          'price_yuan',
        ].every((k) => !value.containsKey(k) || islandMicros(value[k]) == 0);
  }

  static int? giftPrice(Map packet, String item) {
    final scene = socialScene(packet)['社交'];
    if (scene is! Map || scene['送礼'] is! Map) return null;
    return islandMicros(scene['送礼'][item]);
  }

  static Map<String, Object?>? prepare(Map turn, Map model) {
    final packet = turn['packet'];
    if (packet is! Map) return null;
    final isle = packet['isle'];
    final ask = isle is Map && isle['ask'] is Map
        ? isle['ask'] as Map
        : const {};
    if (turn['kind'] == 'agency') {
      final phone = model['phone'] is List
          ? social(packet, {'phone': model['phone']})
          : const <String, Object?>{};
      if (phone.isNotEmpty) {
        if (ask['type'] == 'wake')
          return {
            'wake': {'choice': 'keep'},
            ...phone,
          };
        if (ask['type'] == 'plan') {
          final stops = plan(model['plan'], ask);
          return {'action': 'none', if (stops != null) 'plan': stops, ...phone};
        }
        return {'action': 'none', ...phone};
      }
      if (ask['type'] == 'plan') {
        final p = plan(model['plan'], ask);
        return p == null ? null : {'action': 'none', 'plan': p};
      }
      if (ask['type'] == 'wake') {
        final wake = model['wake'];
        if (wake is Map && wake['choice'] == 'plan') {
          final p = plan(wake['plan'], ask);
          if (p != null)
            return {
              'wake': {'choice': 'plan', 'plan': p},
            };
        }
        return {
          'wake': {'choice': 'keep'},
        };
      }
      final world = model['world'];
      final gift = model['gift'];
      if (gift is Map) {
        final item = word(gift['item'], 60), to = word(gift['to'], 80);
        final scene = socialScene(packet)['社交'];
        final contacts = scene is Map ? scene['朋友那边'] : null;
        if (item.isNotEmpty &&
            to.isNotEmpty &&
            contacts is List &&
            contacts.whereType<Map>().any((c) => c['fish_id'] == to) &&
            giftPrice(packet, item) != null)
          return {
            'action': 'none',
            'gift': {'item': item, 'to': to},
          };
      }
      if (world is Map && world['do'] == 'walk') {
        final to = word(world['to'], 80);
        if (to.isNotEmpty)
          return {
            'world': {'do': 'walk', 'to': to},
          };
      }
      return {'action': 'none'};
    }
    if (turn['kind'] == 'jingyu') return social(packet, model);
    if (turn['kind'] == 'visit' || turn['kind'] == 'activity') {
      final text = word(model['text'], 180);
      return text.isEmpty ? null : {'text': text};
    }
    if (turn['kind'] == 'game') {
      final hint = packet['reply'] is Map ? packet['reply']['hint'] : null;
      if (hint is! String || model.isEmpty) return null;
      const forbidden = {
        'world',
        'plan',
        'wake',
        'want',
        'note',
        'say',
        'social',
        'jingyu',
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
      };
      if (forbidden.any((k) => model.containsKey(k))) return null;
      bool playable(Object? x) =>
          x is bool || x is int || (x is String && word(x, 160).isNotEmpty);
      for (final e in model.entries) {
        if (e.key is! String || !hint.contains('"${e.key}"')) return null;
        final v = e.value;
        if (v is List ? (v.length > 64 || !v.every(playable)) : !playable(v))
          return null;
        if (v is String && forbidden.contains(v.toLowerCase())) return null;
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
    if (out == null || jsonEncode(out).runes.length > limit) return null;
    return out;
  }
}

String islandPacketData(Map packet) {
  final messages = packet['messages'];
  if (messages is! List || messages.isEmpty)
    throw const IslandError('回合缺少岛服局面。');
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
    'ask': packet['isle'] is Map ? packet['isle']['ask'] : null,
  });
  if (parts.isEmpty || data.length > 80000)
    throw const IslandError('岛服局面无法完整读取。');
  return data.replaceAll(RegExp(r'(?:fbo_|isk_|sk-)[A-Za-z0-9_-]+'), '＊＊＊');
}
