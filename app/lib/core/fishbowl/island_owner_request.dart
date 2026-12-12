/// Only the owner's current imperative can authorize an external change.
/// A message body has its own tense, question marks and addressees.
abstract final class IslandOwnerRequest {
  static const _lead =
      r'^(?:(?:鱼缸岛|鲸鱼岛|岛上|鲸遇|小手机|在|用|到|去|上|请|麻烦|帮我|替我|帮忙|你|现在|马上|立即|直接|就|先|那|好|的|[\s，,：:]){0,24})';
  static final _send = RegExp(
    '$_lead'
    r'(?:(?:给|向)[^，,。！？!?；;：“”「」]{1,36}?(?:发(?:送)?|回(?:复)?)(?:一?[个条封]|一下)?(?:私信|消息)|'
    r'(?:发(?:送)?(?:一?[个条封]|一下)?(?:私信|消息)给|私信给?|回复)[^，,。！？!?；;：“”「」]{1,36}?)'
    r'(?=[\s，,：:「“"]|就说|说|告诉|问|内容|$)',
  );

  static ({String directive, String quote})? message(String text) {
    final send = _send.firstMatch(text);
    if (send == null) return null;
    var suffix = text.substring(send.end).trim();
    if (suffix.isEmpty || RegExp(r'^[。！!吧呀啊\s]+$').hasMatch(suffix)) {
      return (directive: text, quote: '');
    }
    final body = RegExp(
      r'^[，,\s]*(?:(?:就说|说|内容(?:是|为)?|告诉[他她它]?|问(?:一下|问)?[他她它]?)\s*[：:]?|[：:]|(?=[「“"]))',
    ).firstMatch(suffix);
    if (body == null) return null;
    suffix = suffix.substring(body.end).trim();
    if (suffix.isEmpty ||
        suffix.length > 300 ||
        RegExp(
          r'别发|不发|不要|先别|再发|等我|先问我|先给我|不许|草稿|先写|改天再|暂停|取消|确认后|不需要|算了|能不能发|转发|不要发|别回|暂缓|先看|先拟|稍后发|之后发|明天发|再决定',
        ).hasMatch(suffix)) {
      return null;
    }
    final quoted = RegExp(
      r'^(?:“([^“”]+)”|「([^「」]+)」|"([^"]+)")[。!！\s]*$',
    ).firstMatch(suffix);
    if (quoted == null &&
        RegExp(r'[「」“”"]|[；;\n]|[。！!？?].+').hasMatch(suffix)) {
      return null;
    }
    return (
      directive: text.substring(0, send.end),
      quote: quoted == null
          ? ''
          : (quoted[1] ?? quoted[2] ?? quoted[3]!).trim(),
    );
  }

  static String directive(String text) => message(text)?.directive ?? text;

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
      'post' => RegExp(
        r'^(?:发(?:布|送)?|更(?:新)?|晒)(?:一?[个条篇]|一下)?(?:鲸遇(?:动态)?|动态|朋友圈)(?![的是]|里)',
      ).hasMatch(words),
      'like' => RegExp(
        r'^(?:(?:给|对|为|把|帮|在).{1,64}?)?(?:点赞|点个赞|点一下赞|赞一下|赞一个|点个赞吧)(?:[啦呀啊吧哦。！!\s]*$|给)',
      ).hasMatch(words),
      'say' => RegExp(
        r'^(?:(?:给|对|为|把|在).{1,64}?)?(?:评论|留个言|留言|回复.{0,24}动态)',
      ).hasMatch(words),
      _ => false,
    };
  }

  static final _movement = RegExp(
    r'^(?:(?:好|那|行|再|请|你|麻烦|帮我|替我|自己|赶紧|快|就|现在|马上|立即|直接|先|重新|还是|可以|在|上|鱼缸岛|鲸鱼岛|小镇|岛上|岛里|岛内|试着|试试|操作一下|一下|\s){0,22})'
    r'(?:出门|出发|动身|上岛|去(?!哪|了|过|不|谁|什么)|走[去到出]|逛逛|过去[吧看逛]|赴约|打工|巡街|串门|参加|体验|玩一局|玩一下|进店|坐坐|散步)',
  );

  static String? movement(String text) {
    if (message(text) != null) return null;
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
          'bookstore': ['书店'],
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
            r'^(?:$|[」”】\s啊吧呀嘛哦啦呢~～，,。！!；;？?]|见|碰头|集合|会合|玩|逛|散|一起|走|去|坐|看|聊|听|等|晒|吹|门口|附近|那里|那个|那儿|买|喝|吃|钓|参加|跨年|打工|打卡|读|一趟|转|找|约|玩|[0-9一二三四五六七八九十])',
          ).hasMatch(tail.substring(name.length)),
    );
  }

  static final _cancel = RegExp(
    r'^(?:(?:请|现在|帮我|替我|麻烦|你|立即|把|将|在|去|鱼缸岛上?|鲸鱼岛上?|岛上|小手机|已经|之前|那个|这次|的|[，,\s]){0,18})'
    r'(?:取消掉|取消|撤销|撤回)(?:(?:在|鱼缸岛上?|鲸鱼岛上?|岛上|之前|这次|那个|已经|约好|的|\s){0,10})(?:(?:跟|和|与)\s*)?'
    r'([^，,。!！?？；;\s]{1,45}?)(?:的)?(?:见面(?:邀请|安排|约定)?|约见|约定|会面|邀约|约会)(?:吧|了|一下)?[。！!\s]*$',
  );
  static String? cancelTarget(String text) {
    final words = text.trim().replaceFirst(
      RegExp(r'^(?:(?:鱼缸岛上?|鲸鱼岛上?|岛上|请|你|帮我|麻烦|在|[，,\s]){0,12})'),
      '',
    );
    final end = RegExp(r'(?:帮我|给我)?取消(?:掉|了|吧)?[。！!\s]*$');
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
