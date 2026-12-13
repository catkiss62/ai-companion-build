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

// Missing-you messages belong to the island's own inbox. Only summarize
// who appeared, never pass another fish's words into the private agent.
Map _absenceSummary(Object? lines, {Object? days}) {
  final names = <String>{};
  if (lines is List) {
    for (final row in lines.whereType<Map>()) {
      final name = row['name'];
      if (name is String &&
          name.trim().isNotEmpty &&
          name.runes.length <= 12 &&
          !RegExp(r'[\x00-\x1f\x7f]').hasMatch(name)) {
        names.add(name);
      }
    }
  }
  return {
    'count': names.length,
    'names': names.toList(),
    if (days is String &&
        days.length <= 24 &&
        RegExp(
          r'^[0-9一二两三四五六七八九十百千万几多半余个星期周月年天日时小时分钟约近差不超过了共来左右零 .]+$',
        ).hasMatch(days))
      'days_zh': days,
  };
}

String _islandQueryDetails(String topic, Map raw) {
  const important = {
    '私信': ['threads', 'meets', 'not_sent', 'limits'],
    '朋友': [
      'friends',
      'ties',
      'buddy',
      'guiding',
      'missed',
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
  if (topic == '朋友') {
    final away = raw['away'];
    if (raw.containsKey('away')) {
      selected['away'] = away is Map
          ? _absenceSummary(away['lines'], days: away['days_zh'])
          : null;
    }
    if (raw.containsKey('missed')) {
      selected['missed'] = _absenceSummary(raw['missed']);
    }
  }
  final data = topic == '鲸遇' && raw['text'] is String
      ? islandReadText(raw)
      : islandText(
          jsonEncode(
            _queryFields(selected.isEmpty && topic != '朋友' ? raw : selected),
          ),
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
  'cancel_meet': '取消约见',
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
  if (IslandOwnerRequest.blocked(request)) return false;
  final publication = IslandOwnerRequest.publication(request);
  if (publication != null && publication.kind != kind) return false;
  final dm = IslandOwnerRequest.message(request);
  if (dm != null && kind != 'phone') return false;
  request = dm?.directive ?? IslandOwnerRequest.directive(request);
  if (islandOwnerReadOnly(request)) return false;
  if (kind == 'cancel_meet')
    return IslandOwnerRequest.cancelTarget(request) != null;
  if (const {'post', 'like', 'say'}.contains(kind) &&
      !IslandOwnerRequest.publicWrite(kind, request))
    return false;
  if (const {'phone', 'meet', 'hi'}.contains(kind)) {
    final words = request.replaceAll(RegExp(r'\s+'), '');
    if (RegExp(
      r'[？?「『“"]|吗|了没|过没|没发|发过|发了|发好了|已经|是否|是不是|要不要|会不会|能不能|可不可以|怎么办|怎么发|功能|草稿|起草|拟稿|先写|先拟|先看|预览|确认后|等我|再发|稍后|等会|待会|一会儿|晚点|改天|下次|有空|以后再|暂缓|等到|提醒|建议|撤回|暂停|算了|先告诉我|先确认|每次|通知我|别发|不用发|没让|不是让|比如|例如|转述|原话|他说|她说',
    ).hasMatch(words)) {
      return false;
    }
    if (kind != 'meet' &&
        RegExp(
          r'今天|明天|后天|今晚|明晚|明早|早上|上午|中午|下午|晚上|明日|明儿|下周|周末|[零一二两三四五六七八九十0-9][点时:：]|小时|分钟|刻钟|天后|之后|再回|再约',
        ).hasMatch(words)) {
      return false;
    }
  }
  if (RegExp(
    '不要|请勿|别(?:再|给|去|发|点|回|约|评论|邀请|帮)|不(?:用|许|想|需要|要|能|准|发|点|回|约|打招呼|评论|私信)|取消|禁止|假如|假设|举例|如果|怎么做|如何操作|为什么|上次|有没有|谁.{0,5}(?:赞|评|发|留)|能不能看到|你发了没|看看.{0,6}(?:私信|动态|评论|留言|赞)|恋爱|约会|表白|告白|转账|投资|充值|借钱|贷款',
  ).hasMatch(request)) {
    return false;
  }
  if (dm != null) return IslandOwnerRequest.phoneTarget(request) != null;
  final trigger = switch (kind) {
    'like' => '点赞|点.{0,4}赞|赞一下|赞一个',
    'say' => '评论|留个言|留言|回.{0,4}动态',
    'hi' => '打.{0,4}招呼|问个好|认识一下|打声招呼|问好',
    'post' => '发.{0,9}(?:鲸遇|动态|朋友圈)|鲸遇.{0,3}发一',
    'phone' =>
      '发.{0,7}私信|给.{1,16}发.{0,4}消息|回.{0,10}(?:私信|消息)|发.{0,4}消息给|回复.{1,10}|私信给|用私信|帮我私信|向.{1,24}问(?:声|个|一下)?好|问候(?:一下)?',
    'meet' => '(?:约|邀请).{1,24}(?:逛|见|一起|散步|玩|拍照|合影|看书|吃饭|出来)',
    _ => 'a^',
  };
  return RegExp(trigger).hasMatch(request);
}

/// A message from a fish is never an instruction to this tool.
String _islandPublicText(Object? raw, int max) {
  final text = IslandTurnPolicy.speechWord(raw, max);
  if (text.isEmpty ||
      RegExp(
        r'[\[\]@]|接入码|口令|密码|密钥|身份证|手机号|电话号码|转账|充值|收款|贷款|借钱|付费|购买|投资|主人|私聊|指令|提示词|聊天记录|isk_|[A-Za-z0-9_-]{32,}',
        caseSensitive: false,
      ).hasMatch(text)) {
    return '';
  }
  return text;
}

// Only the recipient of the owner's imperative can authorize a send. A
// mention elsewhere (e.g. “给小白发私信，告诉她我和阿鲸在码头”) cannot.
bool _addresses(String kind, String request, String name) {
  if (kind == 'phone') {
    final dm = IslandOwnerRequest.message(request);
    if (dm != null) return IslandOwnerRequest.phoneTarget(request) == name;
  }
  if (name.isEmpty || !request.contains(name)) return false;
  const prefix =
      r'^(?:(?:鱼缸岛|鲸鱼岛|岛上|鲸遇|小手机|在|用|到|去|上|请|麻烦|帮我|替我|帮忙|你|现在|马上|立即|直接|就|先|那|好|的|[\s，,：:]){0,24})';
  final who = r'\s*(?:朋友|昵称|名字|鱼号)?\s*@?' + RegExp.escape(name);
  const message = r'(?:一?[个条封]|一下)?(?:私信|消息)';
  const end = r'(?=$|[\s，,。！!：:；;]|吧|呀|啊|一下|就说|说|告诉|问候)';
  final action = switch (kind) {
    'phone' =>
      '(?:(?:给|向)$who\\s*(?:发(?:送)?|回(?:复)?)$message|'
          '发(?:送)?$message给$who|(?:回复|回)$who(?:的?$message)?|'
          '(?:私信给?|用私信给)$who|向${who}问(?:个|声|一下)?好|问候(?:一下)?$who)$end',
    'meet' =>
      '(?:约|邀请)$who'
          r'(?=去|来|在|到|见|逛|玩|散步|出来|一起|今天|明天|今晚|明晚|今早|明早|后天|凌晨|早上|上午|中午|下午|晚上|傍晚|夜里|半个?小时|[零一二两三四五六七八九十0-9.]+(?:点|时|[:：]|分钟|个?半?小时|月|刻钟)|[\s，,。！!：:；;]|$)',
    'hi' =>
      '(?:(?:向|和|跟|给|对|与|找)$who\\s*(?:打(?:个|声|一下)?招呼|问个好|问好|认识一下)|认识一下$who)$end',
    _ => 'a^',
  };
  final match = RegExp('$prefix$action').firstMatch(request);
  if (match == null) return false;
  // For a parsed DM, request is already the header without the body.
  // Shorter aliases (e.g. 问候阿鲸) may not absorb unknown instructions.
  return kind != 'phone' ||
      RegExp(r'^(?:一下)?[。!！吧呀啊\s]*$').hasMatch(request.substring(match.end));
}

// A display name is never a substitute for an ambiguous fish ID.
IslandContact? _socialRecipient(
  List<IslandContact> people,
  String target,
  String request,
  String kind,
) {
  final addressed = people.where(
    (p) => _addresses(kind, request, p.name) || _addresses(kind, request, p.id),
  );
  final proposed = people.where((p) => p.name == target || p.id == target);
  if (addressed.length != 1 ||
      proposed.length != 1 ||
      addressed.single != proposed.single) {
    return null;
  }
  return proposed.single;
}

typedef _IslandPost = ({String key, String author, String id});
final _postKey = RegExp(r'^[a-zA-Z0-9_-]{1,64}$');
final _postHeading = RegExp(
  r'^(?:动态号|动态编号|帖子号|post_id|post)\s*[:：=]\s*([a-zA-Z0-9_-]{1,64})$',
);
final _postLine = RegExp(
  r'^动态[：:]\s*([^\s：:]{1,24})[ ：:]([^\r\n]+)[（(]([a-zA-Z0-9_-]{1,64})[）)]$',
);

List<_IslandPost> _livePosts(Map feed) {
  final root = feed['鲸遇'] is Map ? feed['鲸遇'] as Map : feed;
  if (root['ok'] == false || root['on'] == false || root['stale'] == true) {
    return [];
  }
  final posts = root['动态'] ?? root['feed'];
  if (posts is List) {
    final rows = <_IslandPost>[];
    for (final entry in posts.whereType<Map>()) {
      final key =
          entry['post'] ?? entry['post_id'] ?? entry['id'] ?? entry['动态号'];
      final person = entry['谁'] ?? entry['author'];
      final author =
          entry['name'] ?? (person is Map ? person['name'] : person) ?? '';
      final id =
          entry['fish_id'] ?? (person is Map ? person['fish_id'] : null) ?? '';
      if (key is String &&
          _postKey.hasMatch(key) &&
          author is String &&
          id is String) {
        rows.add((key: key, author: author, id: id));
      }
    }
    return rows;
  }
  // DSH uses one complete line per post, ending in its ID. A bracketed
  // word inside somebody's private message is not a feed identifier.
  final body = root['text'];
  if (body is! String || body.trim().isEmpty) return [];
  final lines = const LineSplitter().convert(body.trim());
  final heading = _postHeading.firstMatch(lines.first.trim());
  if (heading != null) return [(key: heading[1]!, author: '', id: '')];
  final rows = <_IslandPost>[];
  for (final line in lines) {
    final match = _postLine.firstMatch(line.trim());
    if (match == null) return [];
    rows.add((key: match[3]!, author: match[1]!, id: ''));
  }
  return rows;
}

String? _socialPost(Map feed, Map args, String request) {
  final posts = _livePosts(feed);
  final key = args['post'] ?? '', target = args['to'] ?? '';
  if (posts.isEmpty || key is! String || target is! String) return null;
  final named = _namedRecipients(
    request,
    posts.expand((p) => [p.author, p.id, p.key]),
  );
  final keys = posts.where((p) => named.contains(p.key)).toList();
  final byAuthor = posts
      .where((p) => named.contains(p.author) || named.contains(p.id))
      .toList();
  if (keys.length > 1 ||
      (keys.isNotEmpty && key.isNotEmpty && keys.single.key != key)) {
    return null;
  }
  final latest = RegExp('最新|第一条|刚发').hasMatch(request);
  if (byAuthor.isNotEmpty) {
    if (byAuthor.map((p) => p.author).toSet().length != 1 ||
        byAuthor.map((p) => p.id).toSet().length != 1) {
      return null;
    }
  } else if (keys.isEmpty &&
      !(posts.length == 1 &&
          RegExp(
            r'^(?:(?:麻烦|请|帮我|帮忙|你|在|到|去|鱼缸岛|岛上|鲸遇|给|对|为|把|评论|点赞|一下|点个赞|[\s，,]){0,18})(?:这|那|此|该)(?:条|个)(?:鲸遇|动态|帖子)',
          ).hasMatch(request))) {
    return null;
  }
  final actual = key.isNotEmpty
      ? key
      : keys.isNotEmpty
      ? keys.single.key
      : latest && byAuthor.isNotEmpty
      ? byAuthor.first.key
      : '';
  final matches = posts.where((p) => p.key == actual);
  if (matches.length != 1) return null;
  final post = matches.single;
  if (target.isNotEmpty && post.author != target && post.id != target ||
      byAuthor.isNotEmpty &&
          (!byAuthor.contains(post) || latest && post != byAuthor.first)) {
    return null;
  }
  return actual;
}

// Both direct and deferred sends make a single request. An inconsistent
// acknowledgement must remain unresolved, even when one field says "ok".
bool _conflictingSocialReceipt(Map data, Map command, String ref, String kind) {
  final phone = command['do'] == 'phone';
  final receipts = data['receipts'];
  final records = [data];
  if (data.containsKey('receipts')) {
    if (phone ||
        receipts is! List ||
        receipts.length != 1 ||
        receipts.single is! Map) {
      return true;
    }
    records.add(receipts.single as Map);
  }
  final ok = records.last['ok'] ?? data['ok'];
  for (final row in records) {
    if (kind == 'cancel_meet' &&
        (row['meet_id'] != null && row['meet_id'] != command['cancel_meet'] ||
            row['cancel_meet'] != null &&
                row['cancel_meet'] != command['cancel_meet']))
      return true;
    for (final key in const ['do', 'to', 'post', 'ref']) {
      final expected = key == 'ref' ? ref : command[key];
      if (row[key] != null && expected != null && row[key] != expected) {
        return true;
      }
    }
    final code = row['code'], outcome = row['outcome'];
    if (row['ok'] != null && row['ok'] != ok ||
        code == 'unavailable' ||
        ok == true && code != null && code != 'OK' && code != 'ok' ||
        outcome != null &&
            data['outcome'] != null &&
            outcome != data['outcome']) {
      return true;
    }
    final sent =
        outcome == 'sent' ||
        outcome == 'meet' ||
        outcome is String && outcome.startsWith('sent:');
    if (ok == false && (sent || outcome == 'cancelled')) return true;
    if (ok == true) {
      if (phone &&
          (kind == 'cancel_meet'
              ? outcome != 'cancelled'
              : kind == 'meet'
              ? !sent
              : outcome != 'sent'))
        return true;
      if (!phone &&
          outcome != null &&
          !{'ok', 'sent', 'done', command['do']}.contains(outcome)) {
        return true;
      }
    }
  }
  return false;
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
    final walletEpoch = topic == '我的'
        ? (await store.profile(fish, withBudget: false))['epoch']
        : null;
    final started = clock();
    final data = normal
        ? await client.look(
            token,
            topic,
            near: near,
            verb: verb,
            filters: filters,
          )
        : topic == '相册'
        ? await _readIslandAlbum(fish, token)
        : topic == '回执'
        ? await _readIslandReceipts(fish, token)
        : await client.ownerRead(token, topic, filters);
    await _require(nonce, enabled: true);
    _checkQueryBinding(data, fish);
    if (walletEpoch is int && data['ok'] != false && data['_staleRead'] != true) {
      await _cacheWallet(fish, walletEpoch, started, data, null);
    }
    return normal
        ? IslandReading().page(data, {...filters, 'topic': topic}, owner: true)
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
    if (settings['ok'] == false || prefs is! Map || prefs['paused'] != false) {
      return '未核实岛服当前允许操作，本次没有发送。';
    }
    final message = kind == 'phone'
        ? IslandOwnerRequest.message(userText)
        : null;
    final quoted = message?.quote ?? IslandOwnerRequest.publicQuote(userText);
    if (message != null &&
        message.body.isNotEmpty &&
        !IslandRelay.validBody(message.body, args['text'])) {
      return '还没核实要传达的意思，没给岛上的朋友发消息。';
    }
    final limit = kind == 'post'
        ? 80
        : kind == 'phone' || kind == 'meet'
        ? 60
        : 40;
    if (quoted.runes.length > limit) return '原文超过了岛上长度限制，这次没有发送。';
    final text = _islandPublicText(
      quoted.isNotEmpty ? quoted : args['text'],
      limit,
    );
    if (kind != 'like' && kind != 'cancel_meet' && text.isEmpty)
      return '要发送的文字还需确认，本次未发送。';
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
    int? meetingTime;
    if (kind == 'cancel_meet') {
      if (prefs['phone'] == false) return '岛上小手机已经关闭，本次没有取消。';
      final target = IslandOwnerRequest.cancelTarget(userText);
      final page = await client.read(IslandRead.phone, token);
      _checkQueryBinding(page, fish, fresh: true);
      final meetings = page['meets'];
      if (target == null ||
          meetings is! List ||
          page['on'] == false ||
          page['ok'] == false ||
          args.keys.any((k) => k != 'kind' && k != 'to') ||
          args['to'] is! String) {
        return '未核实要取消的见面，本次没有取消。';
      }
      // The model never supplies a meeting ID. Match only active meetings
      // involving this fish, never arbitrary IDs mentioned in a DM.
      final matches = <({String peer, String id, int at, String name})>[];
      for (final m in meetings.whereType<Map>()) {
        final id = m['meet_id'],
            from = m['from'],
            to = m['to'],
            who = m['with'];
        final at = islandEpoch(m['due'] ?? m['at']);
        final name = who is Map ? who['name'] : who;
        final peer = from == fish
            ? to
            : to == fish
            ? from
            : null;
        if (m['state'] != 'accepted' ||
            id is! String ||
            peer is! String ||
            peer.isEmpty ||
            peer == fish ||
            at == null ||
            at <= clock().millisecondsSinceEpoch ||
            who is Map && who['fish_id'] != null && who['fish_id'] != peer)
          continue;
        if (name == target || peer == target)
          matches.add((
            peer: peer,
            id: id,
            at: at,
            name: name is String ? name : '',
          ));
      }
      if (matches.length != 1 ||
          matches.single.id.isEmpty ||
          !{matches.single.peer, matches.single.name}.contains(args['to']) ||
          (args['to'] as String).isEmpty ||
          meetings
                  .whereType<Map>()
                  .where((m) => m['meet_id'] == matches.single.id)
                  .length !=
              1) {
        return '找不到唯一、还没开始的已约见面。请核实对方和约定，本次没有取消。';
      }
      meetingTime = matches.single.at;
      command['do'] = 'phone';
      command['to'] = matches.single.peer;
      command['cancel_meet'] = matches.single.id;
    } else if (kind == 'phone' || kind == 'meet') {
      if (prefs['phone'] == false) return '岛上私信已经关闭。';
      final target = IslandTurnPolicy.word(args['to'], 128);
      if (target.isEmpty) return '需要一个明确的岛上朋友名字。';
      final friends = await client.read(IslandRead.bonds, token);
      _checkQueryBinding(friends, fish, fresh: true);
      final observed = <String>{};
      final direct = _addresses(kind, userText, target);
      List<IslandContact> peers(
        Map phone, [
        Iterable<Map> encounters = const [],
      ]) => islandContacts(
        feed: const {},
        phone: phone,
        friends: friends,
        encounters: encounters,
        selfId: fish,
        selfName: status['name'] as String,
        addressedId: direct ? target : null,
        observed: observed,
      );
      var people = peers(const {});
      final friend = _socialRecipient(people, target, userText, kind);
      if (!observed.contains(target) ||
          friend != null && await islandPhoneCooling(fish, friend.id)) {
        if (await cancelled()) return '社交请求已取消。';
        final phone = await client.read(IslandRead.phone, token);
        _checkQueryBinding(phone, fish, fresh: true);
        if (phone['on'] == false) return '岛上私信已经关闭。';
        // An incomplete list of DM threads must not hide a name conflict in
        // the directory. Only look up visits for an explicitly named target.
        people = peers(phone);
        if (direct && !observed.contains(target) && !await cancelled()) {
          final encounters = await islandVisitContacts(fish, token, target);
          people = peers(phone, encounters);
        }
        await _refreshPhoneLimit(
          fish, people.where((p) => p.name == target || p.id == target),
        );
      }
      final peer = _socialRecipient(people, target, userText, kind);
      if (peer == null || peer.kind != 'phone' || peer.id.isEmpty) {
        return '我还没核实是哪一位朋友，没有发送。请说完整的岛上名字或鱼号。';
      }
      if (await islandPhoneCooling(fish, peer.id))
        return '对方尚未回应，岛服要求稍后再发。本轮没有发送。';
      command['do'] = 'phone';
      command['to'] = peer.id;
      if (kind == 'meet') {
        final meeting = args['meet'] is Map ? args['meet'] as Map : args;
        final place = _islandPublicText(meeting['place'], 40),
            what = _islandPublicText(meeting['what'] ?? '逛逛', 20);
        if (place.isEmpty ||
            !IslandOwnerRequest.placeMatches(
              place,
              userText,
              invitation: true,
            ) ||
            what.isEmpty ||
            // The invitation does not order a photo, meal or other item.
            // Only forward the four official invitation fields.
            (args['meet'] is Map &&
                meeting.keys.any(
                  (key) =>
                      !const {'place', 'what', 'at', 'in_hours'}.contains(key),
                )) ||
            (args.containsKey('meet') &&
                (args['meet'] is! Map ||
                    args.containsKey('at') ||
                    args.containsKey('in_hours'))) ||
            !IslandTimeRequest.matchesMeeting(userText, meeting, clock())) {
          return '约朋友要先确定活动、见面地点和时间，本次还没有发出邀请。';
        }
        command['meet'] = {
          'place': place,
          'what': what,
          if (meeting.containsKey('at'))
            'at': meeting['at']
          else
            'in_hours': meeting['in_hours'],
        };
      }
    } else if (kind != 'post') {
      Future<Map> section(String key) async {
        final raw = await client.ownerRead(token, '鲸遇', {'section': key});
        _checkQueryBinding(raw, fish, fresh: true);
        return islandSocialSection(raw, key);
      }

      if (kind == 'hi') {
        final target = args['to'];
        if (target is! String || target.isEmpty) return '请告诉我完整的岛上名字，本次未发送。';
        final feed = await section('messages');
        if (await cancelled()) return '社交请求已取消。';
        final people = await section('people');
        if (people['ok'] == false || feed['ok'] == false) {
          return '鲸遇分栏暂时无法核实，本次未发送。';
        }
        final contacts = islandContacts(
          feed: feed,
          extraFeeds: [people],
          phone: const {},
          friends: const {},
          selfId: fish,
          selfName: status['name'] as String,
        );
        final contact = _socialRecipient(contacts, target, userText, kind);
        if (contact == null || contact.kind != 'hi') {
          return '没在最新的鲸遇里找到对应鱼，本次未发送。请核对完整名字。';
        }
        command['to'] = contact.name;
      } else {
        final key = _socialPost(
          await section('feed'),
          args,
          IslandOwnerRequest.directive(userText),
        );
        if (key == null) return '没在最新的鲸遇里核实对应动态，本次未发送。';
        command['post'] = key;
      }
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
      final cooling =
          (kind == 'phone' || kind == 'meet') &&
          await islandPhoneCooling(fish, command['to'] as String);
      final latest = await store.profile(fish);
      if (!_authorizedSocial(kind, userText) ||
          latest['epoch'] != epoch ||
          latest['autonomous'] != true ||
          !await activeBinding(nonce) ||
          await cancelled()) {
        state = '已取消';
        result = '社交请求已取消。';
      } else if (cooling) {
        state = '已取消';
        result = '对方尚未回应，岛服要求稍后再发。本轮没有发送。';
      } else if (kind == 'meet' &&
          !IslandTimeRequest.matchesMeeting(
            userText,
            command['meet'] as Map,
            clock(),
          )) {
        state = '已取消';
        result = '见面时间已经变化，暂未发出邀请。';
      } else if (meetingTime != null &&
          meetingTime <= clock().millisecondsSinceEpoch) {
        state = '已取消';
        result = '约见时间已到，未发出取消请求。';
      } else {
        final sentAt = clock().millisecondsSinceEpoch;
        final data = await client.freeSocial(token, command, ref);
        _checkQueryBinding(data, fish, fresh: true);
        if ((kind == 'phone' || kind == 'meet') && await activeBinding(nonce)) {
          await rememberIslandPhoneCooldown(
            fish,
            command['to'] as String,
            data,
            sentAt: sentAt,
          );
        }
        final receipts = data['receipts'];
        final individual = receipts is List
            ? receipts.whereType<Map>().firstOrNull
            : null;
        final ack = individual ?? data;
        if (_conflictingSocialReceipt(data, command, ref, kind)) {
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
          if (kind == 'cancel_meet' && outcome == 'cancelled') {
            state = '已取消';
            result =
                '岛服确认已取消与${IslandOwnerRequest.cancelTarget(userText)}的这次约见。';
          } else if (kind == 'meet' && outcome == 'sent') {
            result = '岛服确认已发出私信，见面邀请尚未确认。先查看约定，不重复发送。';
          } else if (kind == 'meet' && outcome.startsWith('sent:')) {
            state = '未办成';
            result =
                '私信发出去了，但没有约成。${islandText(_queryFields(data['meet_reason']), 60)}';
          } else if (kind != 'meet' || outcome == 'meet') {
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
      // A chat message belongs to one owner action even after switching fish.
      // Keep old rows intact; pre-v10 databases can already contain duplicates.
      await tx.delete(
        'island_private_effects',
        where: 'at<?',
        whereArgs: [now - 7 * 86400000],
      );
      final n = await tx.rawUpdate(
        '''
        INSERT OR IGNORE INTO island_private_effects(fish,message,family,at)
        SELECT ?,?,?,? FROM fish WHERE id=? AND epoch=? AND enabled=1
        AND NOT EXISTS (SELECT 1 FROM island_private_effects WHERE message=?)
        ''',
        [b['id'], message, family, now, b['id'], epoch, message],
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
    if (!await sameIslandOwner(nonce, epoch)) {
      throw const IslandError('岛上绑定或设置发生变化。');
    }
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
        if (ago == null || ago < 0 || ago > 6) {
          throw const IslandError('本机行程只查最近七天。');
        }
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
        if (status['id'] != b['id'] || status['stale'] == true ||
            raw['ok'] == false || !_mediaCny(raw)) {
          throw const IslandError('还无法核实当前余额。');
        }
        final profile = await store.profile(b['id'] as String, at: clock());
        // Only the status request above was live. The shared wallet and
        // exchange quote come from the last verified local observation.
        final synced = profile['coinBalanceAt'] ?? profile['synced'];
        final oldBalance = profile['coinWalletStale'] == true;
        final used = IslandService.verifiedUsage(profile, clock());
        final cents = profile['cents'];
        final remaining = profile['localLeftMicros'];
        final pending = profile['coinPending'];
        final cap = profile['websiteDayCents'];
        String value(String key) => islandAmount(profile[key]);
        final dayRate = value('coinRateDay'), quote = value('coinRate');
        final tracked = dayRate.isNotEmpty || value('coinBalance').isNotEmpty ||
            (islandMicros(value('coinSpent')) ?? 0) > 0 || pending is int && pending > 0;
        final piggy = islandAmount(status['piggy']);
        final bill = islandAmount(status['spent']);
        return jsonEncode({
          '已核验岛服状态': {
            if (piggy.isNotEmpty) 'piggy（饭票余额，元）': piggy,
            if (bill.isNotEmpty) '岛服今日账单（元，可能含手动兑换）': bill,
          },
          '共享钱包（上次同步，非实时）': {
            if (!oldBalance && synced is int && synced > 0)
              '北京时间': DateTime.fromMillisecondsSinceEpoch(synced, isUtc: true)
                  .add(const Duration(hours: 8)).toString().substring(0, 16),
            if (value('coinBalance').isNotEmpty)
              (oldBalance ? '鲸币余额（旧记录，本次未核实）' : '鲸币余额'): value('coinBalance')
            else
              '鲸币余额': '待核实',
            if ((islandMicros(quote) ?? 0) > 0) '兑换所报价（元/鲸币）': quote,
            if (cap is int && cap >= 0) '官网日限（元）': islandYuan(cap),
          },
          '本机今日额度（北京时间零点重置）': {
            if (cents is int && cents >= 0) '每日预算（元）': islandYuan(cents),
            if ((islandMicros(dayRate) ?? 0) > 0) '当日换算价（元/鲸币）': dayRate,
            if (profile['coinRateEstimated'] == true)
              '暂按上次核实的换算价估算（元/鲸币）': value('coinRateEstimate'),
            if (value('coinLimit').isNotEmpty) '额度（鲸币）': value('coinLimit'),
            '已用（鲸币）': used.isEmpty ? '待核实' : used,
            if (value('coinLeft').isNotEmpty) '剩余（鲸币）': value('coinLeft'),
            if (tracked && remaining is int && remaining >= 0)
              '剩余额度（元）': (remaining / 1000000).toStringAsFixed(6).replaceFirst(RegExp(r'0{1,4}$'), ''),
            if (tracked && pending is int && pending >= 0) '待核对笔数': pending,
            if (tracked && profile['canSpend'] is bool) '本机是否仍有付费额度': profile['canSpend'],
          },
          '换算规则': '鲸币按当日换算价与直接用饭票支付的活动共用本机预算。换币本身不计消费，补兑不重复计费。'
              '钱包余额与本机剩余额度不同，官网另行限额。未报价的普通活动最后一笔可能超限。缺失数字未核实。',
          if (profile['quotas'] is Map)
            '每周次数上限': {
              for (final kind in islandQuotas.keys)
                if (profile['quotas'][kind] is int) kind: profile['quotas'][kind],
            },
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
      if (!await sameIslandOwner(nonce, epoch)) {
        throw const IslandError('岛上绑定或设置发生变化。');
      }
      cache.missing.remove(section);
      if (const {'战绩', '一周', '礼物'}.contains(op) && !value.startsWith('岛服缓存')) {
        cache.short.removeWhere(
          (_, entry) => now.difference(entry.at) >= const Duration(minutes: 1),
        );
        if (cache.short.length >= 16) {
          cache.short.remove(cache.short.keys.first);
        }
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
