part of 'island_service.dart';

// A public caption is a separate choice. Keep quoted words outside the
// instruction parser, but retain all subsequent negations and price limits.
final _mediaCaption = RegExp(
  r'(配文|附言|留言|赠言|祝福语|题词|场合|缘由|发(?:布)?(?:一条|条|到)?(?:鲸遇)?动态|发(?:到)?鲸遇)'
  r'\s*(?:是|为|写|写上|说)?\s*[：:]?\s*'
  r'(?:“([^“”]{1,120})”|「([^「」]{1,120})」|"([^"]{1,120})")',
);

String _withoutCaptions(String request) =>
    request.replaceAllMapped(_mediaCaption, (m) => m[1]!);

String _captionKey(String marker) => switch (marker) {
  '场合' || '缘由' => 'occasion',
  '附言' || '留言' || '赠言' || '祝福语' || '题词' => 'words',
  _ => 'post',
};

String? _requestedCaption(String request, String key) {
  final matches = _mediaCaption
      .allMatches(request)
      .where((m) => _captionKey(m[1]!) == key);
  if (matches.length > 1) throw const IslandError('有多段配文，先确认使用哪一段，未下单。');
  final m = matches.firstOrNull;
  return m == null ? null : (m[2] ?? m[3] ?? m[4]!).trim();
}

bool _photoPublication(String request) {
  final command = _withoutCaptions(request).replaceAll(RegExp(r'\s+'), '');
  return RegExp(
        r'发(?:布|送)?(?:一条|到|在|条)?(?:鲸遇(?:动态)?|动态)|公开(?:发布|分享)|晒到鲸遇',
      ).hasMatch(command) &&
      !RegExp(
        r'不发|别发|先不|不要|仅|只给|不公开|别公开|别晒|不要晒|等我|先给我|稍后|先看|不许|不用|不准|不想|不必|取消|暂缓',
      ).hasMatch(command);
}

bool _includeShopRegulars(String request) {
  final command = _withoutCaptions(request).replaceAll(RegExp(r'\s+'), '');
  return !RegExp(
        r'(?:不(?:要|让|给|向|能|可)?|别|禁止|排除|仅|只|避开|屏蔽)[^，。！？,]{0,8}熟客|熟客(?:也)?(?:不|除外|别)',
      ).hasMatch(command) &&
      RegExp(
        r'(?:也|还|再|同时|额外|一并)(?:让|给|分享给|发给)熟客|熟客(?:也|都|也都)(?:能|可以|可|要|看)|熟客可见|包括熟客',
      ).hasMatch(command);
}

/// Only the exact text explicitly designated by the current owner may be
/// exempted from a private-history echo match. Never exempt a whole order.
bool islandMediaCaptionAuthorized(
  String user,
  String kind,
  String key,
  String text,
) {
  if (text.trim().isEmpty || !islandOwnerOrdersMedia(kind, user)) return false;
  if (kind == 'song' && key == 'title') {
    return user.contains('《$text》');
  }
  if (kind == 'song' && key == 'singer') {
    return RegExp(
      '(?:歌手|演唱|原唱)[是为：: ]*${RegExp.escape(text)}(?=[，,。！!；; ]|\$)',
    ).hasMatch(user);
  }
  if (key == 'post') {
    if (!const {'photo', 'art'}.contains(kind) || !_photoPublication(user)) {
      return false;
    }
  } else if (key != 'occasion' && (key != 'words' || kind != 'song')) {
    return false;
  }
  try {
    return _requestedCaption(user, key) == text.trim();
  } on IslandError {
    return false;
  }
}

