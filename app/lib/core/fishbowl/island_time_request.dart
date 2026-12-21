import 'dart:convert';

/// Relative to the date of the owner's message, in Beijing time.
typedef IslandDeliveryTime = ({bool meet, int day, int minute});

/// A local clock guard for explicitly timed outings. The first channel still
/// chooses whether to act. No model argument, prior message, or island text
/// can supply a date, duration or extension.
class IslandTimeRequest {
  const IslandTimeRequest(
    this.action, {
    this.start,
    this.end,
    this.minutes,
    this.borrowed = false,
    this.target,
  });
  final String action;
  final DateTime? start, end;
  final int? minutes;
  final bool borrowed;
  // Half-open UTC range for the *existing* reservation's start. It is not
  // a delay, a new start time or an instruction to run this change later.
  final ({int from, int until})? target;

  bool accepts(Object? op) => switch (action) {
    'start' => op == 'go' || op == 'walk',
    'stop' => op == 'cancel' || op == 'stop',
    'extend' => op == 'extend',
    _ => false,
  };

  static bool _keepsTiming(String text) => RegExp(
    r'(?:别|不要|不必|不用|无需|不需(?:要)?|不想|不许|不能|没让|没有让|不是让|并非要|禁止)'
    r'[^，,。！!？?；;]{0,60}?(?:取消|撤回|撤销|撤掉|作废|暂缓|暂停|停止|结束|延长|延期|加时|续时)',
  ).hasMatch(text.replaceAll(RegExp(r'\s+'), ''));

  static const invalid = IslandTimeRequest('clarify');
  static const ambiguous = '还没有改动行程。请说清北京时间的开始和结束，或玩多久。单次活动最多六小时。';
  static const _offset = Duration(hours: 8);
  static const _num = r'(?:\d{1,4}|[零〇一二两三四五六七八九十百]{1,6})';
  static const _period = '凌晨|早上|上午|中午|下午|傍晚|晚上|夜里|今晚|明晚|今早|明早';
  static const _day = '今天|明天|后天|次日|次天|第二天|当天';
  static final _clock = RegExp(
    '(?:(?:(?<year>20[0-9]{2})年)?(?<month>$_num)月(?<date>$_num)[日号]|(?<day>$_day))?'
    '(?<period>$_period)?(?<hour>$_num)'
    '(?:[:：](?<mm>[0-9]{2})|[点时](?!钟?歌)(?:钟|(?<half>半)|(?<minute>$_num)分?)?)',
  );
  static final _length = RegExp(
    '(?:(?:(?<hours>$_num(?:[.][0-9]+)?)个?(?<half>半)?|(?<onlyHalf>半)个?)小[时時]|'
    '(?<quarter>一|两|三)刻钟|(?<minutes>$_num)分钟)',
  );
  static final _extend = RegExp('延长|延时|延期|加时|续时|续上|再加|再玩|多玩|再待|多待|再逛|多逛');
  static final _stop = RegExp(
    '提前结束|结束计时|取消预约|结束这次|停止计时|现在结束|结束上岛|先结束|结束活动|结束.{0,8}(?:岛|限时)|'
    '(?:停止|撤销|取消).{0,28}(?:限时|计时|上岛|预约|跨年|活动)|(?:活动|计时|限时|跨年|上岛|预约).{0,5}(?:结束(?:了)?吧|先停|取消)',
  );
  static final _status = RegExp(
    '剩余时间|(?:还?剩余?|还有)(?:多长时间|多少时间|多久|多少分钟|多少小时|几分钟|几个小时|几小时)|(?:玩|待|逛|上岛|活动)(?:了多久|到几点|到什么时候|多久了)|'
    '(?:计时|预约|活动|跨年).{0,8}(?:情况|进度|开始了吗|结束了吗|几点|什么时候|多久|还在吗|了吗|状态|安排了吗)|'
    '(?:查|看).{0,6}(?:计时|限时|上岛预约)',
  );
  static final _trip = RegExp(
    '去|出门|出发|前往|(?:开车|驾车|走路|步行)到|上岛|逛|玩|待|呆|留在|参加|赴约|跨年|活动|限时|计时|在线|陪大家|在岛上|到鱼缸岛|上鱼缸岛|集合',
  );
  static final _futureDay = RegExp(
    r'(?:明天|明晚|明早|后天)(?:下午|晚上|上午|中午|傍晚|早上)?(?=[，,]?(?:你|请|要|记得|再|才|帮我|去|到|前往|开车|驾车|步行|走路|出发|上岛|上鱼缸岛|在岛上|逛|玩))',
  );
  static final _vague = RegExp(
    '$_period|今夜|明夜|深夜|半夜|午夜|零点|周[一二三四五六日天]|星期|[0-9]+月[0-9]|'
    '$_num(?:点(?!歌)|小时|分钟|[:：][0-9])|半个?小时|计时|限时',
  );
  static final _other = RegExp(
    '回复|回应|私信|问好|打招呼|发消息|发信息|捎话|委托|邀请|约见|见面|(?<!预|赴|合|公|条)约.{0,22}(?:去|玩|逛|一起|散步|见)|'
    '拍照|合影|订单|送礼|请客|点歌|绘画|工作模式|游戏厅|群聊|联网|提醒|闹钟|倒计时器',
  );
  static final _discuss = RegExp(
    '假如|假设|如果|比如|例如|举例|讨论|说过|转述|复述|他说|她说|别人说|朋友说|群里说|我说|'
    '引用|原话|翻译|提议|建议|下次|有空|有机会|以后|也许|可能|大概|左右|不确定|不用|不去|不要|'
    '别去|别再|别给|别延|别停|别结束|别取消|不取消|不需要|不想|还没|没让|不是|无须|'
    '打算|打个比方|能否|是否|要不要|会不会|能不能|可不可以|支持|怎么|能做|好像|原因|为什么|'
    '可不可能|想问|吗|呢|？|[?「」“”『』"]|(?:^|[，,。])我(?:明天|今天|今晚|现在|自己|准备|要|想|也)*(?:去|上岛|参加|玩)',
  );

