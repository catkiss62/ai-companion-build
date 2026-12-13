import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

class IslandError implements Exception {
  final String message;
  final Duration? retryAfter;
  final String code;
  final int? status;
  final bool turnRefused;
  const IslandError(
    this.message, {
    this.retryAfter,
    this.code = '',
    this.status,
    this.turnRefused = false,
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
  // Status/event reads can succeed between two failed long polls.
  int _pollMisses = 0;
  DateTime? _fallbackUntil;

  // Outside §3k. These are independent fish quotas, not a gateway failure.
  // Keep only a transient key, never another copy of the access code.
  final _isleCooldown = <(int, String), DateTime>{};
  static const _isleLimits = {
    'isle/look': '私聊查岛（每小时 30 次）',
    'isle/act': '即时行动（每 10 分钟 30 次）',
    'isle/read': '回合内查岛（每小时 20 次）',
  };

  IslandError _limited(
    String path,
    int seconds,
    int status,
    String code, {
    bool turnRefused = false,
  }) {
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
      turnRefused: turnRefused,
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

  // Optional identity hints must never consume a live turn's time budget
  // or affect the poller's failover counters.
  Future<Map<String, dynamic>> residentDirectory(String token) {
    final optional = IslandClient(open: open, clock: clock)
      .._fallbackUntil = _fallbackUntil;
    return optional._send(
      token,
      'look/residents',
      timeout: const Duration(seconds: 3),
    );
  }

  static Map<String, Object?> canonicalLook(Map w) => _filters(
    islandText(w['topic'], 30), Map<String, Object?>.from(w),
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

  Future<Map<String, dynamic>> turnLook(
    String token,
    String turn,
    String topic, {
    String verb = '',
    Map<String, Object?> filters = const {},
  }) {
    if (!_turnId.hasMatch(turn)) throw const IslandError('无效回合查询。');
    return _send(
      token,
      'isle/read',
      body: {
        'turn': turn,
        'read': {'do': 'look', ..._filters(topic, filters, verb: verb)},
      },
    );
  }

  static final _turnId = RegExp(r'^[A-Za-z0-9_-]{1,100}$');
  static final _orderRef = RegExp(r'^[A-Za-z0-9_-]{1,40}$');

  Future<Map<String, dynamic>> requestAgency(String token) => _send(
    token,
    'agency',
    body: const {},
    timeout: const Duration(seconds: 10),
  );

  Future<Map<String, dynamic>> walk(
    String token,
    String destination,
    String ref,
  ) {
    final to = destination.trim();
    if (!_orderRef.hasMatch(ref) ||
        to.isEmpty ||
        islandText(to, 80) != to ||
        _remoteUri.hasMatch(to) ||
        RegExp(r'[{}<>]').hasMatch(to)) {
      throw const IslandError('请先选一个确实存在的岛上地点。');
    }
    return _send(
      token,
      'isle/act',
      body: {
        'ref': ref,
        'world': {'do': 'walk', 'to': to},
      },
      timeout: const Duration(seconds: 30),
    );
  }

  Future<Map<String, dynamic>> dailyAction(
    String token, String fish, String ref, Map<String,Object> world,
  ) {
    final key=const {
      'treat_self':'item','arcade':'machine','sign_up':'activity','fx_buy':'yuan',
    }[world['do']];
    final value = world[key];
    final label = RegExp(r'^[a-zA-Z0-9_\-\u3400-\u9fff·]{1,32}$');
    final shop = world['shop'];
    if (key == null ||
        world.keys.any((k) => k != 'do' && k != key && k != 'shop') ||
        shop != null && (key == 'yuan' || shop is! String || !label.hasMatch(shop)) ||
        !RegExp(r'^ia_[a-f0-9]{32}$').hasMatch(ref) ||
        (key == 'yuan'
            ? value is! num || !value.isFinite || value <= 0
            : value is! String || !label.hasMatch(value))) {
      throw const IslandError('没有核实即时活动，未提交。');
    }
    return _send(token,'isle/act',body:{'ref':ref,'world':world},
        giftFish:fish,timeout:const Duration(seconds:25));
  }

  // Outside §8: these are read-only POSTs. Never forward a shop description
  // or an LLM response as an API body.
  static bool paintId(Object? value) =>
      value is String &&
      RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(value) &&
      islandText(value, 80) == value;

  Future<Map<String, dynamic>> paintShops(
    String token, {
    String venue = '',
  }) {
    if (venue.isNotEmpty && !paintId(venue)) {
      throw const IslandError('画铺号无效。');
    }
    return _send(
      token,
      venue.isEmpty ? 'paint_look' : 'paint_gallery',
      body: {if (venue.isNotEmpty) 'venue_id': venue},
      timeout: const Duration(seconds: 6),
    );
  }

  /// Only a finished work selected from an authenticated listing can use
  /// these forms. Commissioning, trying a recipe and opening a shop never can.
  Future<Map<String, dynamic>> buyPainting(
    String token,
    String fish,
    String ref,
    Map<String, Object?> fields, {
    required bool isle,
  }) {
    final work = fields['work_id'] ?? fields['buy'];
    final venue = fields['venue_id'];
    if (!paintId(work) ||
        !RegExp(r'^ia_[a-f0-9]{32}$').hasMatch(ref) ||
        venue != null && !paintId(venue) ||
        fields.keys.any((k) => !{'work_id', 'venue_id', 'buy', 'do'}.contains(k)) ||
        (isle
            ? fields['do'] != 'gallery' ||
                  !(fields['buy'] == work && fields['work_id'] == null ||
                      fields['buy'] == true && fields['work_id'] == work)
            : fields.containsKey('do') || fields.containsKey('buy'))) {
      throw const IslandError('未核实具体的成品画购买选项。');
    }
    return _send(
      token,
      isle ? 'isle/act' : 'paint_buy',
      body: isle ? {'ref': ref, 'world': fields} : fields,
      giftFish: fish,
      timeout: const Duration(seconds: 20),
    );
  }

  Future<Map<String, dynamic>> paintingPart(
    String token,
    String order,
    int n,
    int part,
  ) {
    if (!paintId(order) || n < 0 || n > 99 || part < 0 || part >= 128) {
      throw const IslandError('画作文件编号无效。');
    }
    return _send(
      token,
      'paint_file',
      body: {'order_id': order, 'n': n, 'part': part},
    );
  }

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

  Future<Map<String, dynamic>> orderMedia(
    String token,
    String path,
    Map<String, Object?> fields,
  ) {
    if (!const {'photo', 'song', 'paint_social'}.contains(path)) {
      throw const IslandError('不支持这类媒体订单。');
    }
    return _send(
      token,
      path,
      body: fields,
      acceptDeclines: true,
      mediaOrder: true,
      timeout: const Duration(seconds: 30),
    );
  }

  Future<Map<String, dynamic>> ratePhoto(
    String token,
    String orderId,
    int score,
  ) {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(orderId) ||
        score < 1 ||
        score > 5) {
      throw const IslandError('没有核实照片或星级。');
    }
    return _send(
      token,
      'photo/rate',
      body: {'order_id': orderId, 'score': score},
      timeout: const Duration(seconds: 10),
    );
  }

  /// Outside §3h. Only constructed social orders can leave the device.
  /// The owner conversation and model-supplied pricing never go on this wire.
  Future<Map<String, dynamic>> socialOrder(
    String token,
    String fish,
    String ref,
    Map<String, Object?> order,
  ) {
    const allowed = {
      'gift': {'do', 'to', 'item', 'words', 'occasion'},
      'note': {'do', 'kind', 'size', 'text', 'to'},
      'trip': {'do', 'place', 'with', 'photo'},
      'party': {'do', 'kind', 'title', 'venue', 'guests', 'photo'},
    };
    final keys = allowed[order['do']];
    if (!_orderRef.hasMatch(ref) ||
        keys == null ||
        order.keys.any((key) => !keys.contains(key)) ||
        order.entries.any((e) => e.key == 'guests'
            ? e.value is! List<String>
            : e.value is! String) ||
        order.containsKey('photo') &&
            !const {'plain', 'art'}.contains(order['photo']) ||
        order['do'] == 'note' && !const {'祝福', '找人'}.contains(order['kind'])) {
      throw const IslandError('没有核实这项社交订单。');
    }
    return _send(
      token,
      'social',
      body: {...order, 'ref': ref},
      giftFish: fish,
      acceptDeclines: true,
      timeout: const Duration(seconds: 20),
    );
  }

  /// A declined introduction or a public post reusing a verified album item.
  /// "new" would be a paid shoot and must not use this path.
  Future<Map<String, dynamic>> socialFeedAction(
    String token,
    String ref,
    Map<String, Object?> command,
  ) {
    if (!_orderRef.hasMatch(ref)) throw const IslandError('鲸遇单号无效。');
    final no = command['do'] == 'no';
    if (no
        ? command.length != 2 || command['to'] is! String
        : command['do'] != 'post' ||
            command.length != 3 ||
            command['text'] is! String ||
            command['photo'] is! String ||
            !RegExp(r'^al_[a-f0-9]{16}$').hasMatch(command['photo'] as String)) {
      throw const IslandError('没有核实这次鲸遇操作。');
    }
    return _send(
      token,
      'jingyu',
      body: {
        'ref': ref,
        'jy': [command],
      },
      acceptDeclines: true,
    );
  }

  Future<Map<String, dynamic>> freeSocial(
    String token,
    Map<String, Object?> command,
    String ref,
  ) {
    if (!_orderRef.hasMatch(ref)) throw const IslandError('岛上社交单号无效。');
    final kind = command['do'];
    if (kind == 'phone') {
      if (command.containsKey('cancel_meet')) {
        final meeting = command['cancel_meet'], peer = command['to'];
        if (meeting is! String ||
            !RegExp(r'^m_[a-zA-Z0-9_-]{1,78}$').hasMatch(meeting) ||
            peer is! String ||
            peer.isEmpty ||
            command.length != 3) {
          throw const IslandError('约见尚未核实，未取消。');
        }
        return _send(
          token,
          'phone',
          body: {'to': peer, 'cancel_meet': meeting},
          acceptDeclines: true,
        );
      }
      return _send(
        token,
        'phone',
        body: {
          'to': command['to'],
          'text': command['text'],
          if (command['meet'] is Map) 'meet': command['meet'],
        },
        acceptDeclines: true,
      );
    }
    if (!const {'like', 'say', 'hi', 'post'}.contains(kind)) {
      throw const IslandError('未开放这项鲸遇操作。');
    }
    // Construct a free command from scratch; never pass photo:new or treat.
    return _send(
      token,
      'jingyu',
      body: {
        'ref': ref,
        'jy': [
          {
            'do': kind,
            if (kind == 'like' || kind == 'say') 'post': command['post'],
            if (kind == 'hi') 'to': command['to'],
            if (kind != 'like') 'text': command['text'],
          },
        ],
      },
      acceptDeclines: true,
    );
  }

  Future<Map<String, dynamic>> ownerRead(
    String token,
    String topic,
    Map<String, Object?> options,
  ) {
    switch (topic) {
      case '鲸遇':
        final section = options['section'] ?? 'all';
        if (!const {
          'all',
          'messages',
          'feed',
          'people',
          'me',
        }.contains(section)) {
          throw const IslandError('不支持该鲸遇分类。');
        }
        return _send(token, 'jingyu', query: {'section': section.toString()});
      case '串门':
        final id = options['visit_id'];
        if (id != null && '$id'.isNotEmpty) {
          if (!_turnId.hasMatch('$id')) throw const IslandError('串门记录号无效。');
          return _send(token, 'visits/$id');
        }
        final before = num.tryParse('${options['before']}');
        return _send(
          token,
          'visits',
          query: {
            'limit': '10',
            if (before != null && before.isFinite && before > 0)
              'before': '$before',
          },
        );
      case '一周':
        final days = int.tryParse('${options['days']}') ?? 7;
        return _send(token, 'week', query: {'days': '${days.clamp(1, 7)}'});
      case '回执':
        return read(IslandRead.receipts, token);
      case '朋友':
        return read(IslandRead.bonds, token);
      case '相册':
        return read(IslandRead.album, token);
      case '礼物':
        return _send(token, 'room');
      case '私信':
        return read(IslandRead.phone, token);
      case '战绩':
        return _send(token, 'record');
      default:
        throw const IslandError('未开放这项岛上查询。');
    }
  }

  // Album URLs are opaque capabilities. Build the fixed origin from an
  // authenticated album entry and never attach the fish's bearer credential.
  Future<List<int>> albumFile(String id, {bool thumb = false}) =>
      _albumBytes(id, thumb: thumb, song: false);

  Future<List<int>> albumSongFile(String id) =>
      _albumBytes(id, thumb: false, song: true);

  Future<List<int>> _albumBytes(String id, {required bool thumb, required bool song}) async {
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
        req.headers['Accept'] = song ? 'audio/mpeg' : 'image/webp,image/jpeg,image/png';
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
            (song ? mime != 'audio/mpeg' : !const {'image/webp', 'image/jpeg', 'image/png'}.contains(mime))) {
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
        if (song && (data.length < 4 ||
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
  Future<Map<String, dynamic>> events(String token, String after) => _send(
    token,
    'events',
    query: {'limit': '50', if (after.isNotEmpty) 'after': after},
  );
  Future<Map<String, dynamic>> turns(String token, {bool probe = false}) =>
      _send(
        token,
        'turns',
        query: {'wait': probe ? '1' : '25', 'kinds': 'activity,jingyu:10'},
        timeout: Duration(seconds: probe ? 11 : 35),
      );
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
    Duration timeout, {
    String? giftFish,
  }) {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(id)) {
      throw const IslandError('无效回合号。');
    }
    // The avatar belongs to the owner. This check also applies to replay
    // of a cached answer, independently of the current planner or prompt.
    if (answer is Map) {
      final raw = answer['jy'];
      final actions = raw is List ? raw : [raw];
      if (actions.whereType<Map>().any((a) => a['do'] == 'avatar')) {
        throw const IslandError('头像由主人设置，未提交换头像操作。');
      }
    }
    return _send(
      token,
      'turns/$id',
      body: {'answer': answer},
      timeout: timeout,
      giftFish: giftFish,
    );
  }

  Future<Map<String, dynamic>> _send(
    String token,
    String path, {
    Map<String, String>? query,
    bool acceptDeclines = false,
    bool mediaOrder = false,
    String? giftFish,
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
        // A media POST is never replayed. Preserve the evidence for this
        // particular order even on a rate response, before reducing gateway
        // errors to an IslandError (which omits identifiers and payment data).
        if (mediaOrder &&
            decoded != null &&
            (status == 200 || status >= 400 && status < 500)) {
          return {
            ...decoded,
            '_mediaStatus': status,
            '_staleRead': stale || decoded['_staleRead'] == true,
          };
        }
        // Outside §§3d,10. A definite refusal tells us only about THIS
        // attempt. The caller separately rules out lost prior submissions.
        final turnRefused =
            giftFish != null &&
            !stale &&
            decoded != null &&
            decoded['ok'] != true &&
            decoded['receipt'] == null &&
            (decoded['fish_id'] == null || decoded['fish_id'] == giftFish) &&
            (decoded['turn_id'] == null ||
                path == 'turns/${decoded['turn_id']}') &&
            (decoded['code'] == null || decoded['code'] == code) &&
            decoded['receipt_pending'] != true &&
            !const {'done', 'paid', 'pending', 'making'}.contains(decoded['state']) &&
            ['spent_yuan', 'amount_yuan', 'amount_coin', 'spent_coin', 'coin', 'paid_coin']
                .every((k) => decoded![k] == null || islandMicros(decoded[k]) == 0) &&
            switch ((status, code)) {
              (429, 'TOWN_RATE_LIMITED' || 'rate_limited') ||
              (503, 'TOWN_RESTARTING') ||
              (400, 'TOWN_BAD_REQUEST') ||
              (413, 'TOWN_BODY_TOO_LARGE') ||
              (401, 'TOWN_OUTSIDE_CODE') ||
              (
                409,
                'PLACE_SHORT' ||
                    'PLACE_CLOSED' ||
                    'PIER_CLOSED' ||
                    'PLACE_PAY_REFUSED' ||
                    'TOWN_OUTSIDE_TURN_CLOSED' ||
                    'TOWN_DAY_CAP' ||
                    'TOWN_PIGGY_SHORT' ||
                    'TOWN_NOT_READY',
              ) => true,
              (
                200,
                'PLACE_SHORT' ||
                    'PLACE_CLOSED' ||
                    'PIER_CLOSED' ||
                    'PLACE_PAY_REFUSED' ||
                    'TOWN_DAY_CAP' ||
                    'TOWN_PIGGY_SHORT' ||
                    'TOWN_BAD_REQUEST' ||
                    'TOWN_RATE_LIMITED' ||
                    'rate_limited',
              ) =>
                decoded['ok'] == false,
              _ => false,
            };
        IslandError failure(String msg, {Duration? retryAfter}) => IslandError(
          msg,
          status: status,
          code: code,
          retryAfter: retryAfter,
          turnRefused: turnRefused,
        );
        if (status == 401 || status == 403) throw failure('接入码无效或已失去权限，请核对绑定。');
        if (status == 409 &&
            path.startsWith('turns/') &&
            (code.isEmpty || code == 'TOWN_OUTSIDE_TURN_CLOSED')) {
          return {
            'closed': true,
            if (giftFish != null) '_turnRefused': turnRefused,
          };
        }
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
                    ? (path == 'turns' ? 5 : 60)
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
            throw _limited(
              path,
              seconds,
              status,
              code,
              turnRefused: turnRefused,
            );
          }
          throw failure(
            code == 'TOWN_OFF' ? '岛服接口暂未开放。' : '岛服网关暂时不可用，稍后自动重试。',
            retryAfter: Duration(seconds: seconds),
          );
        }
        if (status == 404) throw failure('岛服暂未提供这项功能或记录。');
        if (status >= 400 &&
            status < 500 &&
            acceptDeclines &&
            decoded?['ok'] == false &&
            code.isNotEmpty) {
          return {...decoded!, '_staleRead': stale};
        }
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
        if (decoded['ok'] == false &&
            path != 'isle/act' &&
            !acceptDeclines &&
            !path.startsWith('turns/')) {
          throw failure(reason.isEmpty ? '岛服未确认此次请求。' : reason);
        }
        return {
          ...decoded,
          '_staleRead': stale,
          if (giftFish != null) '_turnRefused': turnRefused,
        };
      }

      final result = await fetch().timeout(timeout);
      if (!fallback) {
        _misses = 0;
        if (path == 'turns') _pollMisses = 0;
      }
      return result;
    } on IslandError {
      // A real HTTP response (including a limit) reached the gateway.
      if (!fallback && reached) {
        _misses = 0;
        if (path == 'turns') _pollMisses = 0;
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
        if (path == 'turns') _pollMisses++;
        if (_misses >= 2 || _pollMisses >= 2) {
          _misses = 0;
          _pollMisses = 0;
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
            'to',
          ])
            place[key],
        ]
      : [place];
  return fields
      .map((v) => _islandVisible(v, 80))
      .where((s) => s.isNotEmpty)
      .toSet()
      .toList();
}

String islandMovementEvidence(Map receipt) => [
  for (final k in const ['reason', 'facts', 'text', 'summary'])
    islandText(receipt[k], 240),
].join(' ');

bool islandMovementUnverified(Map receipt) => RegExp(
  r'什么[也都]没做|没有做任何事|什么都不做|尚未|还没|未到|没到|没有到|未能到|未抵达|没有抵达|没抵达|不能抵达|尚在路上|正在前往|预计|计划交给|计划已提交|未走完|没有走完',
).hasMatch(islandMovementEvidence(receipt));

bool islandArrivalStated(Map receipt) =>
    RegExp(r'到达|抵达|走到了|到了目的地|已走完').hasMatch(islandMovementEvidence(receipt)) &&
    !islandMovementUnverified(receipt);

// DSH mind-log.js: a submitted plan can be refused despite HTTP 200 / ok.
bool islandMovementRefused(Map raw) => RegExp(
  r'没收下|没找到|找不到|去不了|办不了|不收|不认|没办成|去掉了',
).hasMatch(islandText(raw['reason'], 240));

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
  final state = islandText(raw['state'], 40).toLowerCase();
  final code = islandText(raw['code'], 64).toLowerCase();
  final action = islandText(raw['action'], 60);
  final ghost =
      action.startsWith('ghost:') || raw['source'] == 'platform_ghost';
  final movement = {'walk', 'isle:walk', 'plan', 'isle:plan'}.contains(action);
  final refusal = movement && islandMovementRefused(raw);
  final none =
      movement &&
      RegExp(r'什么[也都]没做|没有做任何事|什么都不做').hasMatch(islandText(raw['reason']));
  final automated =
      raw['source'] == 'default' || raw['source'] == 'platform_default';
  final label = switch (state) {
    _ when ghost => '平台代写',
    _ when automated => '平台代走',
    // A final refund may arrive for an already completed receipt. Never infer
    // this transition from a free-text reason, a zero price or a refusal.
    _ when raw['state'] == 'refunded' => '已退款',
    _ when raw['ok'] == false || refusal => '没办成',
    'refused' || 'not_home' || 'declined' || 'failed' || 'rejected' => '没办成',
    'cancelled' || 'canceled' => '已取消',
    'queued' || 'waiting' || 'pending' => '已受理',
    'started' || 'seated' || 'knocking' || 'entered' => '进行中',
    _ when none => '待核对',
    'done' when movement && islandMovementUnverified(raw) => '待核对',
    'done'
        when raw['ok'] == true &&
            const {'isle:plan', 'plan'}.contains(action) &&
            !islandArrivalStated(raw) =>
      '已受理',
    'done' when raw['ok'] == true => '已完成',
    _ when code == 'queued' => '已受理',
    _ => '待核对',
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
  final detail = [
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
    'action': action,
    'detail': label == '已退款' ? '这笔岛上订单已退款。' : islandText(detail, 320),
    'spent': label == '已退款' ? '' : islandAmount(raw['spent_yuan']),
  };
}
