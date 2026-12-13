/// Only the owner's current imperative can authorize an external change.
/// A message body has its own tense, question marks and addressees.
abstract final class IslandOwnerRequest {
  // A fronted object can separate the negation from the actual operation:
  // “别把给阿鲸的回复取消了”. Do not read over the next clause.
  static bool preservesOrder(String text) => RegExp(
    r'(?:别|不要|不必|不用|无需|不需(?:要)?|不想|不许|不能|没让|没有让|不是让|并非要|禁止)'
    r'[^，,。！!？?；;]{0,60}?(?:取消|撤回|撤销|撤掉|作废|暂缓|暂停|停止|结束|延长|延期|加时|续时)',
  ).hasMatch(text.replaceAll(RegExp(r'\s+'), ''));

  static const _lead =
      r'^(?:(?:小鲸鱼|鱼缸岛|鲸鱼岛|岛上|鲸遇|小手机|在|用|到|去|上|请|麻烦|帮我|替我|帮忙|你|现在|马上|立即|直接|就|先|那|好|的|[\s，,：:]){0,24})';
  static const _messageKind = r'(?:一?[个条封]|一下)?(?:私信|消息)';
  static const _recipient = r'([^，,。！？!?；;：“”「」"\r\n]{1,64}?)';
  static final _send = RegExp(
    '$_lead'
    '(?:(?:给|向)$_recipient(?:发(?:送)?|回(?:复)?)(?:$_messageKind|'
    r'(?:一?句)(?=[，,\s：:「“"]|$))|'
    '(?:发(?:送)?$_messageKind给|私信给?|回复)$_recipient)'
    r'(?:吧|呀|啊|哦|啦|一下)?'
    r'(?=[\s，,。；;！!：:「“"]|就说|说|告诉|问|内容|(?:帮我|替我)?转(?:告|达)|$)',
  );
  static final _island = RegExp('鱼缸岛|鲸鱼岛|岛上|岛里|鲸遇|小手机');
  static final _literal = RegExp(r'“[^“”]+”|「[^「」]+」|"[^"]+"');
  static final _quotation = RegExp(
    r'^(?:“([^“”]+)”|「([^「」]+)」|"([^"]+)")[。!！\s]*$',
  );
  static final _bodyStart = RegExp(
    r'^[，,\s]*(?:(?:就说|说|内容(?:是|为)?|告诉[他她它]?|(?:帮我|替我)?转(?:告|达)(?:给)?[他她它]?|问(?:一下|问)?[他她它]?)\s*[：:]?|[：:]|(?=[「“"]))',
  );

  // The command may follow a description of a completed encounter. Only an
  // independent, final imperative is eligible. Do not reinterpret a request
  // for a draft, a quoted speaker, a delay, or a conditional as background.
  static final _backgroundVeto = RegExp(
    r'假如|假设|如果|比如|举例|例如|要是|演示|模拟|测试一下|假装|复述|转述|翻译|引用|举个例|打个比方|只是问|'
    r'说过?$|写道$|发来的文字|转告$|转达$|原文|如下|叫我|让我|要我|禁止|不让|'
    r'([他她它谁你我]|朋友|群友|有人|对方|小鲸鱼)(说|写道|让我|要我|叫我|要求|建议)|'
    r'说的是|原话|示例|指令|拟稿|起草|草稿|前提|先别|不发|暂不|别发|不要|不许|请勿|'
    r'等会|稍后|之后再|回头再|改天|明天|明早|明晚|下次|晚点|后天|下周|分钟后|小时后|'
    r'取消|撤回|不是让|没让|没有让|现在不|先不|不着急|QQ|微信|群里|短信|私聊|'
    r'[？?：“”「」『』"：:]',
    caseSensitive: false,
  );
  static final _backgroundEvent = RegExp(
    r'刚才|之前|刚刚|先前|刚|今天|早上|昨[天晚]|上午|下午|上次|那会儿|的时候|'
    r'打招呼|招呼了|来访|串门|遇到|认识了|见过|没能|没回|没发出|拦截|故障|已经|收到|发来|给你发|查一下|看一下',
  );
  static String _messageLine(String raw) {
    final text = raw.trim();
    if (text.length > 2000 ||
        !RegExp('私信|消息|回复|发一?句|回一?句').hasMatch(text) ||
        _send.hasMatch(text)) {
      return text;
    }
    for (final sep in RegExp(r'[。！!；;，,\n]+').allMatches(text)) {
      final rest = text
          .substring(sep.end)
          .trimLeft()
          .replaceFirst(RegExp(r'^(?:然后|接着|再)(?=给|向|回复|私信)'), '');
      if (!_send.hasMatch(rest)) continue;
      final before = text.substring(0, sep.start).trim();
      if (!_backgroundEvent.hasMatch(before) ||
          _backgroundVeto.hasMatch(before) ||
          _restrict.hasMatch(before) ||
          _inquiry.hasMatch(before)) {
        return text;
      }
      return _island.hasMatch(before) &&
              !_island.hasMatch(_send.firstMatch(rest)![0]!)
          ? '鱼缸岛，$rest'
          : rest;
    }
    return text;
  }