  static bool separateAction(String text) =>
      _other.hasMatch(text) &&
      (_clock.hasMatch(text) ||
          _vague.hasMatch(text) ||
          _length.hasMatch(text));

  /// Caller has already established recent island context and excluded errands.
  static bool candidate(String text) => _candidate(_outingWords(text));
  static bool _candidate(String text) {
    if (_other.hasMatch(text)) return false;
    if (_status.hasMatch(text) || _stop.hasMatch(text)) return true;
    if (_extend.hasMatch(text) &&
        (_length.hasMatch(text) || RegExp('计时|活动|预约').hasMatch(text))) {
      return true;
    }
    return _trip.hasMatch(text) &&
        (_futureDay.hasMatch(text) ||
            _clock.hasMatch(text) ||
            _vague.hasMatch(text) ||
            _length.hasMatch(text));
  }

  static int _number(String? text) {
    if (text == null || text.isEmpty) return 0;
    final value = int.tryParse(text);
    if (value != null) return value;
    final t = text.replaceAll('两', '二').replaceAll('〇', '零');
    for (final u in const {'百': 100, '十': 10}.entries) {
      final i = t.indexOf(u.key);
      if (i >= 0) {
        final high = i == 0 ? 1 : _number(t.substring(0, i));
        return high * u.value + _number(t.substring(i + 1));
      }
    }
    var n = 0;
    for (final c in t.split('')) {
      n = 10 * n + '零一二三四五六七八九'.indexOf(c);
    }
    return n;
  }

  // Wall times are represented on a UTC calendar for pure arithmetic. Convert
  // back to actual instants only once. Never depend on the handset timezone.
  static DateTime? _instant(RegExpMatch m, DateTime now, DateTime? from) {
    String? field(String name) => m.namedGroup(name);
    final base = from ?? now;
    var day = DateTime.utc(base.year, base.month, base.day);
    final period = field('period');
    final relative =
        field('day') ??
        switch (period) {
          '明晚' || '明早' => '明天',
          '今晚' || '今早' => '今天',
          _ => null,
        };
    if (field('month') != null) {
      final month = _number(field('month')), date = _number(field('date'));
      final year = field('year') == null
          ? base.year + (base.month == 12 && month == 1 ? 1 : 0)
          : _number(field('year'));
      day = DateTime.utc(year, month, date);
      if (day.month != month || day.day != date) return null;
    } else if (relative != null) {
      if (relative == '当天' ||
          relative == '次日' ||
          relative == '第二天' ||
          relative == '次天') {
        if (from == null) return null;
        if (relative != '当天') day = day.add(const Duration(days: 1));
      } else {
        final delta = relative == '明天' ? 1 : (relative == '后天' ? 2 : 0);
        day = DateTime.utc(now.year, now.month, now.day + delta);
      }
    }
    var h = _number(field('hour'));
    final minute = field('half') == null
        ? _number(field('mm') ?? field('minute'))
        : 30;
    if (minute > 59 || h > 24 || h == 24 && minute != 0) return null;
    if (const {'下午', '晚上', '夜里', '傍晚', '今晚', '明晚'}.contains(period)) {
      if (h == 12) h = period == '下午' ? 12 : 24;
      if (h > 0 && h < 12) h += 12;
    } else if (from != null &&
        from.hour >= 12 &&
        period == null &&
        relative == null &&
        field('date') == null &&
        h >= 1 &&
        h <= 12 &&
        h + 12 >= from.hour) {
      // 今晚八点到十点 is 20–22. An explicit date, 凌晨 or a bare
      // hour earlier than the start (23→1) still follows rollover below.
      h += 12;
    } else if (period == '中午' && h >= 1 && h <= 3) {
      h += 12;
    } else if (period == '凌晨' && h == 12) {
      h = 0;
    }
    var v = day.add(Duration(hours: h, minutes: minute));
    if (from != null &&
        relative == null &&
        field('date') == null &&
        v.isBefore(from)) {
      v = v.add(const Duration(days: 1));
    }
    return v;
  }