// The model's media choice alone cannot authorize an immediate purchase.
// Check the owner's own words again, including callers outside private chat.
bool islandOwnerOrdersMedia(String kind, String request) {
  final instruction = _withoutCaptions(request);
  final text = _mediaCommand(instruction).replaceAll(RegExp('《[^《》]*》'), '曲名');
  if (text.isEmpty ||
      IslandOwnerRequest.blocked(text) ||
      IslandOwnerRequest.publication(instruction) != null ||
      islandOwnerReadOnly(text) ||
      IslandOwnerRequest.message(text) != null) {
    return false;
  }
  if (RegExp(
    r'记录|订单|历史|之前|相册|相簿|查询|查看|查一?下|查查|搜一下|找回|翻出|发过|发了|有没有|能否|要不要|能不能|打算|不需要|暂缓|不可以|不应该|'
    r'(?:看看|看一看|看下|听听|想知道).{0,32}(?:拍照|拍张|照片|艺术照|点歌|画铺|定制)|'
    r'(?:拍照|照片|艺术照|点歌|画画|定制画)(?:很|真|挺|太|好|有点|值得|不错|的地方|的店|挺好|这件事|这回事|有趣|原来)|'
    r'还没决定|这件事|这回事|想知道|你觉得|感觉|看起来|别人|群里|我会|她会|他会|他想|她想|'
    r'[？?「『“"]|吗|呢|是不是|有没有|是否|怎么|怎样|为什么|多少|价格|报价|费用|功能|查一下|进度|了没|过没|没拍|'
    r'(?:别|不要|不|不是|不用|不许|没让|不要再|别再)(?:送|赠|转给|给|点给|选|替)|别(?:再|去|在|给|帮|拍|点|画|下单)|请勿|先别|先不|不(?:想|用|要|能(?!超)|许|准|必|拍|点|画|去|允许|是让)|没让|禁止|取消|'
    r'刚才|上次|之前|旧照片|拍过|拍的|点的|画的|听说|假如|假设|如果|举例|只是问|比如|转述|原话|他说|她说|'
    r'先设计|先计划|先讨论|计划一下|草稿|预览|等我|等你|等到|确认后|再决定|以后|下次|有空|改天|明[天早晚日]|后天|今晚|晚点|稍后|回头|等会|待会|一会儿|下周|周末|'
    r'(?:秒钟?|分钟?|小时|钟头|天|周|个月)(?:之|以)?后|[零一二两三四五六七八九十\d]+(?:点(?!歌|首|一首|个歌)|时|[:：]\d)',
  ).hasMatch(text)) {
    return false;
  }
  // A snapshot of a feature name or a comment about another fish is
  // insufficient. The action must start its own request clause.
  final action = RegExp(
    r'(?:^|[。！？!，,；;])(?:(?:在|去|鱼缸岛|鲸鱼岛|岛上|岛里|岛内|请你|请|你|我想让你|帮我|帮忙|麻烦|给自己|自己|咱们|现在|快|直接|马上|再|先|也|就|来|到|一起来|想要|我要|可以|小鲸鱼|[：:]){0,24})'
    r'(?:(?:按|用|选|使用|照|找|在|去|到)(?:画廊的?|摄影店|照相馆|影楼|摄影棚|拍照店|店号|方子号?|摄影店号|拍照店号|[pPrR]-)[^，,。；;！？!?]{0,30}?(?:拍|照一张)|拍|照一张|要张|来一?张|点(?:歌|首|一首|个歌)|定制|约稿|画铺|画一|画个|(?:给|为|向|和|跟|与|帮|替|找|拉上|带|邀|请|叫|去|到)[^，,；;。！？!]{1,36}(?:拍|合照|合影|点歌|点首|点一首|画|约稿|定制))',
  );
  if (!action.hasMatch(text)) return false;
  return switch (kind) {
    'photo' =>
      !RegExp('艺术照|写真').hasMatch(text) &&
          RegExp(
            '拍(?:照|一?张|一?个|普通照|合照|合影|照片|摄)|照一张|来一?张(?:照片|普通照|合照)|(?:一起|去|跟.{1,10}|和.{1,10})合[影照]',
          ).hasMatch(text) &&
          (!RegExp('发给我看|合影发').hasMatch(text) ||
              RegExp('拍[一个张]|去拍').hasMatch(text)),
    'art' => RegExp('(?:拍|来|要|照).{0,10}(?:艺术照|写真)').hasMatch(text),
    'song' => RegExp(
      r'点(?:一?首|个歌)|点歌(?=$|[，,。！!：:]|给|送|曲名|歌名|吧|呀|一下)',
    ).hasMatch(text),
    _ => RegExp('约稿|请.{0,20}画|定制.{0,6}画|画铺.{0,12}画(?:一|张|幅|个)').hasMatch(text),
  };
}

String _mediaCommand(String value) =>
    value.replaceAll(RegExp(r'\s+'), '').replaceAll(RegExp(r'[。！!~～]+$'), '');

