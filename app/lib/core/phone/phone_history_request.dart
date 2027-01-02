/// The same owner scope constrains local discovery, planner parameters and
/// execution. A planner may narrow a section, but cannot reopen a refusal.
class PhoneReadScope {
  const PhoneReadScope._(this.sections, this.request, this._albumDenied, this.countsOnly, this.directoryOnly);

  static const kinds = {'diary','note','mood','wish','tarot','cart','album','browser'};
  static const unrestricted = PhoneReadScope._(kinds, '', false, {}, {});
  final Set<String> sections;
  final Set<String> countsOnly, directoryOnly;
  final String request;
  final bool _albumDenied;

  bool allows(String section) => section == 'all' ? sections.isNotEmpty : sections.contains(section);

  bool blocks(String toolId) => switch(toolId) {
    'phone.search' => sections.isEmpty,
    'phone.read' => sections.length == directoryOnly.length,
    'album.search' || 'album.inspect' => _albumDenied || countsOnly.contains('album') || directoryOnly.contains('album'),
    _ => false,
  };

  static final _names = {
    'diary':RegExp('日记'),
    'note':RegExp('随笔|便签'),
    'mood':RegExp('心情'),
    'wish':RegExp('愿望'),
    'tarot':RegExp('塔罗|[你我]的牌'),
    'cart':RegExp('购物车'),
    'album':RegExp('相册|(?:收藏|保存|存)[过的了].{0,6}(?:图|照片)'),
    'browser':RegExp('浏览器|联网记录|搜索记录|检索记录|浏览记录|搜索历史|联网历史'),
  };
  static final _writing = RegExp(r'你.{0,12}(写了|写过|记了|记录了).{0,12}(什么|哪些|啥)');
  static final _browser = RegExp(r'你.{0,12}(搜了|搜过|搜索了|搜索过|查过|查了|检索过).{0,30}(什么|哪些|啥|哪篇|关键词|记录)');
  static final _device = RegExp(r'模拟手机|你的?手机|手机里|(?:打开|查|看|翻)手机');
  static const _action = r'(?:查|翻|看|读取?|搜|找|念|打开|调取|访问|调用|检索|使用|用(?=模拟手机)|碰)';
  static final _deny = RegExp(
    r'(?:不要|不必|不用|不许|不准|不需要|无需|(?<!能)不能|禁止|不允许|不|(?<![分特])别|停止|取消)'
    '(?:再|去|给我|帮我|主动|继续)*(?:(?:把|将).{1,16}?)?$_action');
  static final _ask = RegExp(_action + r'|写了|写过|记了|记录了|哪些|什么|哪篇|呢|解读');
  static final _resume = RegExp(r'^(?:这次|那|好|还是|现在|改为|改成|可以|允许|请|你|重新|再|只|帮我|给我)*' + _action);
  static final _cancel = RegExp(r'^(?:还是|先|暂时|算了|刚才说的)*(?:算了|取消|(?:别|不|不用|不要)(?:再|继续)?(?:看|翻|查|读|念))(?:了|吧|啦)?$');
  static final _deferred = RegExp(r'(?:如果|假如|等).{0,12}(?:同意|允许|授权)');
  static final _counts = RegExp(r'(?:几|多少|有|有无).{0,5}未读|未读(?:数量?|条数|几|有几|有多少|多少)|红点(?:数|数量)?');
  static final _directory = RegExp(r'(?:目录|列表|标题|题目)(?:就好|就行|即可|有哪些|是什么|[？?])?$');
  static final _concept = RegExp(
    r'(?:怎么|如何|怎么看待)(?:写日记|记随笔)|(?:写日记|记随笔).{0,4}(?:习惯|怎么样)|'
    r'怎么看.{0,12}(?:这件事|这回事|这件事情)|什么(?:叫|是)(?:日记|便签|随笔|模拟手机)|'
    r'^(?:你知道|我想知道|请|你|解释一下|告诉我)*(?:日记|随笔|便签|模拟手机)(?:是什么|的含义|的定义|是什么意思)|'
    r'(?:聊聊|谈谈|只聊).{0,10}这件事|(?:解释|介绍).{0,10}(?:概念|意思|功能)|'
    r'(?:怎么|如何)(?:打开|使用|进入|查阅?|翻阅)|(?:教我|介绍一下).{0,8}(?:写日记|记随笔)|'
    r'(?:栏目|入口|菜单|应用)(?:列表)?[？?]?$|(?:栏目|入口)(?:在哪|怎么|有什么)');
  static final _parts = RegExp(r'[，,。；;！!\n]+|(?<=[？?])|(?=但是|不过|然后|改为|改成|而是|只(?:读|查|看|念))');
  static final _quote = RegExp(r'[“「"‘『]([^”」"’』]*)[”」"’』]');