  /// Only called on the isolated delivery-time token, never a message body.
  static IslandDeliveryTime deliveryTime(String token) {
    if (token.startsWith('下次') || token.startsWith('下回')) {
      return (meet: true, day: 0, minute: 0);
    }
    final time = _clock.firstMatch(token);
    if (time != null) {
      final base = DateTime.utc(2000, 1, 1);
      final local = _instant(time, base, null);
      if (local != null) {
        return (
          meet: false,
          day: local.difference(base).inDays,
          minute: local.hour * 60 + local.minute,
        );
      }
      return (meet: false, day: -1, minute: 0);
    }
    final day = token.startsWith('后天')
        ? 2
        : token.startsWith('明')
        ? 1
        : -1;
    final hour = RegExp('明晚|晚上|傍晚').hasMatch(token)
        ? 18
        : token.contains('下午')
        ? 13
        : token.contains('中午')
        ? 12
        : 8;
    return (meet: false, day: day, minute: hour * 60);
  }

  // /phone resolves at to the next Beijing wall time at least 30 minutes
  // away. Never silently roll an owner's specified date into another day.
  static bool matchesMeeting(String text, Map meeting, DateTime now) {
    if (meeting.containsKey('at') == meeting.containsKey('in_hours')) {
      return false;
    }
    final words = text.replaceAll(RegExp(r'\s+'), '');
    final clocks = _clock.allMatches(words).toList();
    final lengths = _length.allMatches(words).toList();
    final extra = words.replaceAll(_clock, ' ').replaceAll(_length, ' ');
    if (_vague.hasMatch(extra) ||
        RegExp(
          r'今天|明天|后天|次日|周末|明日|明儿|下周|月底|每天|左右|之前|至少|最多|以内|[0-9]月|下个月|后日|过会|稍晚',
        ).hasMatch(extra) ||
        RegExp(
          r'[0-9][:：][0-9]{2}[:：0-9]|[-负][0-9.]+(?:个?小时|分钟)',
        ).hasMatch(words)) {
      return false;
    }
    final hours = meeting['in_hours'];
    if (meeting.containsKey('in_hours')) {
      if (hours is! num ||
          !hours.isFinite ||
          hours < 0.5 ||
          hours > 48 ||
          clocks.isNotEmpty ||
          lengths.length > 1) {
        return false;
      }
      // An open invitation can still leave the choice of time to the fish.
      if (lengths.isEmpty) return true;
      final length = lengths.single;
      if (!RegExp('^(?:之|以)?后').hasMatch(words.substring(length.end))) {
        return false;
      }
      final h = length.namedGroup('hours') ?? '';
      final requested =
          (num.tryParse(h) ?? _number(h)) * 60 +
          (length.namedGroup('half') != null ||
                  length.namedGroup('onlyHalf') != null
              ? 30
              : 0) +
          _number(length.namedGroup('minutes')) +
          _number(length.namedGroup('quarter')) * 15;
      return requested == hours * 60;
    }
    final at = meeting['at'];
    if (at is! String ||
        !RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$').hasMatch(at) ||
        lengths.isNotEmpty ||
        clocks.length > 1) {
      return false;
    }
    final local = now.toUtc().add(_offset);
    final today = DateTime.utc(
      local.year,
      local.month,
      local.day,
      int.parse(at.substring(0, 2)),
      int.parse(at.substring(3)),
    );
    final next = today.isBefore(local.add(const Duration(minutes: 30)))
        ? today.add(const Duration(days: 1))
        : today;
    final requested = clocks.isEmpty
        ? today
        : _instant(clocks.single, local, null);
    return requested == next;
  }

