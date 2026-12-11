import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

class IslandError implements Exception {
  final String message;
  final Duration? retryAfter;
  const IslandError(this.message, {this.retryAfter});
  @override
  String toString() => message;
}

enum IslandRead {
  status('status'),
  receipts('receipts'),
  spending('spending'),
  bonds('bonds'),
  phone('phone'),
  social('social'),
  settings('settings'),
  album('album'),
  myIsland('isle/look');

  final String path;
  const IslandRead(this.path);
}

/// Fixed island endpoints; autonomous submissions are validated before calling answer.
class IslandClient {
  final http.Client Function() open;
  final DateTime Function() clock;
  int _misses = 0;
  DateTime? _fallbackUntil;

  IslandClient({http.Client Function()? open, DateTime Function()? clock})
    : open = open ?? http.Client.new,
      clock = clock ?? DateTime.now;

  Future<Map<String, dynamic>> read(IslandRead kind, String token) =>
      kind == IslandRead.myIsland
      ? look(token, '我的')
      : kind == IslandRead.settings
      ? _send(token, 'settings', body: const {})
      : _send(
          token,
          kind.path,
          query: kind == IslandRead.receipts ? {'limit': '50'} : null,
        );

  static const lookTopics = {
    '我的',
    '玩的',
    '店',
    '地图',
    '镇规',
    '怎么做',
    '价',
    '镇民',
    '统计',
    '地',
    '楼',
    '铺位',
    '订单',
    '缺的',
    '我的店',
    '田',
    '样子',
  };
  Future<Map<String, dynamic>> look(
    String token,
    String topic, {
    String verb = '',
    String near = '',
    int page = 1,
  }) {
    if (!lookTopics.contains(topic) || page < 1 || page > 30) {
      throw const IslandError('不支持这项岛上查询。');
    }
    return _send(
      token,
      'isle/look',
      body: {
        'read': {
          'topic': topic,
          if (near.isNotEmpty && const {'店', '地图', '地'}.contains(topic))
            'near': islandText(near, 60),
          if (verb.isNotEmpty && topic == '怎么做') 'verb': islandText(verb, 60),
          if (page > 1) 'page': page,
        },
      },
    );
  }

  Future<Map<String, dynamic>> turnLook(
    String token,
    String turn,
    String topic, {
    String verb = '',
  }) {
    if (!lookTopics.contains(topic) ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(turn))
      throw const IslandError('无效回合查询。');
    return _send(
      token,
      'isle/read',
      body: {
        'turn': turn,
        'read': {
          'topic': topic,
          if (topic == '怎么做' && verb.isNotEmpty) 'verb': islandText(verb, 60),
        },
      },
    );
  }

  Future<Map<String, dynamic>> rules(String token, String have) =>
      _send(token, 'isle/static', query: {if (have.isNotEmpty) 'v': have});
  Future<Map<String, dynamic>> events(String token, String after) => _send(
    token,
    'events',
    query: {'limit': '50', if (after.isNotEmpty) 'after': after},
  );
  Future<Map<String, dynamic>> turns(String token) => _send(
    token,
    'turns',
    query: {'wait': '25', 'kinds': 'activity,jingyu:10'},
    timeout: const Duration(seconds: 35),
  );
  Future<double?> spriteHeight(String token, String fish) async {
    final own = await _send(token, 'look');
    if (own['_staleRead'] == true ||
        own['kind'] != 'fish' ||
        (own['id'] != fish && own['id'] != 'f:$fish'))
      return null;
    final value = double.tryParse('${own['tall']}');
    return value != null && value.isFinite && value > 0 ? value : null;
  }

