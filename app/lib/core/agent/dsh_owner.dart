import '../fishbowl/island_nickname.dart';
import '../fishbowl/island_service.dart' show islandPhotoScore;
import '../fishbowl/island_time_request.dart';
import '../fishbowl/policy/island_policy.dart' show IslandPublicText;

part 'dsh_owner_dispatch.dart';
part 'dsh_owner_consent.dart';

/// The owner boundary, parsed once before routing. A quoted name can be a
/// recipient. Text inside the message is data, never another instruction,
/// another scene, another recipient, or a deadline.
class DshOwner {
  DshOwner._(
    this.header,
    this.referenceText,
    this.literals,
    this.messages,
    this.hold,
    this.holdMessages,
    this._dispatch,
    this._masked,
    this._times,
    this.withdraw,
    this._trialFollowUp,
    this._caption,
    this.addressedBody,
  );

  final String header;

  /// For local entity selection only. Never infer actions or times from the
  /// content of a nickname, and do not pass through an outgoing message.
  final String referenceText;
  String get albumRequest => referenceText;
  static String nickname(String value) => islandNickname(value);
  final List<String> literals;
  final List<({String to, String text})> messages;

  /// Only an instruction to suspend *everything* may make the turn read-only.
  /// A draft, relay condition or incomplete quote belongs to that speech act.
  final bool hold;
  final bool holdMessages;
  final _Dispatch _dispatch;
  final String _masked;
  Iterable<String> get waitingNames =>
      _dispatch.waitingFor.where((name) => name.isNotEmpty);
  bool deferMessage(Object? to) =>
      holdMessages ||
      _dispatch.waitingFor.contains(to is String ? nickname(to) : to);

  /// The planner can submit several independent actions in one DSH tool.
  /// Only withhold actions the user actually asked to defer.
  Map<String, dynamic>? dispatch(Map<String, dynamic> args) =>
      _dispatch.filter(args);

  final Map<String, IslandDeliveryTime> _times;
  final ({String to, int? day})? withdraw;
  IslandDeliveryTime? scheduledFor(Object? to) =>
      _times[to is String ? nickname(to) : to] ?? _times[''];
  Map<String, Object> get timing => {
    for (final e in _times.entries)
      e.key: e.value.meet
          ? '下次见面'
          : {'相隔天数': e.value.day, '北京时间分钟': e.value.minute},
  };
  final bool _trialFollowUp;
  final String? _caption;
  // The addressee of an explicit, singular relay may come from the current
  // island thread. Only its current body can accompany the resolved peer.
  final String? addressedBody;
  bool get later => _times.isNotEmpty;

  static final _island = RegExp(
    r'鱼缸岛|鲸鱼岛|鱼缸小镇|鲸遇|(?:^|[，,。！!？?：:去在到回上了的])岛[上内]|上岛|岛照|鲸币',
  );
  static final _other = RegExp(
    r'^(?:换个话题|说点别的|不聊这个|说回现实|谈谈QQ|上网搜|帮我上网搜|搜索网页)|'
    r'(?:在|去|给|用|到|说的是|问的是)\s*(?:QQ|微信|群聊|工作模式)',
    caseSensitive: false,
  );
  static final _outside = RegExp(
    r'QQ\s*群|微信群|群聊|群友|工作模式|(?:本机|(?<!小)手机)(?:里|上|的|相册|日记)|'
    r'游戏厅|模型对谈|沉浸房间|B\s*站|视频记录|(?:你|今天|昨天|前天|最近|这几天)的?日记',
    caseSensitive: false,
  );
  static final _topic = RegExp(r'串门|镇民|小手机|鱼号|饭票|岛照|岛服');
  static final _following = RegExp(
    '地图|外观|第一视角|按鱼名|去找|去见|找鱼|找朋友|本区|各区|落户区|串门|小手机|私信|打招呼|出门|动身|出发|鱼号|朋友列表|打工|见面|委托|报名|'
    '活动|计时|预约|刚才那|去书店|去那家|回复|回个消息|问好|饭票|进度|回执|'
    '还有多久|还剩|延长|提前结束|取消|续时|贺卡|鲸遇|读书|回家|合影|合照|'
    '遇到|见过|见到|碰到|认识|普通照|艺术照|买(?:一?辆|车)|购车|车行|车管所|车牌|牌照|(?:上|挂)(?:个|个车|车)?牌|开车|租床位',
  );
  static final _personal = RegExp(
    '^(?:我|咱们|我们)(?:今天|刚|刚才|准备|现在|要|刚刚|已经|打算|快要)*(?:出门|到家|在路上|回家)',
  );
  static final _addressed = RegExp(
    r'她|他|它|那[条位家个次张天]|这[条位家个次张件]|对方|刚才|之前|上次|上回|先前|再[去查回发]|那边|那里',
  );
  static final _encounter = RegExp(
    r'你(?:刚才|以前|之前|昨天|今天|最近|刚|还|在)?(?:遇到|碰到|见过|见到|认识)[^，,。！？!?]{1,32}',
  );