  // Stopping a draft in this turn does not revoke an older instruction
  // for the same friend. A pending reply must be identified separately.
  static bool stopsDraft(String text) {
    text = _messageLine(text);
    final send = _send.firstMatch(text);
    return send != null &&
        !RegExp('委托|预约|待发|之前|先前|刚才|这条|那条|上次').hasMatch(send[0]!) &&
        RegExp(
          r'^(?:[，,。！!；;\s]+)(?:先别|先不|暂时别|暂时不)发',
        ).hasMatch(text.substring(send.end));
  }

  static ({String directive, String quote, String body})? message(String raw) {
    final text = _messageLine(raw);
    final send = _send.firstMatch(text);
    if (send == null) return null;
    final directive = text.substring(0, send.end);
    var suffix = text.substring(send.end).trim();
    if (suffix.isEmpty || RegExp(r'^[。！!吧呀啊\s]+$').hasMatch(suffix)) {
      return (directive: directive, quote: '', body: '');
    }
    final body = _bodyStart.firstMatch(suffix);
    if (body == null) return null;
    suffix = suffix.substring(body.end).trim();
    if (suffix.isEmpty || suffix.length > 300) return null;
    final quoted = _quotation.firstMatch(suffix);
    if (quoted != null) {
      final value = (quoted[1] ?? quoted[2] ?? quoted[3]!).trim();
      if (value.isEmpty) return null;
      return (directive: directive, body: '', quote: value);
    }
    // Without a complete literal a restriction can still be addressed to
    // the app. Do not discard it as part of a proposed outgoing message.
    if (RegExp(
      r'[「」“”"]|[；;\n]|[。！!？?].+|别发|不发|不要|先别|再发|等我|先问我|先给我|不许|草稿|先写|改天再|暂停|取消|确认后|不需要|算了|能不能发|转发|别回|暂缓|先看|先拟|稍后发|之后发|明天发|再决定',
    ).hasMatch(suffix)) {
      return null;
    }
    return (directive: directive, body: suffix, quote: '');
  }

  // A proposed recipient never comes from a mention inside the message.
  static String? phoneTarget(String text) {
    final parsed = message(text);
    if (parsed == null) return null;
    final match = _send.firstMatch(parsed.directive)!;
    var who = (match[1] ?? match[2]!).trim();
    if (match[2] != null && parsed.directive.contains('回复')) {
      who = who.replaceFirst(RegExp('的?$_messageKind\$'), '').trim();
    }
    who = who.replaceFirst(RegExp(r'^(?:朋友|昵称|名字|鱼号)?\s*@?'), '').trim();
    if (who.isEmpty || RegExp(r'各自?$|分别$|[、，,；;]').hasMatch(who)) return null;
    return who;
  }