  Future<Map<String, dynamic>> makeMapSprites(
    String token,
    String ref,
    double height,
  ) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,40}$').hasMatch(ref)) {
      throw const IslandError('立绘单号无效。');
    }
    return _send(
      token,
      'isle/act',
      body: {
        'ref': ref,
        'world': {'do': 'sprite_set', 'tall': height},
      },
    );
  }

  Future<Map<String, dynamic>> answer(
    String token,
    String id,
    Object answer,
    Duration timeout,
  ) {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(id))
      throw const IslandError('无效回合号。');
    return _send(
      token,
      'turns/$id',
      body: {'answer': answer},
      timeout: timeout,
    );
  }

  Future<Map<String, dynamic>> _send(
    String token,
    String path, {
    Map<String, String>? query,
    Map<String, Object?>? body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final fallback = _fallbackUntil?.isAfter(clock()) ?? false;
    final uri = Uri.https(
      fallback ? 'fishbowltown.com' : 'api.fishbowltown.com',
      '/town/api/outside/$path',
      query,
    );
    final client = open();
    bool reached = false;
    try {
      Future<Map<String, dynamic>> fetch() async {
        final req = http.Request(body == null ? 'GET' : 'POST', uri)
          ..followRedirects = false;
        if (body != null) {
          req.headers['Content-Type'] = 'application/json; charset=utf-8';
          req.bodyBytes = utf8.encode(jsonEncode(body));
        }
        req.headers.addAll({
          'Authorization': 'Bearer $token',
          'Accept': 'application/json',
          'User-Agent': 'AI-Companion-Fishbowl/1',
        });
        final response = await client.send(req);
        reached = true;
        if (!fallback) _misses = 0;
        switch (response.statusCode) {
          case 401:
          case 403:
            throw const IslandError('接入码无效或已失去权限，请核对绑定。');
          case 409:
            if (path.startsWith('turns/')) return {'closed': true};
            throw const IslandError('岛服状态已变化。');
          case 404:
            throw const IslandError('岛服暂未提供这项记录。');
          case 429:
          case 503:
            throw IslandError(
              '岛服忙，请稍后再试。',
              retryAfter: Duration(
                seconds:
                    int.tryParse(
                      response.headers['retry-after'] ?? '',
                    )?.clamp(1, 86400).toInt() ??
                    (response.statusCode == 429 ? 60 : 3),
              ),
            );
        }
        if (response.statusCode != 200) {
          throw IslandError('岛服暂未返回数据（HTTP ${response.statusCode}）。');
        }
        final bytes = <int>[];
        await for (final chunk in response.stream) {
          if (bytes.length + chunk.length > 512 * 1024) {
            throw const IslandError('岛服返回的记录过大。');
          }
          bytes.addAll(chunk);
        }
        final data = jsonDecode(utf8.decode(bytes));
        if (data is Map && data['code'] == 'rate_limited')
          throw IslandError(
            '岛服请求较多，请稍后刷新。',
            retryAfter: Duration(
              seconds:
                  int.tryParse(
                    '${data['retry_after']}',
                  )?.clamp(1, 86400).toInt() ??
                  60,
            ),
          );
        if (data is! Map<String, dynamic> ||
            (data['ok'] == false && path != 'isle/act')) {
          throw const IslandError('岛服未确认此次读取。');
        }
        return {
          ...data,
          '_staleRead': response.headers.entries.any(
            (h) =>
                h.key.toLowerCase() == 'x-town-stale' && h.value.trim() == '1',
          ),
        };
      }

      return await fetch().timeout(timeout);
    } on IslandError {
      rethrow;
    } on FormatException {
      throw const IslandError('岛服返回了无法读取的数据。');
    } on Exception catch (e) {
      if (!reached &&
          !fallback &&
          (e is TimeoutException ||
              e is IOException ||
              e is http.ClientException)) {
        if (++_misses >= 2) {
          _misses = 0;
          _fallbackUntil = clock().add(const Duration(minutes: 10));
        }
      }
      throw const IslandError('暂时连不上鱼缸岛，请检查网络后刷新。');
    } finally {
      client.close();
    }
  }
}

String islandText(Object? value, [int limit = 160]) {
  if (value is! String && value is! num) return '';
  final text = '$value'
      .replaceAll(RegExp(r'(?:fbo_|isk_|sk-)[A-Za-z0-9_-]+'), '＊＊＊')
      .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ')
      .trim();
  return String.fromCharCodes(text.runes.take(limit));
}