  static IslandTimeRequest _change(
    String s,
    DateTime now,
    List<RegExpMatch> clocks,
    bool stop,
    int? minutes,
  ) {
    if (clocks.length > 1 ||
        (stop && (minutes != null || _extend.hasMatch(s)))) {
      return invalid;
    }
    final clock = clocks.firstOrNull;
    final words = s.replaceAll(_clock, ' ').replaceAll(_length, ' ');
    final day = RegExp('今天|明天|后天').firstMatch(words);
    if (clock != null && day != null) return invalid;
    // Unsupported selectors (venue, alternative dates, a relative delay)
    // cannot be dropped just because only one reservation happens to exist.
    final rest = words
        .replaceFirst(RegExp('今天|明天|后天'), ' ')
        .replaceAll(_extend, ' ')
        .replaceAll(
          RegExp(
            r'鱼缸岛|鲸鱼岛|岛上|上岛|限时|活动|这次|这场|那场|那次|预约|安排|计时|'
            r'取消|停止|结束|撤销|提前|先停|现在|已经|请|麻烦|帮我|帮忙|一下|'
            r'[的把将你在去给让了吧啊呀啦先再就，,。！!\s]',
          ),
          '',
        );
    if (rest.isNotEmpty) return invalid;
    if (clock == null && day == null) {
      return IslandTimeRequest(stop ? 'stop' : 'extend', minutes: minutes);
    }
    final index = (clock ?? day!).start;
    final verb = (stop ? RegExp('取消|停止|结束|撤销|先停') : _extend).firstMatch(s);
    if (verb == null ||
        index < verb.start &&
            !RegExp(
              '预约|计时|活动|上岛|限时',
            ).hasMatch(s.substring(index, verb.start))) {
      return invalid;
    }
    final local = clock == null
        ? DateTime.utc(
            now.year,
            now.month,
            now.day +
                (day![0] == '明天'
                    ? 1
                    : day[0] == '后天'
                    ? 2
                    : 0),
          )
        : _instant(clock, now, null);
    if (local == null) return invalid;
    final from = local.subtract(_offset);
    final width = clock == null
        ? const Duration(days: 1)
        : const Duration(minutes: 1);
    return IslandTimeRequest(
      stop ? 'stop' : 'extend',
      minutes: minutes,
      target: (
        from: from.millisecondsSinceEpoch,
        until: from.add(width).millisecondsSinceEpoch,
      ),
    );
  }

  /// Only an explicit invitation *now* can borrow awake time. The caller
  /// passes the request with quoted speech masked. Dates and durations are
  /// still owned by the normal reservation parser.
  static IslandTimeRequest? forChat(
    String header,
    DateTime at, {
    required bool resting,
  }) {
    final explicit = parse(header, at);
    if (explicit != null || !resting) return explicit;
    return immediateInvitation(header)
        ? const IslandTimeRequest('start', minutes: 15, borrowed: true)
        : null;
  }

  // Only typed, unquoted owner clauses are candidates. A question about the
  // scenery must not turn a preceding imperative into a question about leaving.
  static final _laterOrConditional = RegExp(
    r'假如|假设|如果|要是|等到|到时候|比如|举例|转述|引用|说过|[他她人]说|我说|'
    r'先别|不要|不用|别去|别开|别走|不去|不走|不开车|别出|算了|取消|先不|暂时不|暂缓|不着急|不要再|改天|稍后|'
    r'下次|等会|等下|过会|一会儿?后|明天|明早|明晚|后天|以后再|有空|晚点|待会',
  );
  static final _invite = RegExp(
    r'^(?:鱼缸岛|鲸鱼岛|岛上|小鲸鱼|你|我们|咱们|咱俩|一起|现在|快|请|'
    r'那就|那|就|先|马上|直接|帮我|起来|醒醒|再|也|自己|带我|陪我)*'
    r'(?:上(?:鱼缸|鲸鱼)?岛|去(?:鱼缸岛|鲸鱼岛|岛上)|到(?:鱼缸岛|鲸鱼岛|岛上)|'
    r'(?:开车|驾车|坐车|步行|走路)?(?:去|前往|到).{0,30}?(?:逛|玩|坐坐|转转|散步|走走|看看|看风景|看夜景)|'
    r'(?:开车|驾车|步行|走路)(?:去|到|前往)|(?:开车|发车|动身|出发|出门|逛逛|走着)(?:吧|呀|啊|咯|啦|喽|嘛)?$)',
  );
  static final _destination = RegExp(
    r'^(?:(?:鱼缸岛|鲸鱼岛|岛上|你|咱们|我们|现在|请|一起|直接|带我|陪我|马上|那就)+'
    r'(?:去|前往)(?!哪|不|没|吗|了|过|做|问|想|搜|查|说|写|买|给|发|拿|点|看一下|看看|工作|帮|吃饭|睡觉|玩游戏)[^，。]{1,20}|'
    r'去(?:港口|书店|海边|广场|码头|船坞|车行|车管所|公园|那里|那边)(?:吧|啊|呀)?)$',
  );
  static final _reportToMe = RegExp(
    r'(?:到了?|到达|抵达)(?:目的地|地方|那边|那里)?了?(?:以后|之后|后|时)?[，,]?'
    r'(?:记得|就|再|请|要)*(?:回复我|回我|告诉我|跟我说|给我(?:发(?:一?[条个])?消息|回复|说)|'
    r'(?:回|发)(?:一?[个条])?消息给我|回个消息)(?:一声|一下)?',
  );
  static final _photoFollowup = RegExp(
    r'(?:顺便|记得|然后|再|帮我|给我)*(?:拍(?:张|一张|个|一个)?照(?:片)?|合影)(?:给我看看|给我|吧)?',
  );
  static final _routeQuestion = RegExp(
    r'(?:多久|多长时间|多远|多少(?:钱|分钟|公里)|几分钟|怎么走|什么路线|路线|路程|要花|大概.{0,7}分钟)',
  );
  static final _noDrive = RegExp(r'(?:别|不要|不用|不许|禁止|先不|不必)(?:再)?(?:开车|驾车|自驾)');
  static final _noWalk = RegExp(r'(?:别|不要|不用|不许|禁止|先不|不必)(?:再)?(?:走路|步行|徒步)');
  static final _noTrip = RegExp(
    r'(?:别|不要|不用|不许|禁止|不必|无需|先不|暂时不|没让你|没有让你|不是让你)'
    r'(?:再|现在|真的|直接|马上|立刻|急着)*(?:出门|出发|动身|上岛|去|前往|离开|发车)',
  );
  static final _redirect = RegExp(
    r'[，,。；;！!](?:还是)?(?:算了[吧啊]?[，,。；;！!]?|改[成为]?|换[成为])'
    r'(?=(?:开车|驾车|自驾|步行|走路|徒步)?(?:去|前往|到)[^，,。；;！!？?])',
  );

