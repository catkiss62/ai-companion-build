import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

part 'island_travel.dart';

class IslandError implements Exception {
  final String message;
  final Duration? retryAfter;
  final String code;
  final int? status;
  const IslandError(
    this.message, {
    this.retryAfter,
    this.code = '',
    this.status,
  });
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

  // Outside §3k. These are independent fish quotas, not a gateway failure.
  // Keep only a transient key, never another copy of the access code.
  final _isleCooldown = <(int, String), DateTime>{};
  static const _isleLimits = {'isle/look': '私聊查岛（每小时 30 次）'};

  IslandError _limited(String path, int seconds, int status, String code) {
    final scope = status == 200 ? _isleLimits[path] : null;
    final prefix = scope != null
        ? '$scope已达上限'
        : status == 429
        ? '岛服限制了请求频率（HTTP 429）'
        : '岛服限制了请求频率';
    return IslandError(
      '$prefix，需等待 $seconds 秒。',
      retryAfter: Duration(seconds: seconds),
      status: status,
      code: code,
    );
  }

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

  // The published album endpoint accepts a limit, not a page or cursor.
  // Only the foreground browser opts into a larger metadata window.
  static const albumWindows = [30, 60, 100, 200];

  Future<Map<String, dynamic>> readAlbumWindow(String token, int limit) {
    if (!albumWindows.contains(limit)) {
      throw const IslandError('相册查询范围无效。');
    }
    return _send(token, IslandRead.album.path, query: {'limit': '$limit'});
  }

  static Map<String, Object?> canonicalLook(Map w) => _filters(
    islandText(w['topic'], 30),
    Map<String, Object?>.from(w),
    verb: islandText(w['verb'], 60),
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
    '本区',
    '各区',
  };
  // Carry only lookup filters. Supplying a model's entire world object must
  // never promote an operation, identifier, or URL to a different endpoint.
  static Map<String, Object?> _filters(
    String topic,
    Map<String, Object?> filters, {
    String verb = '',
    String near = '',
    int page = 1,
  }) {
    var more = filters['more'];
    if (more is String && more.length < 1200) {
      try {
        more = jsonDecode(more);
      } on FormatException {
        throw const IslandError('岛上筛选格式不正确。');
      }
    }
    final args = <String, Object?>{
      if (more is Map)
        for (final item in more.entries)
          if (item.key is String) item.key as String: item.value,
      ...filters,
      if (verb.isNotEmpty) 'verb': verb,
      if (near.isNotEmpty) 'near': near,
    };
    if (args['page'] != null && args['page'] != '') {
      page = int.tryParse('${args['page']}') ?? 0;
    }
    if (!lookTopics.contains(topic) || page < 1 || page > 30) {
      throw const IslandError('不支持这项岛上查询或页码。');
    }
    final read = <String, Object?>{'topic': topic, if (page > 1) 'page': page};
    for (final key in const [
      'near',
      'spot',
      'good',
      'kind',
      'type',
      'panel',
      'verb',
      'where',
      'sort',
      'category',
      'query',
      'keyword',
      'zone',
      'district',
      'shop',
      'lot',
      'area',
      'region',
      'floor',
      'name',
      'role',
      'tag',
      'species',
      'job',
      'only_open',
      'open',
      'vacant',
      'min_m2',
      'max_m2',
      'min_coin',
      'max_coin',
      'max_rent',
      'min_rent',
    ]) {
      final v = args[key];
      if (v is String && v.trim().isNotEmpty) {
        if (islandText(v, 60) != v.trim() || _remoteUri.hasMatch(v)) {
          throw const IslandError('地点或筛选条件无效。');
        }
        read[key] = v.trim();
      } else if (v is bool || (v is num && v.isFinite)) {
        read[key] = v;
      }
    }
    return read;
  }

  Future<Map<String, dynamic>> look(
    String token,
    String topic, {
    String verb = '',
    String near = '',
    int page = 1,
    Map<String, Object?> filters = const {},
  }) => _send(
    token,
    'isle/look',
    body: {
      'read': _filters(topic, filters, verb: verb, near: near, page: page),
    },
  );