  // Only split an explicitly addressed batch with a literal for every
  // recipient. Separators inside quotes cannot start a second instruction.
  static List<({String to, String command})> phoneBatch(String text) {
    if (text.length > 2000 ||
        !RegExp(r'[“「"]').hasMatch(text) ||
        !RegExp('私信|消息|回复').hasMatch(text)) {
      return const [];
    }
    final masked = text.replaceAllMapped(_literal, (m) => '□' * m[0]!.length);
    // 分别发 is a distributive verb, not the negation 别发.
    final scope = masked.replaceAll('分别发', '各发');
    if (RegExp(r'[“”「」"]|不对|改成|改发|改给|换成|换个|换人|别发|取消|算了').hasMatch(scope) ||
        _restrict.hasMatch(scope) ||
        _inquiry.hasMatch(scope)) {
      return const [];
    }
    final split = RegExp(
      r'[。！!；;，,\n]+\s*(?:然后|接着|之后)?(?:再|也|还)?(?=(?:给|向|请给|回复|私信|发私信给))',
    );
    final parts = <String>[];
    var start = 0;
    for (final m in split.allMatches(masked)) {
      if (!masked.substring(start, m.start).contains('□')) continue;
      parts.add(text.substring(start, m.start));
      start = m.end;
    }
    parts.add(text.substring(start));
    final result = <({String to, String command})>[];
    final names = <String>{};
    for (final part in parts) {
      final dm = message(part);
      if (dm == null ||
          dm.quote.isEmpty ||
          dm.quote.contains(RegExp(r'[“”]'))) {
        return const [];
      }
      final cmd = dm.directive.replaceFirst(RegExp(_lead), '');
      final group = RegExp(
        r'^(?:给|向)(.+?)(?:各自?|分别)(?:发(?:送)?|回(?:复)?)(?:一?[个条封]|一下)?(?:私信|消息)[吧呀啊啦哦]?$',
      ).firstMatch(cmd);
      final targets = group == null
          ? [phoneTarget(part) ?? '']
          : group[1]!.split(RegExp(r'(?:、|和|以及|与|还有)'));
      for (final name in targets) {
        final who = name.trim();
        if (who.isEmpty ||
            !names.add(who) ||
            RegExp(r'[，,。；;！!？?、\n]').hasMatch(who)) {
          return const [];
        }
        final command = '鱼缸岛，给$who发私信，就说“${dm.quote}”';
        if (phoneTarget(command) != who) return const [];
        result.add((to: who, command: command));
      }
    }
    return result.length > 1 ? result : const [];
  }

  static final _post = RegExp(
    r'^(?:发(?:布|送)?|更(?:新)?|晒)(?:一?[个条篇]|一下)?(?:鲸遇(?:动态)?|动态|朋友圈)(?![的是]|里)',
  );
  static final _comment = RegExp(
    r'^(?:(?:给|对|为|把|在).{1,64}?)?(?:评论|留个言|留言|回复.{0,24}动态)',
  );

  // Extract only a complete, terminal public message. Neither an isolated
  // quotation nor an explanation about a draft is authority to publish.
  static ({String directive, String quote, String kind})? publication(
    String text,
  ) {
    final command = text.trim().replaceFirst(RegExp(_lead), '');
    final post = _post.firstMatch(command);
    if (post == null && !_comment.hasMatch(command)) return null;
    final literal = RegExp(
      r'(?:“([^“”]+)”|「([^「」]+)」|"([^"]+)")[。!！\s]*$',
    ).firstMatch(command);
    final exact = literal == null
        ? RegExp(
            r'(?:只写|只发|就说|写上|原样(?:写|发|发布)|原文(?:是|为)|(?:内容|配文)(?:是|为))\s*[：:]?\s*([^，,。！？!?；;“”「」"\n]+)[。!！\s]*$',
          ).firstMatch(command)
        : null;
    if (literal == null && exact == null) return null;
    final header = command.substring(0, (literal ?? exact!).start);
    final quote =
        (literal == null ? exact![1]! : literal[1] ?? literal[2] ?? literal[3]!)
            .trim();
    if (quote.isEmpty) return null;
    if (literal == null &&
        (_restrict.hasMatch(quote) ||
            _inquiry.hasMatch(quote) ||
            RegExp(r'什么|哪些|为什么|可见|还是|是否|功能|能否|谁能|[吗么呢]$').hasMatch(quote))) {
      return null;
    }
    if (post != null &&
        (!header.startsWith(post[0]!) ||
            !RegExp(
              r'^[，,：:\s]*(?:就|只|原样|直接)?(?:发|发布|写上?|说|内容(?:是|为)?|配文(?:是|为)?)?[，,：:\s]*$',
            ).hasMatch(header.substring(post.end)))) {
      return null;
    }
    if (post == null && !_comment.hasMatch(header)) return null;
    return (
      directive: header,
      quote: quote,
      kind: post == null ? 'say' : 'post',
    );
  }

  static String publicQuote(String text) => publication(text)?.quote ?? '';
  static String directive(String text) =>
      message(text)?.directive ?? publication(text)?.directive ?? text;