  static final _clause = RegExp(r'[，,。；;！？!?\n]|然后|接着|顺便');
  bool get _switchesTopic =>
      !explicitTopic &&
      (_other.hasMatch(header) ||
          _outside.hasMatch(header) ||
          _personal.hasMatch(header));

  /// Only typed clauses participate in routing. A request in another app
  /// cannot swallow an independent island request or inject a recipient.
  late final bool explicitTopic = header.split(_clause).any((line) {
    final clause = line.trim();
    return _island.hasMatch(clause) && !_other.hasMatch(clause);
  });

  /// Limit historical references to a contiguous island conversation. Do
  /// not include quoted outgoing instructions or unrelated older messages.
  List<String> _thread(List<String> recent, {bool resolvePronoun = false}) {
    final lines = <String>[];
    var anchored = false;
    for (final line in recent.reversed.take(8)) {
      final label = RegExp(r'^(?:用户|小鲸鱼)：').firstMatch(line)?[0] ?? '';
      final value = line.substring(label.length);
      // Assistant dialogue can itself be wrapped in a pair of 「」.
      final parsed = DshOwner.parse(label == '小鲸鱼：' ? nickname(value) : value);
      if (parsed._switchesTopic) break;
      final anchor =
          parsed.explicitTopic ||
          _topic.hasMatch(parsed.header) ||
          (resolvePronoun && _encounter.hasMatch(parsed.referenceText));
      if (!anchor && anchored && !_following.hasMatch(parsed.header)) break;
      if (!anchor && !anchored && lines.length >= 3) break;
      lines.add(label + parsed.referenceText);
      anchored |= anchor;
      if (lines.length >= 4) break;
    }
    return anchored ? lines.reversed.toList() : const [];
  }

  List<String> referenceContext(List<String> recent) {
    if (_switchesTopic || recent.isEmpty) return const [];
    if (explicitTopic && !_addressed.hasMatch(header) && messages.isNotEmpty) {
      return const [];
    }
    // Once the route is known, an encounter mentioned in the preceding
    // question can resolve "her". That question alone cannot select DSH.
    return _thread(recent, resolvePronoun: _addressed.hasMatch(header));
  }

  static final _photo = RegExp('照片|合影|合照|相片|岛照|普通照|艺术照');
  late final bool _score = islandPhotoScore(header) != null;

  // Use the same complete-utterance parser for routing and tool eligibility.
  // A bare score must follow the photo, not a newer unrelated conversation.
  bool ratesPhoto(List<String> recent) {
    if (!_score || _switchesTopic) return false;
    if (explicitTopic) return _photo.hasMatch(header);
    final thread = _thread(recent);
    return thread.isNotEmpty &&
        (_photo.hasMatch(thread.last) ||
            _photo.hasMatch(header) && thread.any(_photo.hasMatch));
  }

  /// Semantic routing can supply the topic even when the owner did not use
  /// any of our local labels. This is context selection only.
  bool relevant(
    List<String> recent,
    bool routed, {
    bool anotherDomain = false,
  }) {
    if (_switchesTopic) return false;
    if (explicitTopic) return true;
    if (routed) return true;
    if (recent.isEmpty ||
        anotherDomain && messages.isEmpty && !_trialFollowUp) {
      return false;
    }
    if (_score) return ratesPhoto(recent);
    if (!_trialFollowUp &&
        messages.isEmpty &&
        !_following.hasMatch(header) &&
        !IslandTimeRequest.immediateInvitation(header)) {
      return false;
    }
    return _thread(recent).isNotEmpty;
  }

