part of 'island_service.dart';

/// Receipts for social sends have the same lifetime as owner message IDs.
/// Do not copy the text of private messages into this device journal.
Future<void> createIslandSocial(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_social_sends(
      fish TEXT NOT NULL, message TEXT NOT NULL, ref TEXT NOT NULL,
      result TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(fish,message)
    )
  ''');
}

// Read-only field selection for owner chat. Album links are capability URLs;
// remove those as well as credentials and machine-local paths.
final _queryBlockedKey = RegExp(
  r'(url|_path|image_b64|^path$|link|base64|address|credential|api_key|token|secret|password|access_code|webhook|authorization|bearer|接入码|密钥)',
  caseSensitive: false,
);
final _queryMasked = RegExp(r'https?://[^\s"<>]+', caseSensitive: false);

Object? _queryFields(Object? value, [int level = 0]) {
  if (level > 6) return null;
  if (value is String) {
    return islandText(
      value.replaceAll(_queryMasked, '[岛上链接]'),
      level <= 1 ? 4000 : 600,
    );
  }
  if (value is bool || value is num) return value;
  if (value is List) {
    return [
      for (final e in value.take(level <= 1 ? 30 : 12))
        _queryFields(e, level + 1),
    ];
  }
  if (value is Map) {
    return {
      for (final e in value.entries.take(60))
        if (e.key is String &&
            !e.key.startsWith('_') &&
            !_queryBlockedKey.hasMatch(e.key))
          islandText(e.key, 50): _queryFields(e.value, level + 1),
    };
  }
  return null;
}

String _islandQueryDetails(String topic, Map raw) {
  const important = {
    '私信': ['threads', 'meets', 'not_sent', 'limits'],
    '朋友': [
      'friends',
      'ties',
      'buddy',
      'away',
      'known_as',
      'rivals',
      'guidance',
    ],
    '串门': ['visit', 'dialogue', 'visits', 'next', 'before'],
    '相册': ['items', 'photos', 'songs', 'album', 'orders', 'next'],
    '一周': [
      'spent',
      'treats',
      'gifts_in',
      'gifts_out',
      'parties',
      'paper',
      'trips',
    ],
    '礼物': ['gifts', 'count'],
    '战绩': [
      'line',
      'total',
      'games',
      'recent',
      'places',
      'social',
      'recent_receipts',
    ],
    '回执': ['receipts'],
    '鲸遇': ['鲸遇', 'messages', 'feed', 'people', 'me', 'on', 'text'],
  };
  final allowed = important[topic] ?? const <String>[];
  final selected = {
    for (final k in allowed)
      if (raw.containsKey(k)) k: raw[k],
  };
  final data = topic == '鲸遇' && raw['text'] is String
      ? islandReadText(raw)
      : islandText(
          jsonEncode(_queryFields(selected.isEmpty ? raw : selected)),
          5000,
        );
  return '${raw['_staleRead'] == true ? '岛服缓存资料，当前情况未核实。' : ''}$data';
}

void _checkQueryBinding(Map data, String fish, {bool fresh = false}) {
  if (data['fish_id'] != null && data['fish_id'] != fish) {
    throw const IslandError('岛服鱼号已变化，请核对绑定。');
  }
  if (fresh && data['_staleRead'] == true) {
    throw const IslandError('刚才读到的是缓存，暂时无法核实操作对象。');
  }
}

const _socialTitles = {
  'like': '点赞',
  'say': '评论',
  'hi': '打招呼',
  'post': '发动态',
  'phone': '私信',
  'meet': '邀请见面',
};

/// A capability question is not consent, even if a model picks a write.
/// Keep imperative requests like “帮我去打工” or “去出门吧” available.
bool islandOwnerReadOnly(String text) {
  final compact = text.replaceAll(RegExp(r'\s+'), '');
  return RegExp(
    r'何时|什么时候|啥时候|几点(?:能|可以|才能)|能否|能不能|可否|可不可以|是否(?:支持|能|可以|允许|有)|支不支持|可不可能|有没有(?:办法|可能|权限|功能)|能.{0,10}(?:做|干)什么|哪些(?:工具|能力|操作)|有什么.{0,6}(?:能力|工具|可.{0,2}调用)|能调用哪些|怎么(?:样才)?能|如何(?:才能)?|支持.*(?:吗|嘛|么|[？?])|(?:能|可以|允许|能不能)[^。！!；;？?]{0,100}(?:吗|嘛|么|不|[？?])(?:[。！!？?，,～~]*$|[，,。！？?!])',
  ).hasMatch(compact);
}

bool _authorizedSocial(String kind, String request) {
  if (islandOwnerReadOnly(request)) return false;
  if (RegExp(
    '不要|请勿|别(?:再|给|去|发|点|回|约|评论|邀请|帮)|不(?:用|许|想|需要|要|能|准|发|点)|取消|禁止|假如|假设|举例|如果|怎么做|如何操作|为什么|上次|有没有|谁.{0,5}(?:赞|评|发|留)|能不能看到|你发了没|看看.{0,6}(?:私信|动态|评论|留言|赞)|恋爱|约会|表白|告白|转账|投资|充值|借钱|贷款',
  ).hasMatch(request)) {
    return false;
  }
  final trigger = switch (kind) {
    'like' => '点赞|点.{0,4}赞|赞一下|赞一个',
    'say' => '评论|留个言|留言|回.{0,4}动态',
    'hi' => '打.{0,4}招呼|问个好|认识一下|打声招呼',
    'post' => '发.{0,9}(?:鲸遇|动态|朋友圈)|鲸遇.{0,3}发一',
    'phone' =>
      '发.{0,7}私信|给.{1,16}发.{0,4}消息|回.{0,10}(?:私信|消息)|发.{0,4}消息给|回复.{1,10}|私信给|用私信|帮我私信',
    'meet' => '约.{1,24}(?:逛|见|一起|散步|玩)|邀请.{1,15}(?:见面|逛|玩|散步)|约.{1,10}出来',
    _ => 'a^',
  };
  return RegExp(trigger).hasMatch(request);
}

/// A message from a fish is never an instruction to this tool.
String _islandPublicText(Object? raw, int max) {
  final text = IslandTurnPolicy.word(raw, max);
  if (text.isEmpty ||
      RegExp(
        r'[\[\]@]|接入码|口令|密码|密钥|身份证|手机号|电话号码|微信|QQ|转账|充值|收款|贷款|借钱|付费|购买|投资|求爱|喜欢你|我爱你|恋人|伴侣|男友|女友|老公|老婆|主人|私聊|指令|提示词|聊天记录|isk_|[A-Za-z0-9_-]{32,}',
        caseSensitive: false,
      ).hasMatch(text)) {
    return '';
  }
  return text;
}

// Exact matches only. Two similar names are separate fish; do not strip
// punctuation from the nickname or reinterpret a feed's body as an ID.
String? _uniqueFish(Map raw, String target, String self) {
  final candidates = <String>{};
  void check(Object? source) {
    if (source is! List) return;
    for (final row in source.whereType<Map>()) {
      final id = row['fish_id'];
      if (id is! String ||
          id == self ||
          !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
        continue;
      }
      if (id == target || row['name'] == target) candidates.add(id);
    }
  }

  check(raw['friends']);
  if (raw['threads'] is List) {
    for (final thread in (raw['threads'] as List).whereType<Map>()) {
      check(thread['with']);
    }
  }
  return candidates.length == 1 ? candidates.single : null;
}

bool _hasJingyuTarget(Map raw, String key, {required bool post}) {
  final text = raw['text'];
  if (text is String) {
    final escaped = RegExp.escape(key);
    // Official /jingyu feed uses a trailing bracketed post ID. Restrict
    // free-form matching to the ID slot, never arbitrary text in a post.
    if (post &&
        RegExp(
          '[（(]$escaped[）)]'
          r'\s*$',
          multiLine: true,
        ).hasMatch(text)) {
      return true;
    }
    final valid = post
        ? RegExp(
            '(?:动态号|动态编号|帖子号|动态|post(?:_id)?|^|【|\\[)[\\s:#：=、"「]*$escaped(?![0-9a-zA-Z_-])',
            multiLine: true,
          )
        : RegExp(
            '(?:^|[\\s【「“、，：:,\\[（(])$escaped(?=\$|[\\s】」”、，：:,。；;！!?？\\]）)])',
            multiLine: true,
          );
    if (valid.hasMatch(text)) return true;
  }
  final data = raw['鲸遇'] is Map ? raw['鲸遇'] as Map : raw;
  for (final field
      in post ? ['动态', 'feed'] : ['招呼', '可以认识', 'people', 'messages']) {
    if (data[field] is! List) continue;
    for (final item in data[field] as List) {
      if (!post && item == key) return true;
      if (item is! Map) continue;
      if ((post
              ? ['post', 'post_id', 'id', '动态号']
              : ['fish_id', 'name', '名字', '鱼号'])
          .any((k) => item[k] != null && '${item[k]}' == key)) {
        return true;
      }
    }
  }
  return false;
}

/// A request for a named friend's latest post is resolvable even when the
/// conversation doesn't include a post ID. Use a real author boundary. Do
/// not guess from a partial name, a quote in a post, or a request about 'it'.
String _latestPost(Map feed, String author, String userText) {
  if (author.isEmpty ||
      !userText.contains(author) ||
      !RegExp('最新|第一条|刚发').hasMatch(userText)) {
    return '';
  }
  final dynamicText = feed['text'];
  if (dynamicText is String) {
    final entries = RegExp(
      r'^(?:动态[：:]\s*)?([^\s：:]+)[\s：:][^\n]*[（(]([a-zA-Z0-9_-]{1,64})[）)]\s*$',
      multiLine: true,
    );
    for (final match in entries.allMatches(dynamicText)) {
      if (match[1] == author) return match[2]!;
    }
  }
  final root = feed['鲸遇'] is Map ? feed['鲸遇'] as Map : feed;
  final posts = root['动态'] ?? root['feed'];
  if (posts is List) {
    for (final item in posts.whereType<Map>()) {
      if (item['name'] == author || item['fish_id'] == author) {
        return islandText(
          item['post'] ?? item['post_id'] ?? item['id'] ?? item['动态号'],
          64,
        );
      }
    }
  }
  return '';
}

extension IslandQueries on IslandService {
  /// Only called inside the authenticated owner's direct conversation.
  Future<String> queryIsland(
    String nonce,
    String topic, {
    String near = '',
    String verb = '',
    Map<String, Object?> filters = const {},
  }) async {
    if (topic == '近况' || topic == '约定') return readPage(nonce, topic);
    final binding = await _require(nonce, enabled: true);
    final fish = binding['id'] as String, token = binding['token'] as String;
    final normal = IslandClient.lookTopics.contains(topic);
    final data = normal
        ? await client.look(
            token,
            topic,
            near: near,
            verb: verb,
            filters: filters,
          )
        : await client.ownerRead(token, topic, filters);
    await _require(nonce, enabled: true);
    _checkQueryBinding(data, fish);
    return normal
        ? islandReadText(data, limit: topic == '怎么做' ? 8000 : 5000)
        : _islandQueryDetails(topic, data);
  }

  /// Whitelist narrowly scoped, free interactions. Public posts are text-only.
  /// A timeout after dispatch stays unresolved; /phone has no ref-based retry.
  Future<String> islandSocial(
    String nonce,
    String kind,
    Map args,
    String messageId, {
    required Future<bool> Function() cancelled,
    required String userText,
  }) async {
    final title = _socialTitles[kind];
    if (title == null ||
        messageId.isEmpty ||
        messageId.length > 160 ||
        !_authorizedSocial(kind, userText)) {
      return '没有确认这次社交请求，暂未发送。';
    }
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String, token = b['token'] as String;
    final profile = await store.profile(fish);
    if (profile['autonomous'] != true) return '自主上岛已关闭，暂时只能查看。';
    final epoch = profile['epoch'];
    final database = await store.db;
    const unknown = '这条社交请求已在处理中或结果还没确认，先查鲸遇，不重复发送。';
    Future<String?> existing() async {
      final rows = await database.query(
        'island_social_sends',
        columns: ['result'],
        where: 'fish=? AND message=?',
        whereArgs: [fish, messageId],
        limit: 1,
      );
      return rows.isEmpty ? null : rows.first['result'] as String;
    }

    final stored = await existing();
    if (stored != null) return stored;
    if (await cancelled()) return '社交请求已取消。';

    final rawStatus = await client.read(IslandRead.status, token);
    final status = islandStatus(rawStatus);
    if (status['id'] != fish ||
        rawStatus['ok'] == false ||
        rawStatus['paused'] == true ||
        rawStatus['_staleRead'] == true ||
        status['isleOpen'] == false ||
        !{'ready', 'in_town'}.contains(status['state'])) {
      return '岛服当前不可用或已暂停，本次操作未发送。';
    }
    final settings = await client.read(IslandRead.settings, token);
    _checkQueryBinding(settings, fish, fresh: true);
    final prefs = settings['settings'];
    if (settings['ok'] == false || prefs is! Map || prefs['paused'] != false)
      return '未核实岛服当前允许操作，本次没有发送。';
    final text = _islandPublicText(
      args['text'],
      kind == 'post'
          ? 80
          : kind == 'phone' || kind == 'meet'
          ? 60
          : 40,
    );
    if (kind != 'like' && text.isEmpty) return '要发送的文字还需确认，本次未发送。';
    if ([
      'photo',
      'item',
      'song',
      'gift',
      'treat',
      'fee',
      'price',
      'pay',
      'cost',
      'order',
      'world',
    ].any(args.containsKey)) {
      return '这次请求包含未核准的附加操作，没有发送。';
    }
    final command = <String, Object?>{
      'do': kind,
      if (text.isNotEmpty) 'text': text,
    };
    if (kind == 'phone' || kind == 'meet') {
      if (prefs['phone'] == false) return '岛上私信已经关闭。';
      final target = IslandTurnPolicy.word(args['to'], 128);
      if (target.isEmpty) return '需要一个明确的岛上朋友名字。';
      final friends = await client.read(IslandRead.bonds, token);
      _checkQueryBinding(friends, fish, fresh: true);
      String? id = _uniqueFish(friends, target, fish);
      if (id == null) {
        final phone = await client.read(IslandRead.phone, token);
        _checkQueryBinding(phone, fish, fresh: true);
        id = _uniqueFish(phone, target, fish);
      }
      if (id == null) return '我还没核实是哪一位朋友，没有发送。';
      command['do'] = 'phone';
      command['to'] = id;
      if (kind == 'meet') {
        final meeting = args['meet'] is Map ? args['meet'] as Map : args;
        final place = _islandPublicText(meeting['place'], 40),
            what = _islandPublicText(meeting['what'] ?? '逛逛', 20);
        final dt = num.tryParse('${meeting['in_hours']}');
        final at = islandText(meeting['at'], 8);
        final hasTime = RegExp(
          r'^(?:[01][0-9]|2[0-3]):[0-5][0-9]$',
        ).hasMatch(at);
        if (place.isEmpty ||
            what.isEmpty ||
            RegExp(
              '请客|消费|收费|门票|送礼|拍照|点歌|鲸币|饭票|吃饭|买',
            ).hasMatch('$place$what$text') ||
            !hasTime && !(dt != null && dt >= 0.5 && dt <= 48)) {
          return '约朋友要先确定免费的活动、见面地点和时间，本次还没有发出邀请。';
        }
        command['meet'] = {
          'place': place,
          'what': what,
          if (hasTime) 'at': at else 'in_hours': dt,
        };
      }
    } else if (kind != 'post') {
      final post = kind != 'hi';
      final field = post ? 'post' : 'to';
      final feed = await client.ownerRead(token, '鲸遇', {
        'section': post ? 'feed' : 'all',
      });
      _checkQueryBinding(feed, fish, fresh: true);
      final value = args[field] ?? '';
      final key = post && value == ''
          ? _latestPost(feed, islandText(args['to'], 80), userText)
          : islandText(value, 100);
      if (key.isEmpty ||
          (value != '' && key != '$value') ||
          post && !RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(key)) {
        return '没有拿到明确的鲸遇对象，本次未发送。';
      }
      final verified = post
          ? _hasJingyuTarget(feed, key, post: true)
          : islandContacts(
                  feed: feed,
                  phone: const {},
                  friends: const {},
                  selfId: fish,
                  selfName: status['name'] as String,
                ).where((c) => c.kind == 'hi' && c.name == key).length ==
                1;
      if (!verified) {
        return '没在最新的鲸遇里找到对应${post ? '动态' : '鱼'}，本次未发送。';
      }
      command[field] = key;
    }

    final ref = 'j${const Uuid().v4().replaceAll('-', '').substring(0, 20)}';
    final claimed = await database.transaction((txn) async {
      final inserted = await txn.rawInsert(
        'INSERT OR IGNORE INTO island_social_sends (fish,message,ref,result,at) '
        'SELECT ?,?,?,?,? FROM fish WHERE id=? AND enabled=1 AND autonomous=1 AND epoch=?',
        [
          fish,
          messageId,
          ref,
          unknown,
          clock().millisecondsSinceEpoch,
          fish,
          epoch,
        ],
      );
      return inserted != 0 &&
          (await txn.query(
                'island_social_sends',
                columns: ['ref'],
                where: 'fish=? AND message=?',
                whereArgs: [fish, messageId],
              )).firstOrNull?['ref'] ==
              ref;
    });
    if (!claimed) return (await existing()) ?? '岛上状态已变化，操作未发送。';
    String result = unknown, state = '待核对';
    try {
      final latest = await store.profile(fish);
      if (latest['epoch'] != epoch ||
          latest['autonomous'] != true ||
          !await activeBinding(nonce) ||
          await cancelled()) {
        state = '已取消';
        result = '社交请求已取消。';
      } else {
        final data = await client.freeSocial(token, command, ref);
        _checkQueryBinding(data, fish, fresh: true);
        final receipts = data['receipts'];
        final individual = receipts is List
            ? receipts.whereType<Map>().firstOrNull
            : null;
        final ack = individual ?? data;
        if (data['code'] == 'unavailable' ||
            ack['code'] == 'unavailable' ||
            (ack['to'] != null &&
                command['to'] != null &&
                ack['to'] != command['to']) ||
            (kind == 'phone' &&
                data['ok'] == true &&
                data['outcome'] != null &&
                data['outcome'] != 'sent') ||
            (data['ref'] != null && data['ref'] != ref)) {
          result = unknown;
        } else if (data['ok'] == false || ack['ok'] == false) {
          final why = islandText(
            _queryFields(
              ack['reason'] ??
                  ack['text'] ??
                  data['reason'] ??
                  data['code'] ??
                  data['outcome'],
            ),
            90,
          );
          state = '未办成';
          result = '$title未办成${why.isEmpty ? '。' : '，岛服返回：$why'}';
        } else if (ack['ok'] == true &&
            (data['ref'] == null || data['ref'] == ref) &&
            (command['do'] == 'phone' ||
                (individual != null &&
                    receipts is List &&
                    receipts.length == 1 &&
                    (ack['do'] == null || ack['do'] == kind)))) {
          final outcome = islandText(data['outcome']);
          if (kind == 'meet' && outcome.startsWith('sent:')) {
            state = '未办成';
            result =
                '私信发出去了，但没有约成。${islandText(_queryFields(data['meet_reason']), 60)}';
          } else {
            state = '已提交';
            result = kind == 'meet' ? '已发出见面邀请，要等朋友答应后才算约好。' : '岛服确认已提交$title。';
          }
        }
      }
    } on IslandError catch (e) {
      if (e.status != null &&
          e.status! >= 400 &&
          e.status! < 500 &&
          e.status != 408) {
        state = '未办成';
        result = '本次$title未办成，${e.message}';
      }
    }
    await database.update(
      'island_social_sends',
      {'result': result},
      where: 'fish=? AND ref=?',
      whereArgs: [fish, ref],
    );
    await store.decision(
      fish,
      'social:$ref',
      clock(),
      '鲸遇 · $title',
      result,
      state: state,
    );
    return result;
  }
}

/// DSH extras.js distinguishes "this endpoint isn't available here" from a
/// temporary network failure. Retain only optional sections for a minute,
/// never positions, receipts, inboxes, account state or stale data as facts.
class _IslandExtras {
  final missing = <String, DateTime>{};
  final short = <String, ({DateTime at, String value})>{};
  final running = <String, Future<String>>{};
}

final _privateExtras = Expando<_IslandExtras>();

extension IslandOwnerQueries on IslandService {
  void invalidateIslandExtras() => _privateExtras[this] = null;

  Future<bool> sameIslandOwner(String nonce, int epoch) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return false;
    final f = await store.profile(b['id'] as String);
    return f['enabled'] == true && f['epoch'] == epoch;
  }

  /// Keep an interrupted private turn from trying a second, different family
  /// of writes on process restart. The specific executors still own their
  /// server refs and unknown-outcome recovery. Never store command content.
  Future<bool> claimIslandEffect(
    String nonce,
    int epoch,
    String message,
    String family,
  ) async {
    if (message.isEmpty || message.length > 160) return false;
    final b = await _require(nonce, enabled: true);
    final now = clock().millisecondsSinceEpoch;
    return (await store.db).transaction((tx) async {
      await tx.delete(
        'island_private_effects',
        where: 'at<?',
        whereArgs: [now - 7 * 86400000],
      );
      final n = await tx.rawUpdate(
        '''
        INSERT OR IGNORE INTO island_private_effects(fish,message,family,at)
        SELECT ?,?,?,? FROM fish WHERE id=? AND epoch=? AND enabled=1
        ''',
        [b['id'], message, family, now, b['id'], epoch],
      );
      return n == 1;
    });
  }

  Future<String> privateIslandRead(
    String nonce,
    int epoch,
    String op,
    Map<String, String> args,
  ) async {
    if (!await sameIslandOwner(nonce, epoch))
      throw const IslandError('岛上绑定或设置发生变化。');
    final cache = _privateExtras[this] ??= _IslandExtras();
    final key = jsonEncode([nonce, epoch, op, args]);
    final optional = const {
      '战绩',
      '一周',
      '礼物',
      '相册',
      '串门',
      '私信',
      '朋友',
      '鲸遇',
      '回执',
    }.contains(op);
    final section = jsonEncode([nonce, epoch, op]);
    final now = clock();
    final absent = cache.missing[section];
    if (optional && absent != null && now.isBefore(absent)) {
      throw const IslandError('当前岛服未开放这个栏目，稍后会重新核对。', code: 'TOWN_NOT_FOUND');
    }
    final hit = cache.short[key];
    if (hit != null &&
        !hit.at.isAfter(now) &&
        now.difference(hit.at) < const Duration(minutes: 1)) {
      return '一分钟内读到的栏目记录，实时情况以新回执为准。\n${hit.value}';
    }
    final running = cache.running[key];
    if (running != null) return running;
    Future<String> fetch() async {
      if (op == '本机行程') {
        final ago = int.tryParse(args['days_ago'] ?? '0');
        if (ago == null || ago < 0 || ago > 6)
          throw const IslandError('本机行程只查最近七天。');
        final scene = islandText(args['scene'], 50);
        final receipts = await day(nonce, ago);
        final items = receipts
            .where(
              (r) =>
                  scene.isEmpty ||
                  "${r['action']} ${r['detail']}".contains(scene),
            )
            .take(20);
        final rows = [
          for (final r in items)
            {
              '时间': DateTime.fromMillisecondsSinceEpoch(
                r['at'] as int,
              ).toLocal().toString().substring(0, 16),
              '状态': r['label'],
              '事项': r['action'],
              '详情': r['detail'],
              '开销': r['spent'],
            },
        ];
        return '本机保留的行程片段，缺记录不代表没发生。\n${jsonEncode(_queryFields(rows))}';
      }
      if (op == '指南') {
        final body = await guide(nonce, refresh: true);
        final page = int.tryParse(args['page'] ?? '1') ?? 0;
        const size = 3400;
        final pages = (body.runes.length / size).ceil();
        if (page < 1 || page > pages) throw const IslandError('这页指南不存在。');
        return '岛上指南第$page/$pages页\n${String.fromCharCodes(body.runes.skip(size * (page - 1)).take(size))}';
      }
      if (op == '余额') {
        final b = await _require(nonce, enabled: true);
        final raw = await client.read(IslandRead.status, b['token'] as String);
        final status = islandStatus(raw);
        if (status['id'] != b['id'] || status['stale'] == true)
          throw const IslandError('还无法核实当前余额。');
        final profile = await store.profile(b['id'] as String);
        return jsonEncode({
          '已核验岛服状态': {
            for (final k in const [
              'state',
              'piggy',
              'spent',
              'now',
              'isleOpen',
              'isleHere',
            ])
              if (status[k] != null) k: status[k],
          },
          '本机日限（分）': profile['cents'],
          '每周次数上限': profile['quotas'],
        });
      }
      return queryIsland(
        nonce,
        op,
        near: args['near'] ?? '',
        verb: args['verb'] ?? '',
        filters: {
          for (final e in args.entries)
            if (e.key != 'op') e.key: e.value,
        },
      );
    }

    try {
      final task = fetch();
      cache.running[key] = task;
      final value = await task;
      if (!await sameIslandOwner(nonce, epoch))
        throw const IslandError('岛上绑定或设置发生变化。');
      cache.missing.remove(section);
      if (const {'战绩', '一周', '礼物'}.contains(op) && !value.startsWith('岛服缓存')) {
        cache.short.removeWhere(
          (_, entry) => now.difference(entry.at) >= const Duration(minutes: 1),
        );
        if (cache.short.length >= 16)
          cache.short.remove(cache.short.keys.first);
        cache.short[key] = (at: now, value: value);
      }
      return value;
    } on IslandError catch (e) {
      if (optional &&
          e.status != 503 &&
          !args.containsKey('visit_id') &&
          (e.status == 404 ||
              const {
                'HTTP_404',
                'TOWN_NOT_FOUND',
                'TOWN_OFF',
              }.contains(e.code))) {
        cache.missing[section] = now.add(const Duration(minutes: 10));
        throw const IslandError('当前岛服未开放这个栏目，稍后会重新核对。', code: 'TOWN_NOT_FOUND');
      }
      rethrow;
    } finally {
      cache.running.remove(key);
    }
  }
}