  static String? planMode(String aim) {
    final words = aim.replaceAll(_noDrive, '').replaceAll(_noWalk, '');
    final drive = RegExp('开车|驾车|自驾').hasMatch(words);
    final walk = RegExp('步行|走路|徒步').hasMatch(words);
    return drive == walk
        ? null
        : drive
        ? '驾车'
        : '步行';
  }

  // Only normalize elapsed durations. "以后多去" remains a preference.
  static String _clockWords(String text) => text
      .replaceAll(RegExp(r'\s+'), '')
      .replaceAll(RegExp(r'(?<=分钟|小时|刻钟)以后'), '后');
  static final _deferredDeparture = RegExp(
    r'(?:等会儿?|待会儿?|过一?会儿?|晚点|稍后)[，,]?(?:你|请|再|才|就|帮我|记得|要|先)*'
    r'(?:开车|驾车|步行|走路)?(?:去|前往|上(?:鱼缸)?岛|到鱼缸岛|出发|出门)',
  );

  // Strip adjuncts only for the local clock. The planner still receives the
  // full request, and this does not grant a separate photo or message action.
  static String _outingWords(String text) {
    final s = _clockWords(text);
    if (!_trip.hasMatch(s)) return s;
    var request = s.replaceAll(_reportToMe, '').replaceAll(_photoFollowup, '');
    if (_noDrive.hasMatch(request) &&
        RegExp(r'(?:走路|步行|徒步)(?:去|到|前往|过去)').hasMatch(request)) {
      request = request.replaceAll(_noDrive, '');
    }
    if (_noWalk.hasMatch(request) &&
        RegExp(r'(?:开车|驾车|自驾)(?:去|到|前往|过去)').hasMatch(request)) {
      request = request.replaceAll(_noWalk, '');
    }
    // A separate question ("开车要十分钟吗？") is not the duration of an
    // earlier imperative. Retain all clauses that can modify the trip.
    final tail = RegExp(r'[，,。；;]([^，,。；;！？!?]+)([？?]?)$').firstMatch(request);
    if (tail != null &&
        (_routeQuestion.hasMatch(tail[1]!) ||
            tail[2] != '' && RegExp('那里|那边|风景|夜景|天气').hasMatch(tail[1]!)) &&
        !RegExp(
          '去|出发|出门|前往|上岛|取消|别|不要|不用|算了|回来|回家|延长|结束|玩|待',
        ).hasMatch(tail[1]!) &&
        RegExp('去|出发|出门|前往|上岛').hasMatch(request.substring(0, tail.start))) {
      request = request.substring(0, tail.start);
    }
    return request;
  }