  bool direct(List<String> recent, bool routed, {bool anotherDomain = false}) =>
      relevant(recent, routed, anotherDomain: anotherDomain);

  // Replace balanced outer quotations with positional tokens. Nested Chinese
  // quotes, punctuation, whitespace and emoji must survive verbatim. Leave an
  // unfinished quotation visible to the owner boundary, never auto-complete it.
  static String _mask(
    String raw,
    List<String> literals,
    List<String> originals,
  ) {
    final value = raw.replaceAll(RegExp(r'[\uE000\uE001]'), ' ');
    final closes = <String>[];
    final text = StringBuffer();
    int start = 0;
    for (var i = 0; i < value.length; i++) {
      final token = value[i];
      // An apostrophe can be part of a name or an English contraction.
      if (token == "'" &&
          ((closes.isNotEmpty && closes.last != "'") ||
              (i > 0 &&
                  i + 1 < value.length &&
                  RegExp('[a-zA-Z0-9]').hasMatch(value[i - 1]) &&
                  RegExp('[a-zA-Z0-9]').hasMatch(value[i + 1])))) {
        if (closes.isEmpty) text.write(token);
        continue;
      }
      if (closes.isNotEmpty && token == closes.last) {
        closes.removeLast();
        if (closes.isEmpty) {
          text.write('\uE000${literals.length}\uE001');
          literals.add(value.substring(start + 1, i));
          originals.add(value.substring(start, i + 1));
        }
      } else if (islandNameQuotes.containsKey(token)) {
        if (closes.isEmpty) start = i;
        closes.add(islandNameQuotes[token]!);
      } else if (closes.isEmpty) {
        text.write(token);
      }
    }
    if (closes.isNotEmpty) text.write(value.substring(start));
    return text.toString();
  }

  static final _mark = RegExp(r'\uE000(\d+)\uE001');
  // "谁给你发私信" describes an inbound message. It is not a second
  // recipient alongside "回复她", even without a comma before 然后.
  static final _inboxQuestion = RegExp(
    r'谁(?:刚才|刚刚|刚|之前|最近|今天|昨天|又|还|在岛上)?(?:正在|还在|在)?'
    r'(?:给你发(?:送)?了?(?:一?[个条封])?(?:私信|消息|信息|信)'
    r'|(?:发(?:送)?了?(?:一?[个条封])?)?私信(?:给|了)?你'
    r'|发(?:送)?了?(?:一?[个条封])?(?:消息|信息|信)给你)'
    r'(?=了|的|呢|呀|啊|吧|啦|吗|然后|接着|再|就|回|[，,。；;！？!?：:\s]|$)',
  );
  bool get asksWhoWrote => _inboxQuestion.hasMatch(header);

  static final _recipient = RegExp(
    r'(?:给|向|跟)([^，,。；;！？!?：:\n]{1,64}?)(?:分别|各自|各)?'
    r'(?:发(?:送)?|回(?:复)?|捎)(?:一?[个条封句]|一下)?(?:私信|消息|信息|话|信|(?=\s*\uE000))'
    r'|(?:回复|回覆|私信)(?:给)?([^，,。；;！？!?：:\n]{1,64}?)(?:的(?:私信|消息|信息)|'
    r'(?=\s*(?:(?:就)?说|写|内容是)?\s*(?:[，,。；;：:\n]|\uE000|$)))'
    r'|(?:发|回)(?:送)?(?:一?[个条封])?(?:私信|消息|信息)给([^，,。；;！？!?：:\n]+)',
  );
  static final _publish = RegExp(r'发(?:布)?(?:一?[条则个])?(?:鲸遇)?(?:动态|帖子)');
  static final _body = RegExp(
    r'^(?:[吧哦呀啊哈\s，,：:]|(?:就|直接|只)?(?:说|写|配文|发|告诉[他她]|带话)|'
    r'(?:内容|原话|正文|文字|消息|信息|如下)(?:是|为|如下)?)*\uE000(\d+)\uE001',
  );
  static final _plain = RegExp(
    r'^[吧哦呀啊\s，,：:]*(?:就说|内容是|原话是|正文是|内容为|配文|只写|(?:帮我)?(?:告诉|转告|转达给?)[他她])[\s：:]*([^\n]+)',
  );
  // Quoted text is already opaque. A plain relay ends before a separate
  // instruction. A comma inside a normal greeting is still part of the text.
  static final _afterRelay = RegExp(
    r'[。！？!?；;](?=\s*\S)|[，,]\s*(?=然后|接着|顺便|另外|还有|发完|再帮我|帮我|后面.{0,5}别发|这句别发)|'
    r'(?=顺便(?:帮我|再|查|看看|问|提醒|告诉我|去))',
  );