/// The model may select from the live friend list. It cannot substitute
/// someone else for an explicit name, even when that person is also a friend.
void _checkMediaDetails(String kind, String request, Map wire, Map bonds) {
  final text = _mediaCommand(_withoutCaptions(request));
  final command = text.replaceAll(RegExp('《[^《》]*》'), '曲名');
  final friends = bonds['friends'];
  Never mismatch() => throw const IslandError('这次订单的人选、歌名或店号还没核对好，没有提交。');
  bool known(String name) =>
      friends is List &&
      friends.whereType<Map>().any(
        (f) =>
            f['friend'] != false && (f['fish_id'] == name || f['name'] == name),
      );
  String clearAffix(String phrase, RegExp affix) {
    final stripped = phrase.replaceFirst(affix, '');
    if (stripped == phrase || !known(phrase)) return stripped;
    if (known(stripped)) mismatch();
    return phrase;
  }

  String resolve(String peer) {
    final name = clearAffix(peer, RegExp(r'^(?:(?:好友|朋友|鱼号|昵称|岛上的|@))+'));
    if (name.isEmpty || friends is! List) mismatch();
    final matches = friends
        .whereType<Map>()
        .where(
          (f) =>
              f['friend'] != false &&
              (f['fish_id'] == name || f['name'] == name),
        )
        .toList();
    if (matches.length != 1 || !_mediaId(matches.single['fish_id'])) mismatch();
    return matches.single['fish_id'] as String;
  }

  if (kind == 'photo' || kind == 'art') {
    final actual = (wire['with'] as List).toSet();
    final solo = RegExp(r'单人|个人照|独照|自拍|只拍你|只拍自己|一个人|自己拍|单独拍').hasMatch(command);
    final group = RegExp(r'合影|合照|同框|双人|多人').hasMatch(command);
    if (solo && actual.isNotEmpty || group && actual.isEmpty) mismatch();
    final desired = <String>{};
    void named(String names, {bool exclude = false}) {
      names = clearAffix(names, RegExp(r'(?:去|来|一起|吧|呀|啦)$'));
      if (RegExp(r'^(?:朋友|好友|大家|谁都行|任意朋友|几个朋友|你的朋友|朋友们)$').hasMatch(names)) {
        if (exclude ? actual.isNotEmpty : actual.isEmpty) mismatch();
        return;
      }
      for (final name in names.split(RegExp('以及|[、和跟与+]'))) {
        final id = resolve(name);
        if (exclude) {
          if (actual.contains(id)) mismatch();
        } else {
          desired.add(id);
        }
      }
    }

    // A negative clause is never a source of invitees. Remove it before
    // matching positive phrases such as “叫上阿鲸” and “跟阿岚拍”.
    final exclusions = RegExp(
      r'(?:别|不|不要|不想|不要再|别再)(?:带上?|带着|叫上?|找|喊上?|拉上|邀请|和|跟|与)([^，,；;。！!]{1,84}?)(?=拍|一起|合照|合影|[，,；;。！!]|$)',
    );
    final positive = command
        .replaceAll(
          RegExp(
            r'(?:找|请|去|到|在|用|按|照)(?:摄影店号?|照相馆|拍照店号?|影楼|摄影棚|方子号?|店号)?[：:]?(?:P-[a-f0-9]{8}|R-[a-f0-9]{10})(?![a-z0-9_-])',
            caseSensitive: false,
          ),
          '',
        )
        .replaceAllMapped(exclusions, (m) {
          if (actual.isNotEmpty) named(m[1]!, exclude: true);
          return '，';
        })
        .replaceAll(RegExp('请你|请帮我|请自己|请去|请在|请给我|请(?=拍|来|照)'), '');
    final trailing = RegExp(
      r'(?:^|[，,；;。！!])(?:把|让)?([^，,；;。！!]{1,84}?)(?:也|都)?(?:带上|叫上|拉上|喊上|要在|得在|也在)(?:吧|呀|啦)?(?=[，,；;。！!]|$)',
    );
    final prefix = positive.replaceAllMapped(trailing, (m) {
      named(m[1]!);
      return '，';
    });
    final who = RegExp(
      r'(?:和|跟|与|带上|带着|拉上|找|邀请|请|叫上?|喊上)([^，,；;。！!]{1,84}?)(?=的?合照|的?合影|拍|同框|一起|[，,；;。！!]|$)',
    );
    for (final m in who.allMatches(prefix)) {
      named(m[1]!);
    }
    if (desired.isNotEmpty &&
        (actual.length != desired.length || !actual.containsAll(desired))) {
      mismatch();
    }
    return;
  }
  final target = wire['to'];
  void check(String name) {
    if (const {'主人', '我', '自己', 'owner'}.contains(name)) {
      if (kind != 'paint' || target != 'owner') mismatch();
      return;
    }
    if (RegExp(r'^(?:朋友|好友|任意朋友|谁都行|你的朋友|一个朋友|你选的人)$').hasMatch(name) &&
        RegExp('你(?:自己)?(?:选|挑|决定)|随你|任意|谁都行').hasMatch(command)) {
      if (target == 'owner') mismatch();
      return;
    }
    if (resolve(name) != target) mismatch();
  }

  if (kind == 'song') {
    final to = RegExp(
      r'(?:赠送给?|送给?|赠给?|点给|给|为|帮(?!我)|替(?!我)|(?:收歌人|对象|收件人)(?:是|为|[：:])?)([^，。；!！,;]{1,32}?)(?=点(?:一?首|歌|个歌)|唱|[，,。；;]|$)',
    );
    for (final m in to.allMatches(command)) {
      check(clearAffix(m[1]!, RegExp(r'(?:听|的|吧|呀|啦)$')));
    }
    final title = _mediaCommand(wire['title'] as String);
    final quoted = RegExp('《([^《》]+)》').allMatches(text);
    if (quoted.isNotEmpty) {
      if (quoted.length != 1 || quoted.single[1] != title) mismatch();
    } else {
      final explicit = RegExp(
        r'(?:歌名(?:是|叫|为)?|[，,。；;]点(?!歌|首|一首|个歌))[：:]?([^，,。；;！!]+)',
      ).firstMatch(text);
      final song =
          explicit ??
          RegExp(
            r'(?:点一?首|点个歌|点歌)[：:]?([^，,。；;！!]*?)(?:送给?|赠给?|给|[，,。；;！!]|$)',
          ).firstMatch(text);
      final specified = (song?[1] ?? '').replaceFirst(
        RegExp(r'(?:吧|呀|啦|一下)$'),
        '',
      );
      if (specified.isNotEmpty && specified != '歌' && specified != title) {
        mismatch();
      }
    }
    return;
  }
  for (final m in RegExp(r'(?:送给?|赠给|交给)([^，,。！!；;]+)').allMatches(command)) {
    check(clearAffix(m[1]!, RegExp(r'(?:吧|呀|啦)$')));
  }
  for (final m in RegExp(
    r'(?:给|为)([^，,。！!；;]{1,24}?)(?:定制|约稿|画一|画张|画个)',
  ).allMatches(command)) {
    check(m[1]!);
  }
  for (final m in RegExp(
    r'(?:店号|画铺号)[：:]?([A-Za-z0-9_-]+)',
  ).allMatches(command)) {
    if (m[1] != wire['venue_id']) mismatch();
  }
}