  /// Block only a movement tool contradicting the current owner instruction.
  /// A different destination after a local refusal can still be requested.
  static String? conflict(String header, {String? destination, String? mode}) {
    final s = header.replaceAll(RegExp(r'\s+'), '');
    if (RegExp(r'(?:^|[，,。；;])(?:还是)?算了[吧啊。！!]*$').hasMatch(s)) {
      return '主人已经收回了这次出行。';
    }
    final refused = _noTrip.firstMatch(s);
    if (refused != null) {
      final rest = s.substring(refused.end);
      final cut = rest.indexOf(RegExp(r'[，,。；;！!]'));
      if (cut < 0 ||
          !immediateInvitation(rest.substring(cut + 1)) ||
          destination != null &&
              destination.isNotEmpty &&
              rest.substring(0, cut).contains(destination)) {
        return '主人明确暂缓了这次出行，仍可查询或办理其他事项。';
      }
    }
    // A correction retires the earlier named stop. An ordinary itinerary
    // ("然后去…") and unrelated destinations remain the planner's choice.
    final change = _redirect.allMatches(s).lastOrNull;
    if (change != null && destination != null && destination.isNotEmpty) {
      final before = s.substring(0, change.start);
      if (_trip.hasMatch(before) &&
          before.contains(destination) &&
          !s.substring(change.end).contains(destination)) {
        return '主人已经改了目的地，不再前往原地点。';
      }
    }
    final outing = _outingWords(s);
    final requestedMode = planMode(outing);
    final specific = RegExp(
      r'(?:步行|开车|驾车|走路|自驾|徒步)(?:过去|前往|去|到|出发|吧[。！!，,]?$)',
    ).hasMatch(outing);
    if (mode == '驾车' && _noDrive.hasMatch(s) ||
        mode == '步行' && _noWalk.hasMatch(s) ||
        mode != null &&
            specific &&
            requestedMode != null &&
            mode != requestedMode) {
      return '这次出行方式与主人要求冲突，请按本轮要求选择交通方式。';
    }
    if (RegExp(
          r'(?:只|仅)(?:想|要|是)?(?:查|看|问|了解|确认).{0,12}(?:路线|路程|路况|怎么走|多久|多远|需要|费用)',
        ).hasMatch(s) ||
        !immediateInvitation(s) &&
            (_routeQuestion.hasMatch(outing) &&
                    // An interrogative already asks a question without “？”.
                    RegExp(r'想知道|[?？]|问问|请问|查一下|吗|多久|多长时间|多远|多少钱|怎么走').hasMatch(outing) ||
                RegExp(r'假如|假设|如果我说|打个比方|举个例子').hasMatch(s))) {
      return '当前只是在询问或讨论行程，没有提交出行。';
    }
    return null;
  }

  static bool immediateInvitation(String header) {
    final s = header.replaceAll(RegExp(r'\s+'), '');
    final request = _outingWords(s);
    if (_laterOrConditional.hasMatch(request) ||
        _other.hasMatch(request) ||
        _vague.hasMatch(request) ||
        request.contains('…')) {
      return false;
    }
    for (final m in RegExp(
      r'([^，,。！!；;？?]+)([，,。！!；;？?]|$)',
    ).allMatches(request)) {
      final part = m[1]!;
      if (_discuss.hasMatch(part) ||
          m[2] == '？' ||
          m[2] == '?' ||
          RegExp(
            r'了吗|了没|已经|刚才|是不是|去过|去了|去哪|去不去|上岛没|到没|多远|昨天|还没|没有|能去|为什么|怎么|多少|多久|到哪|在哪|好不好|行不行|要不|想不想|的时候|的话',
          ).hasMatch(part)) {
        continue;
      }
      if (_invite.hasMatch(part) ||
          _destination.hasMatch(part) ||
          (_reportToMe.hasMatch(s) &&
              RegExp(
                r'^(?:鱼缸岛|鲸鱼岛|岛上)?(?:你|咱们|我们|现在|请|一起|直接|带我|陪我)*(?:去|前往).{1,20}$',
              ).hasMatch(part))) {
        return true;
      }
    }
    return false;
  }

  /// Match only the official action and destination. Future plugin fields
  /// travel with the original request, including on a scheduled departure.
  static String? walkDestination(Map args) {
    Object? value = args['world'] ?? args;
    if (value is String) {
      try {
        value = jsonDecode(value);
      } on FormatException {
        return null;
      }
    }
    if (value is Map && value['world'] is Map) value = value['world'];
    if (value is! Map ||
        !const {'walk', 'drive'}.contains(value['do']?.toString().trim())) {
      return null;
    }
    final place = value['to'];
    return place is String && place.trim().isNotEmpty ? place.trim() : null;
  }

  /// If the clock cannot represent a clearly future departure, don't turn
  /// the user's request into an immediate walk. An invalid duration on its
  /// own, however, does not invalidate an explicit request to leave now.
  static bool futureDeparture(String text) {
    final s = _clockWords(text);
    return _deferredDeparture.hasMatch(s) ||
        _clock.hasMatch(s) ||
        RegExp(
          '明天|后天|次日|明早|明晚|今夜|今晚|稍后|下周|下星期|过一会|一会儿?后|(?:小时|分钟|刻钟)之?后(?:再)?(?:开车|驾车|走路|步行)?(?:去|到|前往|出发|上岛)',
        ).hasMatch(s);
  }