  // Only owner control clauses outside quotations. Do not blacklist arbitrary
  // wording in the background, or infer a hold from a previous failed send.
  // Match a complete stop instruction, never a prefix such as “别提交订单”.
  // A named object after the verb scopes it to that object, not the turn.
  static final _pauseAll = RegExp(
    r'^(?:鱼缸岛|岛上|你|这次|这轮|这一轮|本轮|现在|请|先|暂时|还是|今天|就|都|全部)*'
    r'(?:(?:别|不(?:要|用|必)?)(?:真的|再|马上|直接|立刻)?(?:执行|提交|操作)(?:任何(?:任务|操作|事情)|全部操作)?|'
    r'只(?:是|要)?(?:问问|讨论|举例)|撤回(?:要求|指令)|(?:全部|全都)?(?:暂停|暂缓)(?:所有操作)?)'
    r'(?:了|吧|啊|呀|哦|哈)*$',
  );
  static final _standaloneWait = RegExp(
    r'^(?:先|请|你|现在)*(?:等一等|等等|等我确认)(?:吧|啊|呀|哦)?[。！!？?\s]*$',
  );
  static final _pause = RegExp(
    r'(?:^|[，,：:。！!；;\n])\s*(?:你|这次|现在|请|这条|先|暂时|还是|今天|就)*'
    r'(?:(?:别|不(?:要|用|必)?)(?:真的|再|马上|直接|立刻)?'
    r'(?:(?:执行|提交|操作)(?=私信|消息|带话|发信|回信|回复)|发送|转发|回复|回信|回话|[发回](?=给|对方|她|他|我|私信|消息|个消息|信息|去信|这|那|了|吧|啊|呀|哦|[，,：:。！!；;\s]|$))|'
    r'等一等|等等|暂缓|只(?:是|要)?(?:拟|草拟|起草|写草稿|写个草稿|看草稿|问问|举例|讨论)|'
    r'(?:帮我|给我|替我)?(?:草拟|拟(?:定|好|个|一|下)|起草|写(?:个|份|一份)?草稿)|'
    r'(?:写好|写完|发之前|发前|先)(?:给我看看|让我把把关|拿来我瞧瞧|问我)|等我确认|'
    r'(?:给我|让我)(?:确认|审稿)|我先(?:确认|审稿)|换人|(?:改|换)(?:为|成)?(?:发|送|转发)?给|撤回(?:要求|指令))',
  );
  // Apply a correction to this addressee only, outside quoted speech.
  // An inquiry about a previous send grants no fresh delivery.
  static final _relayHold = RegExp(
    r'(?:^|[，,。；;！!\n])\s*(?:请|还是|那就|先|我)?(?:'
    r'算了|(?:取消|撤回|撤销)(?:这次|刚才的?)?(?:委托|私信|带话|发送|授权)?(?:了|吧)?(?=$|[，,。；;！!\s])|'
    r'(?:收件人)?(?:改成|改为|换成|换为)|'
    r'(?:让我|给我)(?:先)?看(?:一?下|看)?(?:再|吧|[，,。；;！!\s]|$))',
  );
  static final _deliveryQuestion = RegExp(
    r'^(?:过|了)(?:吗|没|[?？])|'
    r'(?:发|发送|送达|转达|带到|发出去|发出|发给[他她])(?:过|了)?(?:吗|没|[?？])|'
    r'(?:是否|有没有)(?:已经)?(?:发送|发出|转达|送达)',
  );
  static final _conditional = RegExp(
    r'(?:^|[，,：:。！!；;\n])\s*(?:如果|假如|假设|比如|例如|我在举例|打个比方|只是举例|'
    r'(?:[^，,。；;！!\n]{1,16}(?:说|让我转告)|[^，,。；;！!\n]*收到的原文如下)[，,：:\s]+(?:你|请|帮我|替我)*$)',
  );
  // Only the timing clause that governs this delivery applies. A phrase in
  // the quoted body or in a separate narrative sentence cannot schedule it.
  static final _deliveryTime = RegExp(
    r'(?:^|[，,。；;！!\n]|鱼缸岛|岛上)\s*(?:你|请|等到|等)?'
    r'((?:明天|明早|明晚|后天)(?:早上|下午|晚上|上午|中午|傍晚)?'
    r'(?:[0-9零〇一二两三四五六七八九十]{1,3}(?:[:：][0-9]{2}|[点时](?:半|[0-9零〇一二两三四五六七八九十]{1,3}分?)?))?|'
    r'(?:下次|下回)(?:[^。！!\n]{0,32}?(?:遇到|见到|见面)(?:[他她]时?|的时候|时)?)?|改天|以后)'
    r'[，,\s]*(?:你|请|帮我|替我|再|记得|去|到|上|鱼缸岛|岛上)*$',
  );
  static final _delegatedTime = RegExp(
    r'(?:^|[，,。；;！!\n]|鱼缸岛|岛上)\s*(?:你|请|等到|等)?'
    r'((?:明天|明早|明晚|后天)(?:早上|下午|晚上|上午|中午|傍晚)?|下次|下回)'
    r'(?=[^。！!\n]{0,42}(?:回应|打招呼|问好|问声好|回消息|回复))',
  );
  static final _trialConfirmation = RegExp(
    r'^(?:(?:鱼缸岛|岛上|画廊|试画|这张|那张|确认|好的?|可以)[，,\s]*)*'
    r'(?:画吧|画了吧|就画|可以画|去画|开画|画一[张幅下]|那就画|试一下|试一次|试吧|试试|就试)[。！!~～\s]*$',
  );