  // Routing sees the owner's action, never a trigger inside an explicit
  // message. Keep the leading island marker for an otherwise standalone post.
  static String actionText(String text) {
    if (phoneBatch(text).isNotEmpty) {
      return text
          .replaceAllMapped(_literal, (_) => '〔正文〕')
          .replaceAll('分别发', '各发');
    }
    text = text.replaceAll(RegExp('《[^《》]*》'), '《作品》');
    final dm = message(text);
    if (dm != null) return dm.directive;
    final pub = publication(text);
    if (pub != null) {
      final start = text.indexOf(pub.directive);
      return start >= 0
          ? text.substring(0, start + pub.directive.length)
          : pub.directive;
    }
    if (!RegExp(r'[“「"]').hasMatch(text)) return text;
    final prefix = text.split(RegExp(r'[“「"]')).first;
    if (!RegExp(
      r'送|赠|祝福|贺卡|日报|聚会|组局|出游|合影|鲸遇|动态|发言|留言|点歌|点首|约稿|配文|照片|拍照|画铺|评论|私信|回复',
    ).hasMatch(prefix)) {
      return text;
    }
    return text.replaceAll(_literal, '〔正文〕');
  }

  // A later correction, request for review, or restriction on disclosure
  // belongs to the owner. Don't hide it by splitting off the message body.
  static final _restrict = RegExp(
    r'把把关|把关|再决定|(?:写完|发(?:送)?之前|发前|写好|等会儿?|先)(?:了|后)?(?:再)?(?:发给|给|让)我(?:看|审|确认|过目|听)|'
    r'先不急|先缓缓|先缓一缓|放一放|先等等|算了|作罢|作废|等一下|再等等|等一等|停一下|打住|反悔|等我|暂时不|暂缓|先不(?:要|用|发|点|拍|约|下单|执行)|'
    r'(?:^|[，,。；;！!])(?:啊|哦|噢|诶|呃)?(?:不对|错了|说错了|不[，,。；;！!]|还是别|不是[给发]|我说错)|改(?:成|为|给|发给|约|送给)|换(?:成|为|个人|一个人)|另一个人|改主意|'
    r'(?:别|不要|不许|禁止|不能|不准|不想|不可以|不用|不该|不该让|没让|不希望|不方便|不适合|避免)(?:再|给|向|和|对|跟|让|把|在|去|跟她|跟他|公开|透露|发给|告诉|提及|提到|说|提|发|外传|传|转述|泄露|讲|分享|转发|写|公布|带话|让人知道)|'
    r'保密|私密|这是秘密|仅限你|只有你知道|只告诉你|你知道就好|不外传|不公开|别让.{0,12}知道|不能透露|'
    r'先.{0,8}(?:问(?:过|一下)?我|给我(?:看|审|过目|听)|让我(?:看|审|确认|过目|同意|听)|确认一下|征求|过目|核对|审核|审稿|看看怎么|报(?:个|一下)?价|告[诉知]我|跟我说|给我说)|'
    r'(?:需要?|必须|得|要|应|等|待|经|经过|征得|取得|请|让|向)(?:先|经过|经|得到|征得|取得|让)?我(?:的|先)?(?:同意|批准|允许|许可|审核|确认|授权|点头|过目)|'
    r'问(?:过|一下)?我(?:再|同|愿|允|可|要|后)|审稿|预览|过目|草稿|先拟|先写|先讨论|先商量|先看看|先想想|怎么写|如何写|会写什么|会怎么说|会怎么发',
  );
  static final _inquiry = RegExp(
    r'要注意什么|怎么收费|收不收费|花不花钱|贵不贵|要不要钱|要钱不|花钱不|收费不|扣不扣|花不花|付不付|免不免费|能不能|可不可以|算不算|'
    r'(?:要|得|需|会|能|可以|用)(?:不|什么|哪些|多长|多久|多少钱|几块|几个|多少|花[费多]|花钱|收费|付钱|扣钱|支付|消耗|付费|饭票|鲸币)|'
    r'(?:需要|具备|满足|限制|有)(?:什么|哪些)(?:条件|限制|要求|资格|规定|费用|开销|流程)|收费标准|报价|价钱|价位|问价|'
    r'(?:挺|很|好|太|有点|真|特别|比较)贵|是免费|是否免费|问一下|请问|打听|能带.{0,6}不[。！!]*$',
  );