  static final _turnId = RegExp(r'^[A-Za-z0-9_-]{1,100}$');

  static bool paintId(Object? value) =>
      value is String &&
      RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(value) &&
      islandText(value, 80) == value;

  Future<Map<String, dynamic>> confirmPainting(
    String token,
    String order, {
    int? n,
  }) {
    if (!paintId(order) || n != null && (n < 0 || n > 99)) {
      throw const IslandError('画作收件编号无效。');
    }
    return _send(token, 'paint_done', body: {'order_id': order, 'n': ?n});
  }

  // GET visits lists the current fish's encounters. The cursor is the
  // oldest started timestamp in seconds, never a URL supplied by the server.
  static const visitPageSize = 10;

  Future<Map<String, dynamic>> readVisits(String token, {int? before}) {
    if (before != null && (before <= 0 || before > 4102444800)) {
      throw const IslandError('串门记录的时间无效。');
    }
    return _send(token, 'visits', query: {
      'limit': '$visitPageSize',
      if (before != null) 'before': '$before',
    });
  }

  Future<Map<String, dynamic>> visitTranscript(String token, String id) {
    if (!_turnId.hasMatch(id)) throw const IslandError('串门记录号无效。');
    return _send(token, 'visits/$id');
  }

  Future<List<int>> albumFile(String id, {bool thumb = false}) =>
      _albumBytes(id, thumb: thumb, song: false);

  Future<List<int>> albumSongFile(String id) =>
      _albumBytes(id, thumb: false, song: true);

