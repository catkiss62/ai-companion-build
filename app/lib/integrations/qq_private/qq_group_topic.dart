/// Conservative lexical anchors shared by local recall and public lookup.
/// A title is a search hint only. No product-specific aliases or dates.
abstract final class QqGroupTopic {
  static final datePattern = RegExp(r'(?:\d{4}年)?\d{1,2}月\d{1,2}日?');
  static final eventPattern = RegExp(r'公测|开服|上线|开测|发售|开播|播出|发布');
  static final bookTitle = RegExp(r'《([一-鿿A-Za-z0-9·：: -]{2,32})》');
  static final _name = RegExp(r'^[一-鿿A-Za-z0-9·：: -]{2,32}$');
  static final _generic = RegExp(
    r'^(?:这个|那个|这些|那些|这款|那款|这部|那部|这|那|一款|一部|新|老|某|什么|你|我|他|她|谁|哪|大家|这次|到底|难道|是不是|还|没|真|才|刚|又|上次|那次|刚才|之前|有没|多久|几号|啥时候|何时|图里|当前|最新|日期|开了|今天|昨天|明天|快要|现在|已经|还没|其实|目前|游戏|官网|手游|官方|消息|公告|小说|电影|作品|截图|真的|据说|听说|不是|好像|还未|时间|什么时候|什么时候会|这里|那里|可以|有没有|刚刚|终于|快了|下个月|近期|最近|今年|明年|马上|准备|是否|正在|应该|测试|动漫|动画|电视|剧集|视频|直播|正式|全球|全平台|公测|开服|上线|发布|[0-9年月日])+$',
  );
  static final _prefix = RegExp(
    r'^(?:(?:你觉得|你说|你知道|你看|你记得|还记得|上次聊的|帮我|请|查一下|查查|查下|搜一下|搜搜|听说|原来|其实|关于|据说|难道|明明|那个|这个|这款游戏|那款游戏|游戏|手游|新游)\s*)+',
  );
  static final _suffix = RegExp(
    r'(?:是不是|不是|有没有|是否|何时|什么时候|啥时候|怎么还没|怎么没|到底|真的|开始|应该|好像|早就|已经|都|刚刚|还没|还未|正在|即将|终于|明天|今天|昨天|上个月|这周|下周|本月|全平台|正式|全球|会|要|有|才|在|的|是|于|了|\s|\d{1,4}[年月日])+$',
  );

  static final _followUp = RegExp(
    r'^(?:你|要不|能不能|可以|再|这张图|这个|那个|刚才|刚才的|刚才那个|这件事|帮我|去|上网|网上|查|搜|一下|一查|一搜|看看|下|吧|呢|吗|了|呀|啊|啦|嘛|么|真|的|这|个|游戏|到底|不是|是|那|还|没|有|就|已经|都|早|才|快|之前|现在|后来|什么时候|几号|多久|啥时候|为啥|怎么|确定|记得|公测|开服|开测|开播|发售|上线|发布|[？?！!。，,=~\s])+$',
  );
  static bool releaseFollowUp(String text) =>
      text.length <= 24 &&
      _followUp.hasMatch(text) &&
      RegExp(
        r'查|搜|真的|确定|记得|什么时候|啥时候|几号|多久|后来|公测|开服|开测|开播|发售|上线|发布',
      ).hasMatch(text);

  static bool releaseCue(String text) => eventPattern.hasMatch(text);
  static bool plausible(String title) =>
      _name.hasMatch(title) &&
      RegExp(r'[一-鿿A-Za-z]').hasMatch(title) &&
      !_generic.hasMatch(title.replaceAll(' ', ''));

  static String? releaseName(String text) {
    final marks = bookTitle.allMatches(text).map((m) => m[1]!.trim()).toSet();
    if (marks.length > 1) return null;
    final marked = marks.firstOrNull;
    if (marked != null && plausible(marked)) return marked;
    final cue = RegExp(
      r'公测|开服|上线|开测|发售|开播|播出|发布|玩(?:腻|的|得|了|不动)|玩了多久',
    ).firstMatch(text);
    if (cue == null || cue.start > 240) return null;
    final prefix = text.substring(0, cue.start).trimRight();
    final title = prefix
        .split(RegExp(r'[^\u4e00-\u9fffA-Za-z0-9·：: -]'))
        .last
        .trim()
        .replaceFirst(_prefix, '')
        .replaceFirst(_suffix, '')
        .trim();
    if (!plausible(title) || title.length > 20) return null;
    return title;
  }

  static String normalized(String title) =>
      title.toLowerCase().replaceAll(RegExp(r'\s'), '').replaceAll('：', ':');
  static String base(String title) => normalized(title).split(':').first;
  static String? abbreviated(String title) {
    final name = base(title);
    return RegExp(r'^[一-鿿]{4,8}$').hasMatch(name)
        ? name[0] + name[name.length - 1]
        : null;
  }

  static bool sameTitle(String a, String b) {
    final x = normalized(a), y = normalized(b);
    if (x.contains(':') && y.contains(':')) return x == y;
    final ax = base(x), by = base(y);
    return ax.isNotEmpty &&
        (ax == by || ax == abbreviated(by) || by == abbreviated(ax));
  }
}