  static bool blocked(String request) {
    final line = request.trim().replaceAll(RegExp('《[^《》]*》'), '曲名');
    // The whole batch was checked before splitting. A singular message
    // parser would mistake 分别发 for 别发, or reject the second clause.
    if (phoneBatch(line).isNotEmpty) return false;
    final dm = message(line);
    final pub = publication(line);
    final header = dm?.directive ?? pub?.directive ?? actionText(line);
    final scope = header.replaceAll(RegExp(r'\s+'), '');
    if (_restrict.hasMatch(scope) || _inquiry.hasMatch(scope)) return true;
    // A recognized send followed by an unparsed clause is not permission
    // to invent a body. message() already accepts a bare send with particles.
    if (dm == null && _send.hasMatch(_messageLine(line))) return true;
    if (dm != null &&
        dm.body.isNotEmpty &&
        _restrict.hasMatch(dm.body.replaceAll(RegExp(r'\s+'), ''))) {
      return true;
    }
    if (pub == null &&
        dm == null &&
        RegExp(
          r'[“”「」"]|只写|只发|就说|写上|原样(?:发布|写|发)|(?:内容|配文|原文)(?:是|为)',
        ).hasMatch(scope) &&
        (_post.hasMatch(scope.replaceFirst(RegExp(_lead), '')) ||
            _comment.hasMatch(scope.replaceFirst(RegExp(_lead), '')))) {
      return true;
    }
    return false;
  }

  // Do not expand a request to post, comment or like from an incidental
  // mention of a post, a history query, or an action by somebody else.
  static bool publicWrite(String kind, String text) {
    final words = text.trim().replaceFirst(RegExp(_lead), '');
    if (RegExp(
      '草稿|先拟|先写|准备|计划|举例|[？?]|[吗呢][。！! ]*\$|历史|记录|回顾|看过|看到|先告诉|之前|昨天|刚才|查查|查询|查下|查一下|先说|看看|看一下|发过|发了|发的|已经|有没|会不会|要不要|讨论|考虑|还没|等我|再决定|取消|算了|不发|不准|先不|先别|不必|别发|曾经|打算|你觉得|有没有|怎么|问问|能否|评论区|有哪些|什么内容',
    ).hasMatch(words)) {
      return false;
    }
    return switch (kind) {
      'post' => _post.hasMatch(words),
      'like' => RegExp(
        r'^(?:(?:给|对|为|把|帮|在).{1,64}?)?(?:点赞|点个赞|点一下赞|赞一下|赞一个|点个赞吧)(?:[啦呀啊吧哦。！!\s]*$|给)',
      ).hasMatch(words),
      'say' => _comment.hasMatch(words),
      _ => false,
    };
  }

  // A self-directed snack is an activity goal. Match the complete owner
  // turn, never just a quoted order or a recipient in another clause.
  static const _food =
      r'奶茶|咖啡|拿铁|果汁|饮料|热巧克力|红茶|绿茶|茶|水|冰淇淋|冰激凌|雪糕|甜点|甜品|蛋糕|小吃|零食|点心|面包|可颂|饼干|早餐|早饭|午餐|午饭|晚餐|晚饭|夜宵|饭|拉面|鱼面|面条|汉堡|薯条';
  static final _snack = RegExp(
    r'^(?:小鲸鱼[，,]?)?(?:请|你|现在|先|去|在|到|上){0,5}(?:鱼缸岛上?|鲸鱼岛上?|岛上|岛里|岛内|上岛)[，,]?'
    r'(?:你|请|现在|快|赶紧|那就|去|给你?自己|自己|在?预算内){0,6}'
    r'(吃一点东西|吃点东西|(?:买|吃|喝|点)(?:一?(?:杯|份|碗|个|瓶|块|顿|包|点|些))?(?:热的?|冰的?)?(?:好吃的|吃的|喝的|'
    '$_food'
    r'))(?:喝|吃)?[吧啊呀哦啦]?(?:[，,。]?(?:不用省钱|花钱也行|预算内就行))?[。！!]*$',
  );
  static String? snack(String text) =>
      _snack.firstMatch(text.replaceAll(RegExp(r'\s+'), ''))?[1];
  static final _foodOrder = RegExp('(?:买|点|吃|喝).{0,6}(?:$_food)');

  static final _movement = RegExp(
    r'^(?:(?:好|那|行|再|请|你|麻烦|帮我|替我|自己|赶紧|快|就|现在|马上|立即|直接|先|重新|还是|可以|在|上|鱼缸岛|鲸鱼岛|小镇|岛上|岛里|岛内|试着|试试|操作一下|一下|\s){0,22})'
    r'(?:出门|出发|动身|上岛|去(?!哪|了|过|不|谁|什么)|走[去到出]|逛逛|过去[吧看逛]|赴约|打工|巡街|串门|参加|体验|玩一局|玩一下|进店|坐坐|散步)',
  );