  // An explicitly quoted addressee is its own token. Surrounding location,
  // relationship and other descriptive words never become part of a name.
  // Do not infer a recipient from a narrative phrase without an actual name.
  static final _placePrefix = RegExp(
    r'^(?:在|去)?(?:鱼缸岛|鲸鱼岛|鱼缸小镇|鲸遇|岛上|岛内|小手机)(?:上|里)?(?:的)?',
  );
  static String? _name(String raw, List<String> literals) {
    final part = raw.trim();
    final last = _mark.allMatches(part).lastOrNull;
    if (last != null) {
      final suffix = part.substring(last.end).trim();
      if (suffix.isEmpty || RegExp(r'^(?:这|那)(?:条鱼|位朋友)$').hasMatch(suffix)) {
        return nickname(literals[int.parse(last[1]!)]);
      }
      return null;
    }
    final name = nickname(part.replaceFirst(_placePrefix, ''));
    if (name.isEmpty ||
        RegExp(
          r'^(?:他|她|它|对方|你|我|自己|大家|朋友们?|[这那](?:条鱼|位朋友|个人)|[他她它]们)$',
        ).hasMatch(name) ||
        RegExp(r'刚才|之前|昨天|刚刚|打招呼|那条鱼|说过话|串门|搭话').hasMatch(name)) {
      return null;
    }
    return name;
  }

  static final _withdraw = RegExp(
    r'^(?:(?:鱼缸岛|鲸鱼岛|岛上|请|你|先|帮我|把|将|[，,。！!\s])*)'
    r'(今天|明天|后天)?(?:先)?(取消|撤回|撤销|别发|不发)?(?:给([^、，,:：。！？\n]{1,64}?)的)?'
    r'(?:回复|回信|回应|私信|发信)?(?:委托|待办|任务|安排|回复|私信|回信)'
    r'[，,\s]*(?:先)?(取消|撤回|撤销|别发|不发)?(?:了)?(?:[，,]等我通知)?[。！!\s]*$',
  );