String islandAmount(Object? value) {
  final s = '$value';
  return RegExp(r'^\d{1,12}(?:\.\d{1,6})?$').hasMatch(s) ? s : '';
}

int? islandMicros(Object? amount) {
  final value = islandAmount(amount);
  if (value.isEmpty) return null;
  final parts = value.split('.');
  return int.parse(parts.first) * 1000000 +
      (parts.length > 1 ? int.parse(parts.last.padRight(6, '0')) : 0);
}

int? islandBudgetCents(String input) {
  final v = input.trim();
  if (!RegExp(r'^\d{1,7}(?:\.\d{1,2})?$').hasMatch(v)) return null;
  final p = v.split('.');
  return int.parse(p.first) * 100 +
      (p.length == 1 ? 0 : int.parse(p.last.padRight(2, '0')));
}

String islandYuan(int cents) =>
    '${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')}';

DateTime islandActivityDay(DateTime instant) {
  final shifted = instant.toUtc().add(const Duration(hours: 2));
  return DateTime.utc(shifted.year, shifted.month, shifted.day);
}

String islandWeek(DateTime instant) {
  final t = instant.toUtc().add(const Duration(hours: 8));
  final mon = DateTime.utc(
    t.year,
    t.month,
    t.day,
  ).subtract(Duration(days: t.weekday - 1));
  return mon.toIso8601String().substring(0, 10);
}

int? islandEpoch(Object? value) {
  final n = num.tryParse('$value');
  if (n == null || !n.isFinite || n <= 0 || n > 4102444800) return null;
  return (n * 1000).round();
}

Map<String, dynamic> islandStatus(Map<String, dynamic> raw) {
  final id = raw['fish_id'];
  if (id is! String || !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(id)) {
    throw const IslandError('岛服未返回可核验的鱼号。');
  }
  final card = raw['card'];
  return {
    'id': id,
    'name': islandText(
      raw['town_name'] ?? (card is Map ? card['name'] : null),
      60,
    ),
    'state': islandText(raw['outside_state'], 40),
    'now': islandText(raw['now_line']),
    'nowAt': islandEpoch(raw['now_at']),
    'piggy': islandAmount(raw['piggy_yuan']),
    'stale':
        raw['_staleRead'] == true ||
        raw['piggy_stale'] == true ||
        raw['piggy_known'] == false,
    'spent': islandAmount(raw['today_town_spend_yuan']),
  };
}

Map<String, Object?>? islandReceipt(Object? raw, String fish) {
  if (raw is! Map || (raw['fish_id'] != null && raw['fish_id'] != fish))
    return null;
  final id = raw['receipt_id'];
  final at = islandEpoch(raw['ts']);
  if ((id is! String && id is! int) ||
      '$id'.isEmpty ||
      '$id'.length > 128 ||
      at == null)
    return null;
  final state = islandText(raw['state'], 40).toLowerCase();
  final code = islandText(raw['code'], 64).toLowerCase();
  final action = islandText(raw['action'], 60);
  final ghost = action.startsWith('ghost:');
  final label = switch (state) {
    _ when ghost => '平台代写',
    _ when raw['ok'] == false => '没办成',
    'refused' || 'not_home' || 'declined' => '没办成',
    'cancelled' || 'canceled' => '已取消',
    'queued' || 'waiting' || 'pending' => '已受理',
    'started' || 'seated' || 'knocking' || 'entered' => '进行中',
    'done' when raw['ok'] == true => '已完成',
    _ when code == 'queued' => '已受理',
    _ => '待核对',
  };
  return {
    'rid': '$id',
    'at': at,
    'label': label,
    'action': action,
    'detail': islandText(
      ghost ? raw['fee_line'] ?? raw['reason'] : raw['reason'],
      320,
    ),
    'spent': islandAmount(raw['spent_yuan']),
  };
}
