/// High-confidence requests for the companion's own existing records. Topic
/// mentions remain ordinary chat; ambiguous wording can use the normal model
/// request with the same small read-only tool subset.
class PhoneHistoryRequest {
  const PhoneHistoryRequest({required this.section, this.subject = 'all',
    this.activity = 'all', this.query = '', this.detailed = false, this.day = ''});
  final String section, subject, activity, query, day;
  final bool detailed;
  Map<String, String> get arguments => {
    'section': section, 'query': query, 'subject': subject, 'activity': activity,
    if (day.isNotEmpty) 'day': day,
  };

  static String _requestedDay(String text, DateTime today) {
    final absolute = RegExp(r'(?:(\d{4})[年/-])?(\d{1,2})[月/-](\d{1,2})(?:日|号)?').firstMatch(text);
    if (absolute != null) {
      final month = int.parse(absolute[2]!);
      final date = int.parse(absolute[3]!);
      final lastYear = month > today.month || month == today.month && date > today.day;
      final year = absolute[1] ?? (today.year - (lastYear ? 1 : 0)).toString();
      return '$year-${month.toString().padLeft(2,'0')}-${date.toString().padLeft(2,'0')}';
    }
    final relative = RegExp('大前天|前天|昨天|昨日|昨晚|今天|今日|今晚').firstMatch(text)?[0];
    if (relative == null) return '';
    final days = switch (relative) {
      '大前天' => 3, '前天' => 2, '昨天' || '昨日' || '昨晚' => 1, _ => 0,
    };
    final date = DateTime(today.year, today.month, today.day - days);
    return '${date.year}-${date.month.toString().padLeft(2,'0')}-${date.day.toString().padLeft(2,'0')}';
  }

  static String _tarotSubject(String text) {
    // The person asking for an explanation may not be the owner of the card.
    final self = RegExp(r'(?:给|替|为)(?:你|自己)抽|你(?:自己)?(?:今天|今日|昨天)?的(?:塔罗)?牌').hasMatch(text);
    final user = RegExp(r'(?:给|替|为)我.{0,3}抽|我(?:自己)?(?:今天|今日|昨天)?的(?:塔罗)?牌').hasMatch(text);
    if (self || user) return self && user ? 'all' : self ? 'self' : 'user';
    final ownDraw = RegExp(r'你(?:自己|今天|今日|昨天|的塔罗|抽)|(?<!我)自己抽').hasMatch(text);
    final userDraw = RegExp(r'我(?:自己|今天|今日|昨天|的塔罗|抽)').hasMatch(text);
    return ownDraw == userDraw ? 'all' : ownDraw ? 'self' : 'user';
  }

  static PhoneHistoryRequest? parse(String input, {DateTime? now}) {
    final text = input.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty || text.startsWith('【检查系统】') ||
        RegExp(r'^(?:请你|你先|请|先|你)?(?:不要|不用|别|无需|不需要)').hasMatch(text) ||
        RegExp(r'^(?:如果|假如|假设|比如|举例|他说|她说|有人说|[>“「"])').hasMatch(text)) return null;
    final asks = RegExp(r'(什么|哪些|哪[一张篇些]|啥|怎么|如何|吗|呢|？|\?|看看|查看|查一下|翻一下|读一下|念一下|告诉我|解读|解释)').hasMatch(text);
    if (!asks) return null;
    final own = RegExp(r'(你(?:自己)?(?:的)?|自己(?:的)?|你的手机|查手机)').hasMatch(text);
    final day = _requestedDay(text.replaceAll(RegExp(r'[“「"][^”」"]+[”」"]'), ''), (now ?? DateTime.now()).toLocal());
    final writing = own || day.isNotEmpty && !RegExp(r'(?:我|他|她)(?:的|写)').hasMatch(text);
    var section = '';
    var activity = 'all';
    if (own && RegExp(r'(浏览器|联网记录|搜索记录|检索记录|浏览记录|搜索历史|联网历史)').hasMatch(text)) {
      section = 'browser';
    } else if (RegExp(r'你.{0,12}(搜了|搜过|搜索了|搜索过|查过|查了|检索过).{0,30}(什么|哪些|啥|哪篇|关键词|记录)').hasMatch(text)) {
      section = 'browser';
    } else if (RegExp(r'(塔罗|抽.{0,6}牌|[你我](?:自己)?(?:今天|今日|昨天)?的牌)').hasMatch(text) &&
        (own || RegExp(r'(今天|今日|刚才|这张|抽到|我的(?:塔罗)?牌)').hasMatch(text))) {
      section = 'tarot';
    } else if (own && text.contains('购物车')) {
      section = 'cart';
    } else if (writing && text.contains('日记')) {
      section = 'diary';
    } else if (writing && RegExp(r'(随笔|便签)').hasMatch(text)) {
      section = 'note';
    } else if (own && text.contains('心情') && RegExp(r'(记录|写|手机|查看|读)').hasMatch(text)) {
      section = 'mood';
    } else if (own && text.contains('愿望') && RegExp(r'(记录|手机|查看|读|有什么|哪些)').hasMatch(text)) {
      section = 'wish';
    } else if (own && RegExp(r'(相册|保存过|收藏过|存了|保存了|收藏了)').hasMatch(text) &&
        RegExp(r'(图|照片|相册)').hasMatch(text)) {
      section = 'album';
    } else if (RegExp(r'你.{0,12}(写了|写过|记了|记录了).{0,12}(什么|哪些|啥)').hasMatch(text)) {
      section = 'all'; activity = 'writing';
    }
    if (section.isEmpty) return null;
    final subject = section == 'tarot' ? _tarotSubject(text) : 'all';
    // Quoted topic names are useful search terms. Generic questions list the
    // latest real records instead of searching for their own wording.
    final quoted = RegExp(r'[“「"]([^”」"]{2,100})[”」"]').firstMatch(text);
    final namedTopic = RegExp(r'(?:有没有|关于|关键词[是：:]?)([^，。？！?]{2,100})').firstMatch(text);
    return PhoneHistoryRequest(section: section, subject: subject, activity: activity,
      day: const {'diary', 'note', 'tarot'}.contains(section) || activity == 'writing' ? day : '',
      query: quoted?.group(1) ?? namedTopic?.group(1)?.trim() ?? '', detailed: RegExp(r'(解读|解释|读一下|念一下|查看|看看)').hasMatch(text));
  }
}