  // A clear “十点开车去…” must never become a go-now command if an
  // unsupported, unrelated clause prevented parsing the whole reservation.
  static bool timedDepartureClause(String header) {
    final s = _clockWords(header);
    if (_deferredDeparture.hasMatch(s)) return true;
    for (final time in [
      ..._clock.allMatches(s),
      ..._futureDay.allMatches(s),
      ..._length.allMatches(s),
    ]) {
      if (RegExp(
        r'^(?:之?后)?[，,]?(?:请|你|再|才|就|帮我|记得|要|先)*(?:开车|驾车|步行|走路)?(?:去|前往|上(?:鱼缸)?岛|到鱼缸岛|出发|出门)',
      ).hasMatch(s.substring(time.end))) {
        return true;
      }
    }
    return false;
  }

  /// Only used to match official receipts. The selected trip and the
  /// destination sent to DSH are never changed by this display hint.
  static String destinationOf(
    String aim, {
    String request = '',
    String hint = '',
  }) {
    String tidy(String s) =>
        s.trim().replaceAll(RegExp(r'^[“「『"‘]+|[”」』"’]+$'), '');
    final selected = tidy(hint);
    if (selected.isNotEmpty &&
        (aim.contains(selected) || request.contains(selected))) {
      return selected;
    }
    for (var s in [aim, request]) {
      s = s.replaceAll(_length, '').replaceAll(_clock, '').trim();
      final ids = RegExp(
        r'\b[BLA]-\d{2,5}(?:[-_]\w{1,4})?\b',
        caseSensitive: false,
      ).allMatches(s).map((v) => v[0]!).toSet();
      if (ids.length == 1) return ids.single;
      if (ids.length > 1) return '';
      final names =
          RegExp(
                r'(?:前往|去|到|在|走向|抵达|回到|上岛)[了]?'
                r'(?:(?:鱼缸岛|鲸鱼岛|岛上|岛内)(?:上|里)?的?)?'
                r'([^，,。！!？?；;、\s]{1,32}?)'
                r'(?=坐坐|坐一坐|喝|买|吃|玩|看看|看书|转转|转一转|逛|走走|散步|跨年|待|参加|打工|歇|集合|拍照|[，,。！!？?；;]|$)',
              )
              .allMatches(s)
              .map((v) => tidy(v[1]!))
              .where(
                (v) =>
                    v.isNotEmpty &&
                    !RegExp(
                      r'^(?:鱼缸岛|鲸鱼岛|岛上|岛内|上岛|随便|随意|找|自己|附近|哪里|那边|逛|玩|转|走走|去|看看|散步|出门|一趟|…)|(?:然后|再去|再到|或者|之后|和|、|[吧呀啦啊])',
                    ).hasMatch(v),
              )
              .toSet();
      if (names.length == 1) return names.single;
      if (names.length > 1) return '';
    }
    return '';
  }

  // A hint solely for checking "我到港口了" in a reply. It is not an
  // alternative receipt key and must never close a trip or issue a command.
  static String spokenDestination(String words) => destinationOf(
    _outingWords(words).replaceAll(RegExp(r'看夜景|看风景|租(?:个|一张)?床位'), ''),
  );