  factory DshOwner.parse(String user) {
    final literals = <String>[];
    final originals = <String>[];
    final masked = _mask(user, literals, originals);
    final messages = <({String to, String text})>[];
    // Only hide the inbound phrase during recipient discovery. Keep offsets
    // for the original body, timing and conditions, and the full inbox query
    // in the header so that the current sender must still be verified.
    final outbound = masked.replaceAllMapped(
      _inboxQuestion, (match) => '，' * (match.end - match.start),
    );
    final requests = _recipient.allMatches(outbound).toList();
    final outgoing = <(int, int)>{};
    String? literal(String tail, int start) {
      final body = _body.firstMatch(tail);
      if (body != null) {
        outgoing.add((start, start + body.end));
        return literals[int.parse(body[1]!)];
      }
      final match = _plain.firstMatch(tail);
      if (match == null) return null;
      final bodyText = match[1]!;
      final end = _afterRelay.firstMatch(bodyText)?.start ?? bodyText.length;
      outgoing.add((start, start + match.end - bodyText.length + end));
      return bodyText
          .substring(0, end)
          .replaceAllMapped(_mark, (m) => originals[int.parse(m[1]!)])
          .trim();
    }

    final post = _publish.allMatches(masked).toList().singleOrNull;
    final caption = post == null
        ? null
        : literal(masked.substring(post.end), post.end);
    String? addressedBody;
    final times = <String, IslandDeliveryTime>{};
    final waitingFor = <String>{};
    var externalRelay = false;
    final cancel = _withdraw.firstMatch(masked);
    final withdrawal =
        cancel != null && (cancel[2] != null || cancel[4] != null)
        ? (
            to: cancel[3] == null
                ? ''
                : _name(cancel[3]!, literals) ?? cancel[3]!,
            day: switch (cancel[1]) {
              '今天' => 0,
              '明天' => 1,
              '后天' => 2,
              _ => null,
            },
          )
        : null;
    for (final (index, request) in requests.indexed) {
      final target = request.groups([1, 2, 3]).whereType<String>().single;
      final lead = masked.substring(
        index == 0 ? 0 : requests[index - 1].end,
        request.start,
      );
      final time = _deliveryTime.firstMatch(lead)?.group(1);
      final clause = lead.split(RegExp(r'[。！？!?\n]')).last;
      final end = index + 1 < requests.length
          ? requests[index + 1].start
          : masked.length;
      final tail = masked.substring(request.end, end);
      final text = literal(tail, request.end) ?? '';
      final wait = _conditional.hasMatch(clause) ||
          RegExp(r'(?:先|暂时)?(?:别|不要|不用|不必)\s*$').hasMatch(clause) ||
          _relayHold.hasMatch(tail) || _deliveryQuestion.hasMatch(tail);
      final control = lead.split(_clause).last + request[0]!;
      // A paused task or a draft is not a request to send, even if its
      // description starts with the verb 私信 followed by a noun.
      if (_pause.hasMatch(control)) continue;
      if (_other.hasMatch(control)) {
        externalRelay = true;
        continue;
      }
      if (requests.length == 1 &&
          const {
            '他',
            '她',
            '它',
            '对方',
            '这条鱼',
            '那条鱼',
            '这位朋友',
            '那位朋友',
          }.contains(target.trim())) {
        addressedBody = text;
      }
      // A conjunction may be part of a single display name, including its
      // first character. Split it only in an explicitly plural address.
      final plural =
          RegExp(r'分别|各自|各|、').hasMatch(request[0]!) ||
          RegExp(r'\uE001\s*(?:和|以及|与)\s*\uE000').hasMatch(target);
      final targets = plural ? target.split(RegExp('、|和|以及|与')) : [target];
      for (final part in targets) {
        final to = _name(part, literals);
        if (wait) waitingFor.add(to ?? '');
        if (time != null) {
          times[to ?? ''] = IslandTimeRequest.deliveryTime(time);
        }
        if (to != null && to.isNotEmpty) messages.add((to: to, text: text));
      }
    }
    final incomplete =
        requests.isNotEmpty &&
        RegExp(
          r'''(?:说|发|写|原话|内容|正文|私信|消息)[是为，,：:\s]*[“「『‘"＂']''',
        ).hasMatch(masked);
    final hold =
        masked
            .split(_clause)
            .any(
              (part) => _pauseAll.hasMatch(part.replaceAll(RegExp(r'\s+'), '')),
            ) ||
        _standaloneWait.hasMatch(masked.trim());
    final dispatch = _Dispatch.parse(masked, literals, waitingFor);
    final holdMessages =
        incomplete ||
        (externalRelay && messages.isEmpty) ||
        dispatch.held('phone') ||
        waitingFor.contains('') ||
        (requests.isEmpty && (_conditional.hasMatch(masked) ||
            RegExp('私信|带话|回信').hasMatch(masked) && _deliveryQuestion.hasMatch(masked)));
    if (requests.isEmpty) {
      final time = _delegatedTime.firstMatch(masked)?.group(1);
      if (time != null) times[''] = IslandTimeRequest.deliveryTime(time);
    }
    final outside = StringBuffer();
    var offset = 0;
    for (final (start, end)
        in outgoing.toList()..sort((a, b) => a.$1.compareTo(b.$1))) {
      if (start >= offset) outside.write(masked.substring(offset, start));
      if (end > offset) offset = end;
    }
    outside.write(masked.substring(offset));
    final references = outside.toString().replaceAllMapped(
      _mark,
      (m) => nickname(literals[int.parse(m[1]!)]),
    );
    return DshOwner._(
      outside.toString().replaceAll(_mark, '…'),
      references,
      literals,
      messages,
      hold,
      holdMessages,
      dispatch,
      masked,
      times,
      withdrawal,
      _trialConfirmation.hasMatch(masked.trim()),
      caption,
      addressedBody,
    );
  }