  static PhoneReadScope parse(String ownerText) {
    final denied = <String>{};
    final counts = <String>{};
    final requested = <String>{};
    final directory = <String>{};
    final remaining = <String>[];
    var constrained = false;
    var broad = false;
    var deviceDenied = false;
    var pendingConsent = false;
    var albumLimited = false;
    var lastNamed = const <String>{};
    for (final raw in ownerText.split(_parts)) {
      final clause = raw.replaceAllMapped(_quote, (m) {
        final label = m[1]!;
        return _names.values.any((p) => p.stringMatch(label) == label) ? label : '';
      }).trim();
      if (clause.isEmpty) continue;
      final named = {for(final entry in _names.entries) if (entry.value.hasMatch(clause)) entry.key};
      final conditional = _deferred.hasMatch(clause);
      if (_cancel.hasMatch(clause) || conditional && (requested.isNotEmpty || broad) && named.isEmpty) {
        albumLimited |= broad || requested.contains('album');
        lastNamed = const {};
        directory.clear();
        requested.clear();
        counts.clear();
        broad = false;
        constrained = true;
        remaining.clear();
        continue;
      }
      // Asking about writing names two possible sources. An umbrella term
      // must not reopen a specific section the owner just declined.
      final writing = named.isEmpty && _writing.hasMatch(clause);
      if (writing) named.addAll(const {'diary','note'});
      if (named.isEmpty && _browser.hasMatch(clause)) named.add('browser');
      final phone = _device.hasMatch(clause);
      if (named.isEmpty && !phone && _deny.hasMatch(clause) && RegExp('照片|图片').hasMatch(clause)) {
        named.add('album');
      }
      // A trailing field limit can omit its subject. Resolve it against
      // the existing request, never against all the other phone sections.
      if (named.isEmpty && !phone && (_directory.hasMatch(clause) || _counts.hasMatch(clause))) {
        named.addAll(broad ? kinds : requested.isEmpty ? lastNamed : requested);
      }
      lastNamed = named;
      if (named.isEmpty && !phone && _deny.hasMatch(clause) && clause.contains('正文')) {
        directory.addAll(broad ? kinds : requested);
        constrained = true;
        continue;
      }
      if (named.isNotEmpty || phone) {
        albumLimited |= phone || named.contains('album') || RegExp(r'只(?:准|能|允许)?(?:看|读|查|翻)').hasMatch(clause);
        if (_deny.hasMatch(clause)) {
          final targets = named.isEmpty ? kinds : named;
          if (named.isEmpty) deviceDenied = true;
          denied.addAll(named);
          requested.removeAll(targets);
          counts.removeAll(targets);
          constrained = true;
          continue;
        }
        if (conditional || pendingConsent || _concept.hasMatch(clause)) {
          pendingConsent = false;
          constrained = true;
          continue;
        }
        if (_directory.hasMatch(clause)) {
          final targets = named.isEmpty ? kinds : named;
          requested.addAll(targets);
          directory.addAll(targets);
        } else if (_counts.hasMatch(clause)) {
          final targets = named.isEmpty ? kinds : named;
          requested.addAll(targets);
          counts.addAll(targets);
        } else if (_ask.hasMatch(clause)) {
          if (named.isEmpty) {
            if (deviceDenied && _resume.hasMatch(clause)) {
              deviceDenied = false;
            }
            broad = true;
          } else {
            requested.addAll(named);
            if (!deviceDenied && !writing && _resume.hasMatch(clause)) {
              denied.removeAll(named);
              directory.removeAll(named);
              counts.removeAll(named);
            }
          }
        }
      }
      pendingConsent = conditional;
      remaining.add(raw);
    }
    final selected = broad || !constrained && requested.isEmpty ? kinds : requested;
    final accessible = deviceDenied ? <String>{} : selected.difference(denied);
    return PhoneReadScope._(Set.unmodifiable(accessible), constrained ? remaining.join('，') : ownerText,
        deviceDenied || denied.contains('album') || albumLimited && !accessible.contains('album'),
        Set.unmodifiable(counts.intersection(accessible)),
        Set.unmodifiable(directory.intersection(accessible).difference(counts)));
  }
}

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
    final scope = PhoneReadScope.parse(input);
    if (scope.sections.isEmpty) return null;
    final text = scope.request.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty || text.startsWith('【检查系统】') ||
        RegExp(r'^(?:请你|你先|请|先|你)?(?:不要|不用|别|无需|不需要)').hasMatch(text) ||
        RegExp(r'^(?:如果|假如|假设|比如|举例|他说|她说|有人说|[>“「"])').hasMatch(text)) {
      return null;
    }
    if (scope.countsOnly.length == scope.sections.length) {
      return PhoneHistoryRequest(section:scope.countsOnly.singleOrNull ?? 'all');
    }
    if (scope.directoryOnly.length == scope.sections.length) {
      return PhoneHistoryRequest(section:scope.directoryOnly.singleOrNull ?? 'all',
          day: _requestedDay(text, (now ?? DateTime.now()).toLocal()));
    }
    final writingCommand = RegExp(
      r'^(?:请你?|你|帮我|给我|先|直接|现在|还是|再|改成|改为|只)*(?:看|看看|查看|读|念|查|翻|打开)'
      r'(?:一下|下|一眼|一篇)?(?:你自己的?|你的?|自己)?(?:最近|昨天|前天|今天)?的?(?:最新的?)?(?:日记|随笔|便签)',
    ).hasMatch(text);
    final asks = writingCommand || RegExp(r'(什么|哪些|哪[一张篇些]|啥|怎么|如何|吗|呢|？|\?|看看|查看|查一下|翻一下|读一下|念一下|告诉我|解读|解释)').hasMatch(text);
    if (!asks) return null;
    final own = RegExp(r'(你(?:自己)?(?:的)?|自己(?:的)?|你的手机|查手机)').hasMatch(text);
    final day = _requestedDay(text.replaceAll(RegExp(r'[“「"][^”」"]+[”」"]'), ''), (now ?? DateTime.now()).toLocal());
    final writing = own || (writingCommand || day.isNotEmpty ||
        RegExp(r'(?:看看|查看|读一下|念一下|翻一下|查一下)').hasMatch(text)) && !RegExp(r'(?:我|他|她)(?:的|写)').hasMatch(text);
    var section = '';
    var activity = 'all';
    if (own && RegExp(r'(浏览器|联网记录|搜索记录|检索记录|浏览记录|搜索历史|联网历史)').hasMatch(text)) {
      section = 'browser';
    } else if (PhoneReadScope._browser.hasMatch(text)) {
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
    } else if (PhoneReadScope._writing.hasMatch(text)) {
      section = 'all'; activity = 'writing';
    }
    if (section.isEmpty || !scope.allows(section)) return null;
    final subject = section == 'tarot' ? _tarotSubject(text) : 'all';
    // Quoted topic names are useful search terms. Generic questions list the
    // latest real records instead of searching for their own wording.
    final quoted = RegExp(r'[“「"]([^”」"]{2,100})[”」"]').firstMatch(text);
    final namedTopic = RegExp(r'(?:有没有|关于|关键词[是：:]?)([^，。？！?]{2,100})').firstMatch(text);
    return PhoneHistoryRequest(section: section, subject: subject, activity: activity,
      day: const {'diary', 'note', 'tarot'}.contains(section) || activity == 'writing' ? day : '',
      query: quoted?.group(1) ?? namedTopic?.group(1)?.trim() ?? '', detailed: writingCommand || RegExp(r'(解读|解释|读一下|念一下|查看|看看)').hasMatch(text));
  }
}