  static IslandTimeRequest? parse(String text, DateTime at) {
    final s = _outingWords(text);
    if (_deferredDeparture.hasMatch(s) &&
        !_clock.hasMatch(s) &&
        !_length.hasMatch(s) &&
        !_discuss.hasMatch(s) &&
        !_stop.hasMatch(s) &&
        !_status.hasMatch(s)) {
      return invalid;
    }
    if (!_candidate(s)) return null;
    if (_status.hasMatch(s)) return const IslandTimeRequest('status');
    if (_discuss.hasMatch(s) || _keepsTiming(s)) {
      return const IslandTimeRequest('discuss');
    }
    final now = at.toUtc().add(_offset);
    final clocks = _clock.allMatches(s).toList();
    if (clocks.length > 2 ||
        RegExp(
          r'(?:[0-9][:：][0-9]{2})[:：0-9]|[0-9]点[0-9]{3}|(?:^|玩|待|逛)[-负][0-9]|[0-9]小时[0-9]+分(?!钟)',
        ).hasMatch(s)) {
      return invalid;
    }
    final rest = s.replaceAll(_clock, ' ');
    final lengths = _length.allMatches(rest).toList();
    if (_stop.hasMatch(s)) {
      if (lengths.isNotEmpty) return invalid;
      return _change(s, now, clocks, true, null);
    }
    final day = clocks.isEmpty ? _futureDay.firstMatch(s)?.group(0) : null;
    final tail = (day == null ? rest : rest.replaceFirst(_futureDay, ' '))
        .replaceAll(_length, ' ')
        .replaceAll(RegExp('计时|限时'), '');
    if (!_extend.hasMatch(s) &&
        (_vague.hasMatch(tail) ||
            RegExp(
              '明天|后天|次日|月底|明年|每晚|每天|循环|至少|最多|以上|以内|之前|[0-9][:：]|[0-9]年|[0-9]月|[0-9]日',
            ).hasMatch(tail))) {
      return invalid;
    }
    int? minutes;
    if (lengths.length > 1 &&
        (lengths.length != 2 ||
            lengths.first.end != lengths.last.start ||
            lengths.first.namedGroup('hours') == null ||
            lengths.last.namedGroup('minutes') == null)) {
      return invalid;
    }
    for (final len in lengths) {
      final h = len.namedGroup('hours');
      final value = h != null ? (double.tryParse(h) ?? _number(h)) * 60 : 0;
      if (value.round() != value) return invalid;
      minutes =
          (minutes ?? 0) +
          value.toInt() +
          (len.namedGroup('half') != null || len.namedGroup('onlyHalf') != null
              ? 30
              : 0) +
          _number(len.namedGroup('minutes')) +
          _number(len.namedGroup('quarter')) * 15;
    }
    if (minutes != null && (minutes < 1 || minutes > 360)) return invalid;
    if (_extend.hasMatch(s)) {
      if (minutes == null) return invalid;
      return _change(s, now, clocks, false, minutes);
    }
    // An explicit delay describes when to leave. It must never silently
    // authorize immediate play for that duration, especially during rest.
    if (minutes != null) {
      final prefix = rest.substring(0, lengths.first.start);
      final suffix = rest.substring(lengths.last.end);
      final waiting = RegExp(r'等(?:上)?$|(?<!超|玩|待|逛)过$|隔$').hasMatch(prefix);
      final later = RegExp(
        r'^(?:之?后|再(?:开车|驾车|走路|步行)?(?:去|出发|出门|上岛|前往|到鱼缸岛))',
      ).hasMatch(suffix);
      final returning =
          RegExp(r'(?:玩|待|逛|在线|活动)$').hasMatch(prefix) &&
          RegExp(r'^之?后[，,]?(?:再|就)?(?:回来|回家|结束|下岛|休息)').hasMatch(suffix);
      if (waiting || later && !returning) {
        if (clocks.isNotEmpty ||
            !RegExp(
              r'^(?:之?后)?[，,]?(?:请|你|再|才|就|帮我|记得|要|先)*(?:开车|驾车|步行|走路)?(?:去|前往|上(?:鱼缸)?岛|到鱼缸岛|出发|出门|开始|逛|参加|集合|玩)',
            ).hasMatch(suffix)) {
          return invalid;
        }
        return IslandTimeRequest(
          'start',
          start: at.toUtc().add(Duration(minutes: minutes)),
          minutes: 15,
        );
      }
    }
    if (clocks.isEmpty) {
      if (day != null) {
        // Interpret the named Beijing day as for scheduled messages. A
        // duration on that day must never become a trip starting right now.
        final local = deliveryTime(day);
        return IslandTimeRequest(
          'start',
          start: DateTime.utc(
            now.year,
            now.month,
            now.day + local.day,
            0,
            local.minute,
          ).subtract(_offset),
          minutes: minutes ?? 15,
        );
      }
      if (minutes == null) return invalid;
      return IslandTimeRequest('start', minutes: minutes);
    }
    final clock = clocks.first;
    final onlyEnd =
        clocks.length == 1 &&
        RegExp(
          r'(?:到|至|直到|截至|持续到|玩到|待到|结束于)$',
        ).hasMatch(s.substring(0, clock.start));
    final begin = onlyEnd ? now : _instant(clock, now, null);
    if (begin == null || begin.isBefore(now)) return invalid;
    if (!onlyEnd && clocks.length == 1) {
      return IslandTimeRequest(
        'start',
        start: begin.subtract(_offset),
        minutes: minutes ?? 15,
      );
    }
    if (minutes != null ||
        clocks.length == 2 &&
            !RegExp('到|至|[-~—～]|结束|回来|散场').hasMatch(s.substring(clock.end))) {
      return invalid;
    }
    final end = _instant(clocks.last, now, begin);
    if (end == null ||
        !end.isAfter(begin) ||
        end.difference(begin) > const Duration(hours: 6)) {
      return invalid;
    }
    return IslandTimeRequest(
      'start',
      start: begin.subtract(_offset),
      end: end.subtract(_offset),
    );
  }
}