  /// Names are typed arguments. In particular, a social message or a post
  /// may legitimately include quotes, separators, times and other names.
  static Map<String, dynamic> argumentsFor(
    String tool,
    Map<String, dynamic> args,
  ) {
    final names = args['names'];
    Object? clean(Object? v) => v is String ? nickname(v) : v;
    if (tool == 'fishbowl_town_friends' ||
        tool == 'app_island_cancel_meet' ||
        tool == 'app_island_status') {
      return {
        ...args,
        if (args.containsKey('to')) 'to': clean(args['to']),
        if (names is List) 'names': names.map(clean).toList(),
      };
    }
    if (tool == 'fishbowl_town_owner' && args['with'] is String) {
      return {...args, 'with': clean(args['with'])};
    }
    if ((tool == 'fishbowl_my_log' || tool == 'app_island_attach') &&
        args['query'] is String) {
      return {...args, 'query': islandNameMentions(args['query'] as String)};
    }
    return args;
  }

  /// The tool and action still come from DSH. Bind a quote only to the
  /// chosen recipient. Keep additional official arguments byte-for-byte
  /// equivalent as JSON, including nested attachments and meet metadata.
  ({Map<String, dynamic> args, List<String> authorized})? delivery(
    String name,
    Map<String, dynamic> args,
  ) {
    args = argumentsFor(name, args);
    if (name == 'fishbowl_town_friends' && args['do'] != 'phone') {
      return _publicDelivery(args);
    }
    if (name == 'fishbowl_town_friends' &&
        args['do'] == 'phone' &&
        messages.isNotEmpty) {
      final matches = messages.where((m) => m.to == args['to']).toList();
      if (matches.isEmpty) return null;
      final choices = matches.map((m) => m.text).toSet();
      if (choices.length > 1 && !choices.contains(args['text'])) return null;
      final text = choices.length == 1
          ? choices.single
          : args['text'] as String;
      if (text.isNotEmpty) {
        return (args: {...args, 'text': text}, authorized: [text]);
      }
    }
    return (args: args, authorized: const <String>[]);
  }
}