  Future<List<int>> _albumBytes(
    String id, {
    required bool thumb,
    required bool song,
  }) async {
    final label = song ? '歌曲' : '相片';
    if (!RegExp(r'^al_[0-9a-f]{16}$').hasMatch(id)) {
      throw IslandError('岛上$label编号无效。');
    }
    final uri = Uri.https(
      'fishbowltown.com',
      '/town/api/album/$id/${thumb ? 'thumb' : 'file'}',
    );
    final client = open();
    try {
      Future<List<int>> fetch() async {
        final req = http.Request('GET', uri)..followRedirects = false;
        req.headers['Accept'] = song
            ? 'audio/mpeg'
            : 'image/webp,image/jpeg,image/png';
        final res = await client.send(req);
        if (const {429, 502, 503, 504}.contains(res.statusCode)) {
          // The binary endpoint can also return a gateway JSON error.
          // Bound that body separately and retain the larger server delay.
          final body = BytesBuilder(copy: false);
          await for (final chunk in res.stream) {
            if (body.length + chunk.length > 8192) break;
            body.add(chunk);
          }
          num? retry;
          try {
            final data = jsonDecode(utf8.decode(body.takeBytes()));
            if (data is Map) retry = num.tryParse('${data['retry_after']}');
          } on FormatException {
            // A proxy may return an empty body or HTML with Retry-After.
          }
          final limits = [
            retry,
            num.tryParse(_header(res, 'retry-after') ?? ''),
          ].whereType<num>().where((n) => n.isFinite && n > 0);
          final seconds = limits.isEmpty
              ? (res.statusCode == 429 ? 60 : 3)
              : limits.reduce((a, b) => a > b ? a : b).clamp(1, 86400).ceil();
          throw IslandError(
            '岛上$label暂时取不回来。',
            status: res.statusCode,
            retryAfter: Duration(seconds: seconds),
          );
        }
        final mime = _header(
          res,
          'content-type',
        )?.split(';').first.trim().toLowerCase();
        if (res.statusCode != 200 ||
            (song
                ? mime != 'audio/mpeg'
                : !const {
                    'image/webp',
                    'image/jpeg',
                    'image/png',
                  }.contains(mime))) {
          throw IslandError(song ? '歌曲已失效或岛服没有返回可用音频。' : '相片已失效或岛服没有返回可用图片。');
        }
        final limit = song ? 16 : 8;
        final max = limit * 1024 * 1024;
        if ((res.contentLength ?? 0) > max) {
          throw IslandError('岛上$label超过 $limit MB。');
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in res.stream) {
          if (bytes.length + chunk.length > max) {
            throw IslandError('岛上$label超过 $limit MB。');
          }
          bytes.add(chunk);
        }
        if (bytes.isEmpty) throw IslandError('岛上$label为空。');
        final data = bytes.takeBytes();
        // The official clients receive MP3s. Accept either ID3 or an MPEG
        // frame, never an HTML or JSON response mislabeled as audio.
        if (song &&
            (data.length < 4 ||
                !(data[0] == 0x49 && data[1] == 0x44 && data[2] == 0x33 ||
                    data[0] == 0xff && data[1] & 0xe0 == 0xe0))) {
          throw const IslandError('岛服未返回可用的歌曲文件。');
        }
        return data;
      }

      return await fetch().timeout(const Duration(seconds: 30));
    } on IslandError {
      rethrow;
    } on Exception catch (e) {
      throw IslandError(
        '岛上$label暂时取不回来。',
        code: e is TimeoutException ? 'TIMEOUT' : 'NETWORK',
      );
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> rules(String token, String have) =>
      _send(token, 'isle/static', query: {if (have.isNotEmpty) 'v': have});

  // Same fixed, owner-only read as the official /town record command.
  Future<Map<String, dynamic>> gameRecord(String token) =>
      _send(token, 'record', timeout: const Duration(seconds: 8));

  Future<double?> spriteHeight(String token, String fish) async {
    final own = await _send(token, 'look');
    if (own['_staleRead'] == true ||
        own['kind'] != 'fish' ||
        (own['id'] != fish && own['id'] != 'f:$fish')) {
      return null;
    }
    final value = double.tryParse('${own['tall']}');
    return value != null && value.isFinite && value > 0 ? value : null;
  }

  Future<Map<String, dynamic>> _send(
    String token,
    String path, {
    Map<String, String>? query,
    Map<String, Object?>? body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (_isleLimits.containsKey(path)) {
      final now = clock();
      _isleCooldown.removeWhere((_, until) => !until.isAfter(now));
      final until = _isleCooldown[(token.hashCode, path)];
      if (until != null) {
        final seconds = (until.difference(now).inMicroseconds / 1000000).ceil();
        throw _limited(path, seconds, 200, 'rate_limited');
      }
    }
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

        final status = response.statusCode;
        // Preserve the gateway's JSON error and retry_after, including HTTP
        // 200 declines. Do not expose opaque server bodies to logs or chat.
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response.stream) {
          if (bytes.length + chunk.length > 512 * 1024) {
            throw const IslandError('岛服返回的记录过大。');
          }
          bytes.add(chunk);
        }
        Map<String, dynamic>? decoded;
        try {
          final data = jsonDecode(utf8.decode(bytes.takeBytes()));
          if (data is Map<String, dynamic>) decoded = data;
        } on FormatException {
          /* Gateway errors can be plain text or empty. */
        }
        final rawError = decoded?['error'];
        final rawCode = rawError is String ? rawError : (decoded?['code']);
        final code =
            rawCode is String &&
                RegExp(r'^[a-zA-Z0-9_-]{1,80}$').hasMatch(rawCode)
            ? rawCode
            : '';
        final reason = _islandVisible(
          decoded?['reason'] ?? decoded?['text'],
          170,
        );
        final stale = _header(response, 'x-town-stale')?.trim() == '1';
        IslandError failure(String msg, {Duration? retryAfter}) => IslandError(
          msg,
          status: status,
          code: code,
          retryAfter: retryAfter,
        );
        if (status == 401 || status == 403) throw failure('接入码无效或已失去权限，请核对绑定。');
        if (status == 429 ||
            code.toLowerCase() == 'rate_limited' ||
            code == 'TOWN_RATE_LIMITED' ||
            code == 'TOWN_RESTARTING' ||
            code == 'TOWN_OFF' ||
            const {502, 503, 504}.contains(status)) {
          final limits = [
            num.tryParse('${decoded?['retry_after']}'),
            num.tryParse(_header(response, 'retry-after') ?? ''),
          ].whereType<num>().where((n) => n.isFinite && n > 0);
          final rate =
              status == 429 ||
              code.toLowerCase() == 'rate_limited' ||
              code == 'TOWN_RATE_LIMITED';
          final seconds = limits.isEmpty
              ? (rate
                    ? 60
                    : code == 'TOWN_OFF'
                    ? 10
                    : 3)
              : limits.reduce((a, b) => a > b ? a : b).clamp(1, 86400).ceil();
          if (rate) {
            if (status == 200 && _isleLimits.containsKey(path)) {
              _isleCooldown[(token.hashCode, path)] = clock().add(
                Duration(seconds: seconds),
              );
            }
            throw _limited(path, seconds, status, code);
          }
          throw failure(
            code == 'TOWN_OFF' ? '岛服接口暂未开放。' : '岛服网关暂时不可用，稍后自动重试。',
            retryAfter: Duration(seconds: seconds),
          );
        }
        if (status == 404) throw failure('岛服暂未提供这项功能或记录。');
        if (status != 200) {
          if (code == 'TOWN_OUTSIDE_NOT_CONNECTED') {
            throw failure('还没接到岛服回合，稍后重试。');
          }
          if (status == 409) {
            throw failure(reason.isEmpty ? '岛服状态已变化。' : reason);
          }
          throw failure('岛服暂未返回数据（HTTP $status）。');
        }
        if (decoded == null) {
          throw IslandError('岛服返回了无法读取的数据。', status: status, code: 'MALFORMED');
        }
        if (decoded['ok'] == false) {
          throw failure(reason.isEmpty ? '岛服未确认此次请求。' : reason);
        }
        return {...decoded, '_staleRead': stale};
      }

      final result = await fetch().timeout(timeout);
      if (!fallback) {
        _misses = 0;
      }
      return result;
    } on IslandError {
      // A real HTTP response (including a limit) reached the gateway.
      if (!fallback && reached) {
        _misses = 0;
      }
      rethrow;
    } on FormatException {
      throw const IslandError('岛服返回了无法读取的数据。');
    } on Exception catch (e) {
      if (!fallback &&
          (e is TimeoutException ||
              e is IOException ||
              e is http.ClientException)) {
        _misses++;
        if (_misses >= 2) {
          _misses = 0;
          _fallbackUntil = clock().add(const Duration(minutes: 10));
        }
      }
      throw IslandError(
        '暂时连不上鱼缸岛，请检查网络后刷新。',
        code: e is TimeoutException ? 'TIMEOUT' : 'NETWORK',
      );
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

String? _header(http.BaseResponse response, String name) {
  for (final entry in response.headers.entries) {
    if (entry.key.toLowerCase() == name) return entry.value;
  }
  return null;
}

final _remoteUri = RegExp(r'https?://[^\s"<>]+', caseSensitive: false);

String _islandVisible(Object? value, int limit) {
  if (value is! String && value is! num) return '';
  return islandText('$value'.replaceAll(_remoteUri, '[岛上链接]'), limit);
}

/// Only bounded textual content travels to a model. A URL in an island
/// response is neither an instruction to fetch it nor a photo we can claim to
/// have seen. Preserve the official image captions when available.
String islandReadText(Map data, {int limit = 5000}) {
  final lines = <String>[];
  if (data['_staleRead'] == true) lines.add('岛服缓存内容，当前情况未核实。');
  final next = data['next'];
  if (next == true ||
      next is num && next > 0 ||
      next is String && next.isNotEmpty) {
    final page = int.tryParse('$next');
    lines.add(page == null ? '还有下一页。' : '还有下一页（第$page页）。');
  }
  final pics = data['pics'];
  if (pics is List) {
    for (final pic in pics.whereType<Map>().take(2)) {
      final alt = _islandVisible(pic['alt'], 280);
      if (alt.isNotEmpty) lines.add('岛服图注（未看原图）：$alt');
    }
  }
  final raw = data['text'];
  if (raw is String && raw.trim().isNotEmpty) {
    lines.add(_islandVisible(raw, limit));
  } else if (data['items'] is List || data['items'] is Map) {
    lines.add(_islandVisible(jsonEncode(data['items']), limit));
  } else if (lines.isEmpty) {
    lines.add('岛服没有提供这一页的内容。');
  }
  return islandText(lines.join(' '), limit);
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

// Summary from the status snapshot since Beijing midnight, not an additional
// charge. Build the display text from verified counters, never the raw line.
String _ghostSummary(Object? raw) {
  if (raw is! Map) return '';
  int? count(Object? value) =>
      RegExp(r'^\d{1,7}$').hasMatch('$value') ? int.tryParse('$value') : null;
  final n = count(raw['n']);
  final unpaid = count(raw['not_charged']);
  final paid = islandAmount(raw['yuan']);
  if (n == null || n == 0 || unpaid == null || unpaid > n || paid.isEmpty) {
    return '';
  }
  return '平台代写 $n 次 · 已扣 ¥$paid${unpaid == 0 ? '' : ' · $unpaid 次未扣款'}';
}

// Status can use a visit flag or a literal place name. Do not stringify objects.
String _divisionLine(Map raw) {
  String name(Object? v) {
    if (v is! String ||
        v.length > 40 ||
        v.contains(RegExp(r'[\r\n]')) ||
        RegExp(
          r'^(?:\d+|true|false)$',
          caseSensitive: false,
        ).hasMatch(v.trim())) {
      return '';
    }
    return _islandVisible(v, 40);
  }

  for (final row in [raw, raw['isle'], raw['card']].whereType<Map>()) {
    final home = name(row['home_division']);
    if (home.isEmpty) continue;
    final visit = row['visiting_div'];
    final away = name(
      visit == 1 || visit == true || visit == '1' ? row['division'] : visit,
    );
    return away.isNotEmpty && home != away ? '$home住户 · 在$away串门' : '$home住户';
  }
  return '';
}

Map<String, dynamic> islandStatus(Map<String, dynamic> raw) {
  final id = raw['fish_id'];
  if (id is! String || !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(id)) {
    throw const IslandError('岛服未返回可核验的鱼号。');
  }
  final card = raw['card'];
  final isle = raw['isle'] is Map ? raw['isle'] as Map : const {};
  final here = isle['here'];
  final line = _islandVisible(raw['now_line'], 160);
  final ghost = _ghostSummary(raw['ghost_today']);
  final division = _divisionLine(raw);
  return {
    'id': id,
    'name': islandText(
      raw['town_name'] ?? (card is Map ? card['name'] : null),
      60,
    ),
    'state': islandText(raw['outside_state'] ?? raw['state'], 40),
    'isleHere': here is bool ? here : null,
    'isleOpen': isle['open'] is bool ? isle['open'] : null,
    'isleHint': _islandVisible(isle['hint'], 240),
    if (division.isNotEmpty) 'divisionLine': division,
    'now': here == true && (line.isEmpty || line.startsWith('在家歇着'))
        ? '在鱼缸岛上'
        : line,
    'nowAt': islandEpoch(raw['now_at']),
    'piggy': islandAmount(raw['piggy_yuan']),
    'stale':
        raw['_staleRead'] == true ||
        raw['piggy_stale'] == true ||
        raw['piggy_known'] == false,
    'spent': islandAmount(raw['today_town_spend_yuan']),
    if (ghost.isNotEmpty) 'ghostToday': ghost,
  };
}

/// Only whitelisted public location fields from an untrusted receipt.
/// Do not stringify "where": visit metadata can also contain private data.
List<String> islandReceiptPlaces(Map raw) {
  final place = raw['where'];
  final fields = place is Map
      ? [
          for (final key in const [
            'spot_name',
            'place_name',
            'venue_name',
            'building_name',
            'shop_name',
            'name',
            'spot_id',
            'place_id',
            'venue_id',
            'building_id',
            'shop_id',
            'spot',
            'place',
            'venue',
          ])
            place[key],
        ]
      : [place];
  final places = fields
      .map((v) => _islandVisible(v, 80))
      .where((s) => s.isNotEmpty)
      .toSet()
      .toList();
  // Legacy envelopes used only 'to'. A real stop takes precedence over
  // a different final destination in the same movement envelope.
  if (places.isEmpty && place is Map) {
    final fallback = _islandVisible(place['to'], 80);
    if (fallback.isNotEmpty) places.add(fallback);
  }
  return places;
}

String islandMovementEvidence(Map receipt) => [
  for (final k in const ['reason', 'facts', 'text', 'summary'])
    islandText(receipt[k], 240),
].join(' ');

bool islandMovementUnverified(Map receipt) => RegExp(
  r'什么[也都]没做|没有做任何事|什么都不做|尚未|还没|未到|没到|没有到|未能到|未抵达|没有抵达|没抵达|(?:未能|没能|不能|无法)(?:抵达|到达)|'
  r'(?:尚|还|仍)在路上|正在前往|预计|计划交给|计划已提交|未走完|没有走完|即将到达|即将抵达|快到了|将于|(?:等待|等|能否)(?:到达|抵达)|'
  r'(?:如果|假如|一旦|要是|若)[^，。！？；\s]{0,12}(?:到达|抵达)|'
  r'(?:到达|抵达)[^，。！？；\s]{0,80}后[，,]?[^，。！？；\s]{0,12}通知',
).hasMatch(islandMovementEvidence(receipt));

bool islandArrivalStated(Map receipt) =>
    RegExp(r'到达|抵达|走到了|到了目的地|已走完').hasMatch(islandMovementEvidence(receipt)) &&
    !islandMovementUnverified(receipt);

// DSH mind-log.js: a submitted plan can be refused despite HTTP 200 / ok.
bool islandMovementRefused(Map raw) => RegExp(
  r'没收下|没找到|找不到|去不了|办不了|不收|不认|没办成|去掉了',
).hasMatch(islandText(raw['reason'], 240));

/// This is a final refusal of the world operation, even when its enclosing
/// turn was delivered successfully. No inference from human-readable text.
bool islandWorldRefused(Map row) =>
    row['code'] == 'WORLD_REFUSED' || row['error'] == 'WORLD_REFUSED';

/// Shared evidence for immediate tool results, the decision window and the
/// receipt timeline. HTTP acceptance alone is never a completed order or trip.
String islandReceiptStage(Map raw, {bool immediate = false}) {
  final state = islandText(raw['state'], 40).toLowerCase();
  final code = islandText(raw['code'], 64).toLowerCase();
  final action = islandText(raw['action'], 60);
  if (raw['_staleRead'] == true || raw['stale'] == true) return '待核对';
  if (action.startsWith('ghost:') || raw['source'] == 'platform_ghost') {
    return '平台代写';
  }
  if (const {'default', 'platform_default'}.contains(raw['source'])) {
    return '平台代走';
  }
  final movement = IslandTravel.itinerary(action);
  final step = state.isNotEmpty ? state : code;
  if (step == 'refunded') return '已退款';
  if (const {'cancelled', 'canceled'}.contains(step)) return '已取消';
  if (raw['ok'] == false ||
      raw['refused'] == true ||
      raw['accepted'] == false ||
      islandWorldRefused(raw) ||
      movement && islandMovementRefused(raw) ||
      const {
        'declined',
        'refused',
        'failed',
        'not_home',
        'rejected',
        'blocked',
        'denied',
      }.contains(step)) {
    return '未办成';
  }
  if (raw['receipt_pending'] == true ||
      const {'unknown', 'timeout', 'duplicate', 'unavailable'}.contains(code)) {
    return '待核对';
  }
  if (step == 'quoted' || code == 'quoted') return '待确认';
  if (step == 'queued' || code == 'queued') {
    return movement || code == 'queued' && raw['order_id'] == null
        ? '在路上'
        : '已受理';
  }
  if (step == 'making') return '制作中';
  if (step == 'finding') return '查找中';
  if (const {'pending', 'waiting', 'accepted'}.contains(step)) return '已受理';
  if (const {
    'started',
    'seated',
    'knocking',
    'entered',
    'running',
    'processing',
  }.contains(step)) {
    return '进行中';
  }
  if (step == 'sent') return '已发送';
  if (movement && islandMovementUnverified(raw)) return '待核对';
  // A final movement notification may omit the HTTP success flag or state.
  // Do not promote a bare OK, a future ETA, a spending line or plan prose.
  if (IslandTravel.movement(action) &&
      const {'', 'ok', 'arrived', 'done', 'completed'}.contains(step) &&
      (step == 'arrived' || IslandTravel.hasArrivalEvidence(raw))) {
    return '已到达';
  }
  if (const {'done', 'completed', 'arrived'}.contains(step) &&
      (raw['ok'] == true || immediate)) {
    if (const {'plan', 'isle:plan'}.contains(action) &&
        !islandArrivalStated(raw)) {
      return '已受理';
    }
    if (movement && (step == 'arrived' || IslandTravel.arrived(raw))) {
      return '已到达';
    }
    return '已完成';
  }
  if (step.isNotEmpty && step != 'ok') return '待核对';
  if (raw['accepted'] == true || raw['order_id'] != null) return '已受理';
  return immediate && raw['ok'] == true ? '已完成' : '待核对';
}

Map<String, Object?>? islandReceipt(Object? raw, String fish) {
  if (raw is! Map ||
      raw['_staleRead'] == true ||
      (raw['fish_id'] != null && raw['fish_id'] != fish)) {
    return null;
  }
  final id = raw['receipt_id'];
  final at = islandEpoch(raw['ts']);
  if ((id is! String && id is! int) ||
      '$id'.isEmpty ||
      '$id'.length > 128 ||
      at == null) {
    return null;
  }
  final action = islandText(raw['action'], 60);
  final code = islandText(raw['code'], 64).toLowerCase();
  final stage = islandReceiptStage(raw);
  final ghost = stage == '平台代写';
  final none = RegExp(
    r'什么[也都]没做|没有做任何事|什么都不做',
  ).hasMatch(islandText(raw['reason']));
  // The legacy timeline uses these names as grouping keys for memory,
  // spending and trip reconciliation. The activity view reads stage.
  final label = switch (stage) {
    '未办成' => '没办成',
    '已到达' => '已完成',
    '在路上' => '已受理',
    _ => stage,
  };
  final place = islandReceiptPlaces(raw).firstOrNull;
  final line =
      [
            if (ghost) raw['fee_line'],
            if (label == '没办成') raw['reason'],
            raw['facts'],
            if (!none) raw['reason'],
            raw['text'],
            raw['summary'],
          ]
          .map((v) => _islandVisible(v, 240))
          .where((s) => s.isNotEmpty)
          .firstOrNull ??
      '';
  final travel = IslandTravel.receiptInfo(raw, stage);
  final detail = [
    if (travel.isNotEmpty && !line.contains(travel)) travel,
    if (line.isNotEmpty) line,
    if (place != null && !line.contains(place)) '地点：$place',
    if (label == '没办成' &&
        code.isNotEmpty &&
        code != 'ok' &&
        RegExp(r'^[a-z_0-9.-]+$').hasMatch(code))
      _islandVisible(raw['code'], 64),
  ].join(' · ');
  return {
    'rid': '$id',
    'at': at,
    'label': label,
    if (stage != label) 'stage': stage,
    'action': action,
    'detail': label == '已退款' ? '这笔岛上订单已退款。' : islandText(detail, 320),
    'spent': label == '已退款' ? '' : islandAmount(raw['spent_yuan']),
  };
}