  static String? movement(String text) {
    if (message(text) != null) return null;
    final goal = snack(text);
    if (goal != null) return goal;
    // An extra 去 must not turn a gift or a negated order into a solo trip.
    if (_foodOrder.hasMatch(text) &&
        RegExp(r'给(?!你?自己)|替|请客|代付|帮.{1,12}买|别买|不买|禁止购买').hasMatch(text)) {
      return null;
    }
    for (final part in text.split(RegExp(r'[，,。；;？?!！\n]')).reversed) {
      final s = part.trim();
      if (!_movement.hasMatch(s)) continue;
      if (RegExp(
        r'记录|历史|计划|行程单|太贵|省钱|查询|查查|查一下|有没有|的时候|出门时|之前|以后|将来|打算|.{1,12}还是.{1,10}$|怎么样|先说|想想|说说|时遇到|几次|为什么|了没|已经|是哪|什么地方|到哪了|怎么|有风险|我知道|先告诉|[吗么呢]$',
      ).hasMatch(s)) {
        return null;
      }
      return s;
    }
    return null;
  }

  static bool placeMatches(
    String place,
    String command, {
    bool invitation = false,
  }) {
    final raw = place.trim();
    if (raw.isEmpty) return false;
    final names = {
      raw,
      if (invitation)
        ...?const {
          'pier': ['码头', '海滨码头'],
          'cafe': ['咖啡馆', '咖啡厅'],
          'park': ['公园'],
          'square': ['广场'],
          'bookstore': ['书店', '旧书铺'],
          'aquarium': ['水族馆'],
          'home': ['家里', '家中'],
        }[raw],
    };
    final target = RegExp(
      r'(?:去|(?<!现)在|到|走向|前往|走进)(?!鱼缸岛|鲸鱼岛|岛上|岛里)([^，,。！!；;？?]+)',
    ).allMatches(command).lastOrNull;
    if (target == null) {
      if (invitation) {
        // A name inside a friend's handle or message body is not a venue.
        return names.any(
          (name) => RegExp(
            '(?:于|来|往|走|[，,：: ])${RegExp.escape(name)}'
            r'(?:见|一起|碰头|散步|集合|[，,。！! ]|$)',
          ).hasMatch(command),
        );
      }
      return names.any((name) => command.contains(name));
    }
    final tail = target[1]!.replaceFirst(
      RegExp(r'^(?:[「“【\s]|那家|一下|一趟|一趟儿)+'),
      '',
    );
    return names.any(
      (name) =>
          tail.startsWith(name) &&
          RegExp(
            r'^(?:$|[」”】\s啊吧呀嘛哦啦呢~～，,。！!；;？?]|见|碰头|集合|会合|玩|逛|散|一起|走|去|坐|看|聊|听|等|晒|吹|门口|附近|那里|那个|那儿|买|喝|吃|钓|参加|跨年|打工|打卡|读|一趟|转|找|约|玩|拍照|合影|点歌|半(?:个)?小时|[0-9一二三四五六七八九十])',
          ).hasMatch(tail.substring(name.length)),
    );
  }

  static final _cancel = RegExp(
    r'^(?:(?:请|现在|帮我|替我|麻烦|你|立即|把|将|在|去|鱼缸岛上?|鲸鱼岛上?|岛上|小手机|已经|之前|那个|这次|的|[，,\s]){0,18})'
    r'(?:取消掉|取消|撤销|撤回|撤掉)(?:(?:在|鱼缸岛上?|鲸鱼岛上?|岛上|之前|这次|那个|已经|约好|的|\s){0,10})(?:(?:跟|和|与)\s*)?'
    r'([^，,。!！?？；;\s]{1,45}?)(?:的)?(?:见面(?:邀请|安排|约定)?|约见|约定|会面|邀约|约会)(?:吧|了|一下)?[。！!\s]*$',
  );
  static String? cancelTarget(String text) {
    final words = text.trim().replaceFirst(
      RegExp(r'^(?:(?:鱼缸岛上?|鲸鱼岛上?|岛上|请|你|帮我|麻烦|在|[，,\s]){0,12})'),
      '',
    );
    final end = RegExp(r'(?:帮我|给我)?(?:取消|撤掉)(?:掉|了|一下)?吧?[。！!\s]*$');
    final normalized = end.hasMatch(words)
        ? '取消${words.replaceFirst(end, '').replaceFirst(RegExp(r'^(?:把|将)'), '')}'
        : words;
    if (RegExp(
      '别取消|不要|不取消|不必|不需要|不可以|不用|怎么|算了|暂时|不想|明天取消|取消了没|取消没有|是否|为什么|假如|如果|商量|[？?]',
    ).hasMatch(normalized)) {
      return null;
    }
    return _cancel.firstMatch(normalized)?[1];
  }
}