// Compare an explicit per-order ceiling to the full amount held at checkout,
// including a refundable song deposit. Never infer a price from owner text.
int? _ownerOrderLimit(String request, int? coinRate) {
  final text = _mediaCommand(
    _withoutCaptions(request),
  ).replaceAll(RegExp('《[^《》]*》'), '');
  final prefix = RegExp(
    r'(?:最多|最高|不能超过|不超过|别超过|别超|不能超|限额|预算|只花|上限|封顶|限价|至多|不得超过)(?:为|是|只|可|能|花费?|用|[：:￥¥])*',
  );
  final price = RegExp(
    r'^([0-9]+(?:\.[0-9]{1,6})?|[半零一二两三四五六七八九十])(?:元|块钱?|饭票|鲸币|毛钱?|角|分)?',
  );
  const cn = {
    '半': 0.5,
    '零': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
    '十': 10,
  };
  int? max;
  for (final m in prefix.allMatches(text)) {
    final rest = text.substring(m.end);
    final found = price.firstMatch(rest);
    if (found == null ||
        RegExp(r'^[零一二两三四五六七八九十\d.]').hasMatch(rest.substring(found.end))) {
      throw const IslandError('我还没核实这单的价格上限，没有提交。');
    }
    final number = found[1]!;
    final numeric =
        islandMicros(number) ??
        (cn[number] == null ? null : (cn[number]! * 1000000).toInt());
    if (numeric == null) throw const IslandError('未能核实你指定的价格上限，没有提交。');
    final unit = found[0]!.substring(number.length);
    if (unit == '鲸币' && coinRate == null) {
      throw const IslandError('我还没核实这笔订单的鲸币汇率，未提交。');
    }
    final value = unit == '鲸币'
        ? (BigInt.from(numeric) *
                  BigInt.from(coinRate!) ~/
                  BigInt.from(1000000))
              .toInt()
        : numeric ~/
              (unit.startsWith('毛') || unit == '角'
                  ? 10
                  : unit == '分'
                  ? 100
                  : 1);
    if (max == null || value < max) max = value;
  }
  return max;
}
