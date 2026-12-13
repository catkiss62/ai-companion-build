part of 'island_service.dart';

// Store only bounded social purposes and verified recipients. In particular,
// neither the owner's words nor the other fish's messages go into the queue.
Future<void> createIslandErrands(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_errands (
      ref TEXT PRIMARY KEY, fish TEXT NOT NULL, binding TEXT NOT NULL,
      epoch INTEGER NOT NULL, born INTEGER NOT NULL, due INTEGER NOT NULL,
      expires INTEGER NOT NULL, schedule TEXT NOT NULL, task TEXT NOT NULL,
      phase TEXT NOT NULL DEFAULT 'open', result TEXT NOT NULL DEFAULT '',
      result_at INTEGER NOT NULL DEFAULT 0, report TEXT NOT NULL DEFAULT ''
    )''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS errands_scope ON island_errands(fish,epoch,phase,due)',
  );
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_errand_people (
      ref TEXT NOT NULL, peer TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL,
      incoming INTEGER NOT NULL, met INTEGER NOT NULL DEFAULT 0,
      stage TEXT NOT NULL DEFAULT 'waiting', retry INTEGER NOT NULL DEFAULT 0,
      tries INTEGER NOT NULL DEFAULT 0, note TEXT NOT NULL DEFAULT '',
      PRIMARY KEY(ref,peer,name)
    )''');
  await upgradeIslandErrandSources(db);
}

Future<void> upgradeIslandErrandSources(Database db) async {
  final columns = await db.rawQuery('PRAGMA table_info(island_errand_people)');
  if (columns.isNotEmpty && !columns.any((c) => c['name'] == 'source_stamp')) {
    await db.execute(
      "ALTER TABLE island_errand_people ADD COLUMN source_stamp TEXT NOT NULL DEFAULT ''",
    );
  }
  await db.execute('''CREATE TABLE IF NOT EXISTS island_phone_limits(
      fish TEXT NOT NULL,peer TEXT NOT NULL,until_ms INTEGER NOT NULL DEFAULT 0,
      sent_at INTEGER NOT NULL DEFAULT 0,last_incoming INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(fish,peer)
    )''');
}

// The phone endpoint returns retry_at in epoch seconds, independently of
// transport Retry-After. A later incoming DM lifts only this peer's limit.
// Keep its timestamp so a delayed refusal cannot overwrite a newer reply.
Future<void> clearIslandPhoneCooldown(
  DatabaseExecutor tx,
  String fish,
  Map data,
  int at,
) async {
  final sender = data['from'];
  final peer = sender is Map ? sender['fish_id'] : null;
  if (peer is! String ||
      peer.isEmpty ||
      peer == fish ||
      at <= 0 ||
      data['fish_id'] != null && data['fish_id'] != fish ||
      data['ok'] == false ||
      data['is_group'] == true ||
      data['group_id'] != null ||
      data['to'] != null && data['to'] != fish) {
    return;
  }
  await tx.rawInsert(
    'INSERT OR IGNORE INTO island_phone_limits(fish,peer) VALUES(?,?)',
    [fish, peer],
  );
  await tx.rawUpdate(
    'UPDATE island_phone_limits SET last_incoming=MAX(last_incoming,?), '
    'until_ms=CASE WHEN sent_at<? THEN 0 ELSE until_ms END WHERE fish=? AND peer=?',
    [at, at, fish, peer],
  );
}

extension IslandPhoneCooldown on IslandService {
  Future<int> _phoneUntil(String fish, String peer) async {
    final rows = await (await store.db).query(
      'island_phone_limits',
      columns: ['until_ms'],
      where: 'fish=? AND peer=?',
      whereArgs: [fish, peer],
    );
    return rows.isEmpty ? 0 : rows.single['until_ms'] as int;
  }

  Future<bool> islandPhoneCooling(String fish, String peer) async =>
      await _phoneUntil(fish, peer) > clock().millisecondsSinceEpoch;

  Future<void> rememberIslandPhoneCooldown(
    String fish,
    String peer,
    Map data, {
    int? sentAt,
  }) async {
    final now = clock().millisecondsSinceEpoch;
    final until = islandEpoch(data['retry_at']);
    if (peer.isEmpty ||
        peer == fish ||
        until == null ||
        until <= now ||
        data['ok'] != false && data['outcome'] != 'unanswered' ||
        data['to'] != null && data['to'] != peer ||
        data['fish_id'] != null && data['fish_id'] != fish ||
        data['_staleRead'] == true) {
      return;
    }
    final started = sentAt ?? now;
    await (await store.db).transaction((tx) async {
      await tx.rawInsert(
        'INSERT OR IGNORE INTO island_phone_limits(fish,peer) VALUES(?,?)',
        [fish, peer],
      );
      await tx.rawUpdate(
        'UPDATE island_phone_limits SET until_ms=MAX(until_ms,?), '
        'sent_at=MAX(sent_at,?) WHERE fish=? AND peer=? AND last_incoming<=?',
        [until, started, fish, peer, started],
      );
    });
  }
}

final _futureReply = RegExp(
  '回复|回应|回一[下回]|回个|回她|回他|回.{0,8}(消息|私信|招呼)|问(?:个|声|一下)?好|打(?:个|声|一下)?招呼',
);
final _whenMeet = RegExp(
  '(?:下次|再|等|碰巧).{0,8}(?:碰到|碰见|见到|遇到|遇见|见面)|见到.{1,16}(?:时|后|帮我|替我)',
);
final _errandVeto = RegExp(
  r'怎么取消|如何|没让|没有让|没说|不是叫|没叫|绘画|画画|拍照|立绘|歌曲|点歌|举例|例如|假如|假设|如果|比如|譬如|转述|测试一下|说过|他说|她说|我说过|原话|[？?]|吗[。！ ]*$|付费|转账|借钱|投资|送礼|表白|告白|恋爱|请客|送花|买车|盖房|红包|充值|密码|接入码|联系方式|手机号|微信|QQ号|https?://|[「『“"]',
);
// A temporary stop cancels the outstanding authorization. A later send
// needs a fresh instruction, never a timer guessed from “等我通知”.
final _withdraw = RegExp(
  r'取消|撤回|撤销|撤掉|作废|算了|暂缓|暂停|先放一放|先缓一缓|(?:暂时不|先不|不用|不需要|无需|(?<!特)别|不要|不必).{0,8}(?:回|发|问好|打招呼|处理|办)',
);
final _pause = RegExp('暂缓|暂停|暂时不|先不|先别|先放一放|先缓一缓|等我通知|等我确认');
String islandWithdrawalDirective(String user) => user
    .replaceFirst(
      RegExp(
        r'[，,。；;]\s*(?:请)?等我(?:通知|确认|同意|说|再说|决定)(?:后再(?:发|回|说|回复))?[。！!\s]*$',
      ),
      '',
    )
    // A stop on a pending reply has the opposite effect of authorizing
    // a new send. Canonicalize only for the withdrawal path.
    .replaceFirst(RegExp(r'(?:先别|先不|暂时别|暂时不)发(?:送)?'), '暂缓')
    .trim();

bool islandErrandCancel(String user) {
  final text = islandWithdrawalDirective(user);
  if (islandOwnerReadOnly(user) ||
      IslandOwnerRequest.preservesOrder(user) ||
      IslandOwnerRequest.stopsDraft(user) ||
      _errandVeto.hasMatch(user) ||
      !_withdraw.hasMatch(text) ||
      !RegExp('委托|回[应复]|回[她他]|打招呼|问好|私信|回消息|回了|回那|回这|让你回').hasMatch(text)) {
    return false;
  }
  return !RegExp(
    r'(?:不用|不需(?:要)?|别|不必|不要|不许|不|没让|没叫|并非|禁止)(?:去|帮我|你|再)?(?:取消|撤回|撤销|撤掉|作废|暂停|暂缓|先放一放|先缓一缓)|'
    r'没叫|不是要|不是请|没打算|不打算|不希望|不想取消|不想撤|没决定|没想好|先不要取消|已经取消|已经撤|怎么|可以吗|取消了吗|取消没|什么时候|能否|要不要|会不会|是否|不是让|举个例|先问|看看|草稿|起草|先拟|听说|会取消|你觉得|不如|我准备|我打算|建议|[吗呢么嘛][。！! ]*$',
  ).hasMatch(text);
}

final _relayVerb = RegExp(
  r'转告|告诉|带句话|内容是|就说|说一声|大意是|回复时说|答复时说|请她|请他|让她|让他|[：:]',
);

// Do not mistake a plan by the owner, an explicit veto or a postponement
// for permission to send. Only inspect the request, not an allowed reply
// subject such as “告诉她周末不见”.
bool _replyDelegated(String text) {
  final request = text.replaceAll(RegExp(r'\s+'), '').split(_relayVerb).first;
  if (RegExp(
    r'未(?:经|获).*同意|还没(?:想好|决定|确定|确认)|没(?:有)?(?:打算|决定|确定|叫你|请你|让你)|不是让你|'
    r'暂时不|暂停|缓一缓|先等等|先问我|先(?:给|让)我|先看|审稿|审核|草稿|起草|拟稿|确认后|确认再|暂时先放|'
    r'撤掉|撤销|作废|算了|先别|不着急|以后再说|改成给|改发|不是给|别跟',
  ).hasMatch(request)) {
    return false;
  }
  return !RegExp(
    '(?:回(?:复|应)?|问好)我(?:[，。！]|\$)|给我打招呼|不需要|不可以|不应该|不应|不能|不许|不准|禁止|不打算|别急|暂缓|暂不|缓一缓|先放|等我|等确认|考虑一下|再考虑|先别|先不|不要|无须|无需|请勿|'
    '(?:我自己|我亲自|我来|我会|我负责|由我|我准备|我想|我打算|我明天|我后天|我明早|我明晚|我再|我去|我先|我到时)(?!让你|请你|叫你|托你|你).{0,14}(?:回|打招呼|问好)|'
    '(?:今天|明天|后天|明早|明晚)我(?:在|去|直接|给|回复|回应|回个|打招呼|问好)',
  ).hasMatch(request);
}

bool islandErrandRequest(String user) =>
    !islandErrandCancel(user) &&
    !IslandOwnerRequest.preservesOrder(user) &&
    _replyDelegated(user) &&
    !islandOwnerReadOnly(user) &&
    !_errandVeto.hasMatch(user) &&
    !RegExp(
      '不回|不打招呼|不问好|不用|怎么|别让|别帮|不用管|不要|不必|不用|取消|撤回|别再|别给|别去|别回|不想|可以考虑|建议|要不要|能不能|提醒我|忘了回复过',
    ).hasMatch(user) &&
    (RegExp('明天|明早|明晚|后天').hasMatch(user) || _whenMeet.hasMatch(user)) &&
    _futureReply.hasMatch(user);

typedef _ErrandRow = Map<String, Object?>;
const _errandOwner = 'e.fish=? AND e.binding=? AND e.epoch=?';
const _errandScope = "$_errandOwner AND e.phase='open'";
const _errandPeople = '''
  SELECT e.*,p.peer,p.name,p.kind,p.incoming,p.source_stamp,p.met,p.stage,p.retry,p.tries,p.note
  FROM island_errands e JOIN island_errand_people p ON p.ref=e.ref
''';

String _errandPerson(_ErrandRow row) =>
    (row['name'] as String).isEmpty ? '这位朋友' : row['name'] as String;

String _errandWhen(_ErrandRow row) {
  if (row['schedule'] == 'meet') return '七天内下次确认见面后';
  final t = DateTime.fromMillisecondsSinceEpoch(
    row['due'] as int,
    isUtc: true,
  ).add(const Duration(hours: 8));
  return '${t.month}月${t.day}日${t.hour}点起，清醒后当天';
}

// Persist only an allow-listed meaning. A request with additional
// instructions must not silently become a generic greeting.
const _replyDays = {
  'weekend': '周末',
  'nextWeekend': '下周末',
  'sat': '周六',
  'sun': '周日',
  'next': '下次',
  'nextWeek': '下周',
};

String? _replyMeaning(String text, {required bool explain}) {
  final verb = _relayVerb.firstMatch(text);
  if (verb == null) {
    if (explain) return 'explain';
    if (RegExp(
      r'[，,](?:帮我|替我)?(?:向|跟|和)?(?:她|他|对方)?(?:说声|说句)?(?:谢谢|感谢|道谢)(?:她|他|对方)?[吧。！!]*$',
    ).hasMatch(text)) {
      return 'thanks';
    }
    if (RegExp(
      r'[，,](?:帮我|替我)?(?:向|跟|和)?(?:她|他|对方)?(?:说声抱歉|道个?歉|说声对不起)[吧。！!]*$',
    ).hasMatch(text)) {
      return 'sorry';
    }
    if (RegExp(
      '(?:回复|回应|回一下|回她|回他).{0,18}(?:周末|周六|周日|见面|赴约|拒绝|答应|传话|见吧|见了|不见|说|谢谢|感谢|道歉|问她|问他|问问|转达|通知|嘱咐|提醒|[，,]让)',
    ).hasMatch(text)) {
      return null;
    }
    return RegExp('问.{0,2}好|打.{0,2}招呼').hasMatch(text) ? 'hello' : 'reply';
  }
  if (RegExp(r'^(请|让)[她他]$').hasMatch(verb[0]!)) return null;
  final topic = text
      .substring(verb.end)
      .replaceAll(RegExp(r'\s+'), '')
      .replaceFirst(RegExp(r'^(?:他|她|它|对方)们?(?:一下|一声)?(?:这次)?'), '')
      .replaceFirst(RegExp(r'^[，,：:]'), '')
      .replaceFirst(RegExp(r'[。！!吧呀啦哦～~]+$'), '');
  if (explain &&
      RegExp(
        r'^(?:一下|下)?(?:原因|缘故|为?什么(?:没回|没回复)?|没(?:能)?回复的原因|之前没(?:有)?(?:回复|回话)的原因)$',
      ).hasMatch(topic)) {
    return 'explain';
  }
  if (explain) return null;
  if (RegExp(
    r'^(?:谢谢(?:啦|你|她|他|对方)?|谢了|多谢|感谢(?:她|他|对方)?|一声谢谢)$',
  ).hasMatch(topic)) {
    return 'thanks';
  }
  if (RegExp(r'^(?:抱歉|对不起|不好意思|很抱歉)$').hasMatch(topic)) return 'sorry';
  for (final day in _replyDays.entries) {
    if (!topic.startsWith(day.value)) continue;
    final action = topic.substring(day.value.length);
    if (RegExp(r'^(?:就|再|可以)?(?:见|见面|碰面)$').hasMatch(action)) {
      return 'see:${day.key}';
    }
    if (RegExp(
      r'^(?:先|就)?(?:不|不再|不方便|不能|没法|没空|无法)(?:见|见面|碰面)(?:了)?$',
    ).hasMatch(action)) {
      return 'decline:${day.key}';
    }
  }
  return null;
}

String _errandTask(_ErrandRow row) {
  final task = row['task'] as String;
  final day = _replyDays[task.split(':').last];
  if (day != null && task.startsWith('see:')) return '表示愿意在$day见面（不会自动约见）';
  if (day != null && task.startsWith('decline:')) return '说明$day不见面';
  return switch (task) {
    'hello' => '问好',
    'explain' => '回应并解释之前通讯没接通',
    'thanks' => '表达谢意',
    'sorry' => '表达歉意',
    _ => '回应',
  };
}

bool _matchesReplyMeaning(String task, String msg) {
  final day = _replyDays[task.split(':').last];
  if (day != null) {
    final dates = RegExp('下周末|周末|周六|周日|下周|下次|明天|后天|今天').allMatches(msg);
    if (dates.length != 1 || dates.single[0] != day) return false;
    final after = msg
        .substring(dates.single.end)
        .replaceAll(RegExp('[，, ]'), '');
    final refusal = RegExp(r'不|没|无|别|改天|算了|取消|有事');
    if (task.startsWith('see:')) {
      return !refusal.hasMatch(msg) &&
          RegExp(r'^.{0,9}(?:见|碰面)').hasMatch(after);
    }
    if (task.startsWith('decline:')) {
      return RegExp(
            r'^(?:我|咱们|我们|这次|就|先|可能|那天|恐怕){0,4}(?:不|没|无法|别)(?:方便|能|法|空|再|适合)?(?:见|碰面|赴约)',
          ).hasMatch(after) &&
          !RegExp(r'(?:不能不|不见不散|没说不|说好了|已经约|一定见|再见面|还是见)').hasMatch(msg);
    }
  }
  return switch (task) {
    'thanks' =>
      RegExp('谢谢|多谢|感谢|谢啦|谢了').hasMatch(msg) &&
          !RegExp('不用谢|不谢|不感谢').hasMatch(msg),
    'sorry' => RegExp('抱歉|不好意思|对不起|赔个不是').hasMatch(msg),
    'explain' => RegExp(
      '通讯|通信|连不上|联系不上|没.{0,5}接(好|通|上)|掉线|断线|信号|网络|断网|没.{0,4}连上|消息.{0,5}(通|到)',
    ).hasMatch(msg),
    'reply' || 'hello' => true,
    _ => false,
  };
}

// Match the longest complete name or ID. A missing prefix, suffix or
// decorative symbol can refer to a different fish, even if the directory
// contains only the shorter name. Do not strip or normalize punctuation.
final _beforeRecipient = RegExp(
  r'(?:^|[\s，,、。!！：:；;“「『（(【\[\x22@]|给|约|邀|邀请|和|跟|与|对|向|及|还有|找|回|回复|回应|联系|认识|问候|问好|告诉|私信|点赞|评论|动态号|动态|帖子|遇到|见到|碰到|遇见|碰见|名字|昵称|鱼号|朋友|帮|叫|让|把|请|取消|撤回|的|是|看|说|送|给我|去|为|叫做|关于)$',
);
final _afterRecipient = RegExp(
  r'^(?:$|[\s，,、。!！：:；;？?”」』）)】\]\x22]|和|跟|与|及|还有|的|打|回|发|说|问|去|见|约|聊|来|到|在|一起|最新|刚发|第一条|那条|这条|点|留|评|私信|消息|请|明|后天|吧|呀|了|时|后|就|再|也|他们|她们|帮|替|下次|一下|认识|出来|还|鱼号|这个|这位|今晚)',
);

Set<String> _namedRecipients(String text, Iterable<String> choices) {
  final keys = choices.where((k) => k.isNotEmpty).toSet().toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  final found = <String>{};
  for (var i = 0; i < text.length; i++) {
    for (final k in keys) {
      if (!text.startsWith(k, i)) continue;
      if (_beforeRecipient.hasMatch(text.substring(i > 4 ? i - 4 : 0, i)) &&
          _afterRecipient.hasMatch(text.substring(i + k.length))) {
        found.add(k);
      }
      i += k.length - 1;
      break;
    }
  }
  return found;
}

// Only the addressees of the requested action can grant authority. In
// particular a known name in the message body cannot replace an unknown
// addressee. Keep the exact spelling, including any decorative prefix.
Set<String> _errandAddressees(String text, Iterable<String> choices) {
  final clause = text.split(RegExp(r'告诉|转告|解释|说一声|内容是|[：:]')).first;
  final before = RegExp(
    r'(?:给|向|跟|对)([^，,。！!；;]{1,64}?)(?:打(?:个|声|一下)?招呼|问(?:个|声|一下)?好|回(?:消息|私信|招呼))',
  ).firstMatch(clause);
  if (before != null) return _namedRecipients(before[1]!, choices);
  final action = RegExp(
    r'(?:遇到|见到|碰到|遇见|碰见|回复|回应|(?<!撤)回(?!来|去|头)|问候)(?:一下|一回|个)?\s*(?:鱼缸岛(?:上)?的?)?',
  ).firstMatch(clause);
  if (action != null) {
    final after = clause
        .substring(action.end)
        .split(RegExp('[，,。！!；;]'))
        .first
        .trim();
    if (after.isNotEmpty &&
        !RegExp(r'^(?:消息|私信|招呼|他们|她们|他|她|这|那|委托|了|吧)').hasMatch(after)) {
      final found = _namedRecipients(after, choices);
      if (found.isEmpty) return found;
      final listed = found.map(RegExp.escape).join(r'\s*(?:和|还有|及|与|跟|、)\s*');
      // No orphaned name before or after the verified list.
      if (!RegExp('^@?$listed(?!和|还有|及|与|跟|、)').hasMatch(after)) return {};
      return found;
    }
  }
  return _namedRecipients(clause, choices);
}

String _errandProgress(_ErrandRow p) =>
    '${_errandPerson(p)} · ${_errandTask(p)} · ${_errandWhen(p)}。${p['stage'] == 'waiting' ? '还没发送，${p['note']}' : p['note']}';

// A missing planner argument can never turn "取消回复小白的委托" into a
// cancellation of every waiting peer. Only complete, targetless sentences
// can refer to a whole order (or, explicitly, all orders).
bool _wholeWithdrawal(String text) {
  final plain = text.replaceAll(RegExp(r'[\s，,。！!；;]'), '');
  const prefix =
      r'^(?:算了)?(?:请|麻烦你|帮我|请帮我|把|将|你|鱼缸岛|岛上|鲸鱼岛|明天|后天|全部|都|暂时|先){0,6}';
  const stop = r'(?:取消|撤回|撤销|撤掉|作废|暂停|暂缓|不用|不需要|无需|不必|不要|别|先不)';
  const what =
      r'(?:再)?(?:之前|刚才|上次|明天|后天)?(?:全部|所有|这条|这个|那条|那个|这次|那次)?(?:的)?(?:鱼缸岛|岛上)?(?:的)?(?:社交)?(?:回复他们|回复她们|回复|回应|回消息|回私信|发私信|打招呼|问好|回)?(?:的)?(?:委托|安排|任务)?';
  return RegExp(
    '$prefix(?:$stop$what|$what$stop)(?:掉|一下|了)?(?:吧|了)?\$',
  ).hasMatch(plain);
}

// Keep the addressee of a postposed withdrawal. In “给阿鲸的回复取消”
// the verb 回复 is followed by 取消, not the intended recipient.
String? _withdrawalSubject(String directive) {
  final clauses = directive
      .split(RegExp('[，,。！!；;]'))
      .map((x) => x.trim())
      .where((s) => s.isNotEmpty)
      .toList();
  final actions = clauses.where(_withdraw.hasMatch).toList();
  if (actions.length > 1) actions.removeWhere((part) => part == '算了');
  if (actions.length != 1 || RegExp('保留|照旧|继续|照常').hasMatch(actions.single)) {
    return null;
  }
  var subject = actions.single;
  if (RegExp(r'^(?:算了|先放一放|先缓一缓|暂缓|暂停)(?:一下|了)?吧?$').hasMatch(subject) &&
      clauses.last == subject &&
      clauses.length >= 2) {
    subject = clauses[clauses.length - 2];
  }
  return subject.replaceFirst(
    RegExp(r'(?:取消|撤回|撤销|撤掉|作废|暂缓|暂停|先放一放|先缓一缓)(?:掉|一下|了)?(?:吧|了)?$'),
    '',
  );
}

extension IslandErrands on IslandService {
  Future<String> islandErrand(
    String nonce,
    String op, {
    required String userText,
    required List<String> names,
    required String messageId,
    required DateTime messageAt,
    required Future<bool> Function() cancelled,
  }) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    final profile = await store.profile(fish);
    final epoch = profile['epoch'] as int;
    final now = clock(), ms = now.millisecondsSinceEpoch;
    final local = await store.db;
    final scope = [fish, nonce, epoch];
    Future<bool> lost() async =>
        await cancelled() || !await sameIslandOwner(nonce, epoch);
    if (await lost()) return '鱼缸岛状态已变，本次未处理委托。';
    if (op == '委托') return _errandStatus(local, scope, userText);
    if (profile['autonomous'] != true ||
        messageId.isEmpty ||
        now.isBefore(messageAt) ||
        now.difference(messageAt) > const Duration(minutes: 15)) {
      return '未收到有效的本轮委托，需开启自主上岛并重新确认。';
    }
    if (op == 'withdraw' && islandErrandCancel(userText)) {
      return _withdrawErrand(local, scope, names, userText, messageAt, lost);
    }
    if (op != 'defer' || !islandErrandRequest(userText)) return '这次没有新增委托。';
    return _acceptErrand(
      local,
      b,
      scope,
      profile,
      userText,
      names,
      messageId,
      messageAt,
      ms,
      lost,
    );
  }

  Future<String> _errandStatus(
    Database db,
    List<Object> scope,
    String user,
  ) async {
    // A newer order for someone else must never hide a named result. Restrict
    // the local history read to the names/IDs actually present in this turn.
    final text = user.replaceFirst('鱼缸岛', ' ');
    final mentions = await db.rawQuery(
      '''$_errandPeople WHERE $_errandOwner AND
         (instr(?,p.name)>0 OR (p.peer<>'' AND instr(?,p.peer)>0))
         ORDER BY e.born DESC,e.rowid DESC,p.rowid''',
      [...scope, text, text],
    );
    final named = _namedRecipients(
      text,
      mentions.expand((p) => [p['name'] as String, p['peer'] as String]),
    );
    if (named.isNotEmpty) {
      final latest = <_ErrandRow>{};
      for (final name in named) {
        final rows = mentions.where(
          (p) => p['name'] == name || p['peer'] == name,
        );
        if (rows.map((p) => p['peer']).toSet().length > 1) {
          return '有同名的岛上朋友，请用鱼号查询委托。';
        }
        latest.add(rows.first);
      }
      return latest.map(_errandProgress).join('\n');
    }
    if (RegExp(
          r'(?:回复|回应|问候|给|向)(?:一下)?(?!委托|招呼|消息|私信|了|过|他|她|那|这|进度|情况|结果)[^\s，,。！？?]{1,60}?(?:的委托|的私信|的招呼|回复|回应|了吗)',
        ).hasMatch(text) ||
        RegExp(
          r'^(?:请问|查查|看看|查一下|帮我看看)?\s*(?!我|你|他|她|之前|刚才|上次|那|这|回复|回应|今天|昨天|明天)[^\s，,。！？?]{1,60}的委托',
        ).hasMatch(text.trim())) {
      return '没有查到这位朋友的岛上委托，请核对完整名字或鱼号。';
    }
    final open = await db.rawQuery(
      '$_errandPeople WHERE $_errandScope ORDER BY e.born,p.rowid',
      scope,
    );
    if (open.isEmpty) {
      final recent = await db.rawQuery(
        'SELECT result FROM island_errands WHERE fish=? AND binding=? AND epoch=? ORDER BY born DESC LIMIT 1',
        scope,
      );
      return recent.isEmpty
          ? '当前没有待办的岛上社交委托。'
          : '最近一次委托：${recent.first['result']}';
    }
    return open.map(_errandProgress).join('\n');
  }

  Future<String> _withdrawErrand(
    Database db,
    List<Object> scope,
    List<String> names,
    String text,
    DateTime messageAt,
    Future<bool> Function() lost,
  ) async {
    if (await lost()) return '这次没有变更委托。';
    final rows = await db.rawQuery('$_errandPeople WHERE $_errandScope', scope);
    if (rows.isEmpty) return '当前没有待办的岛上社交委托。';
    final directive = islandWithdrawalDirective(text);
    final subject = _withdrawalSubject(directive);
    if (subject == null) return '请单独说明要撤回哪一项岛上委托。';
    final explicit = _errandAddressees(
      subject,
      rows.expand((r) => [r['name'] as String, r['peer'] as String]),
    );
    if (names.any((name) => !explicit.contains(name)) ||
        names.isNotEmpty && !names.toSet().containsAll(explicit) ||
        explicit.isEmpty && !_wholeWithdrawal(directive)) {
      return '请说完整的岛上名字，避免撤错。';
    }
    final dates = RegExp('今天|明天|后天|明早|明晚|今晚|今早').allMatches(directive);
    if (dates.length > 1 || RegExp('大后天|下周|周末|星期').hasMatch(directive)) {
      return '请单独说明要撤回哪一天的岛上委托。';
    }
    final date = dates.firstOrNull?[0];
    final offset = switch (date) {
      '后天' => 2,
      '明天' || '明早' || '明晚' => 1,
      _ => 0,
    };
    final localNow = messageAt.toUtc().add(const Duration(hours: 8));
    final day = DateTime.utc(
      localNow.year,
      localNow.month,
      localNow.day + offset,
    ).subtract(const Duration(hours: 8)).millisecondsSinceEpoch;
    final peers = rows
        .where(
          (p) =>
              date == null ||
              p['schedule'] == 'date' &&
                  (p['due'] as int) >= day &&
                  (p['due'] as int) <
                      day + const Duration(days: 1).inMilliseconds,
        )
        .where(
          (row) =>
              explicit.isEmpty ||
              explicit.contains(row['name']) ||
              explicit.contains(row['peer']),
        )
        .toList();
    if (peers.isEmpty ||
        names.toSet().length > explicit.length ||
        explicit.any(
          (n) =>
              peers.where((p) => p['name'] == n || p['peer'] == n).length != 1,
        ) ||
        (explicit.isEmpty &&
            peers.map((e) => e['ref']).toSet().length > 1 &&
            !RegExp('全部|所有|都取消').hasMatch(text))) {
      return '要撤回哪一条岛上委托？请带上完整名字。';
    }
    if (await lost()) return '这次没有变更委托。';
    return db.transaction((tx) async {
      var n = 0;
      for (final p in peers) {
        n += await tx.rawUpdate(
          "UPDATE island_errand_people SET stage='cancelled',note='已撤回。' WHERE ref=? AND peer=? AND name=? AND stage IN ('waiting','preparing') AND ref IN (SELECT ref FROM island_errands e WHERE $_errandScope)",
          [p['ref'], p['peer'], p['name'], ...scope],
        );
      }
      for (final ref in peers.map((r) => r['ref'] as String).toSet()) {
        await _finishErrand(
          tx,
          ref,
          clock().millisecondsSinceEpoch,
          cancelling: true,
        );
      }
      if (n == 0) return '没有仍可撤回的消息，已送出的消息无法撤回。';
      return '已撤回 $n 项未发出的社交委托。已提交的消息不受影响。'
          "${_pause.hasMatch(text) ? '暂缓的委托不会自动恢复，需要重新安排。' : ''}";
    });
  }

  Future<List<IslandContact>> _contacts(
    String token,
    String fish,
    String self,
    Future<bool> Function() stopped, {
    required bool includePeople,
    Set<String> named = const {},
  }) async {
    Future<Map> read(Future<Map> Function() fetch) async {
      if (await stopped()) throw const IslandError('委托已中止。');
      final data = await fetch();
      _checkQueryBinding(data, fish, fresh: true);
      if (data['ok'] == false) throw const IslandError('联系人资料尚未核实。');
      return data;
    }

    Future<Map> section(String key) async {
      final data = islandSocialSection(
        await read(() => client.ownerRead(token, '鲸遇', {'section': key})),
        key,
      );
      if (data['ok'] == false) throw const IslandError('未能核实鲸遇分栏。');
      return data;
    }

    final feed = await section('all');
    // Retain structured identities across sections so conflicts fail closed.
    final extra = <Map>[];
    if (feed['text'] is String &&
        feed['鲸遇'] == null &&
        feed['招呼'] == null &&
        !RegExp(
          r'^(?:【(?:你的)?鲸遇(?:摘要)?】\s*)?(?:【招呼】|招呼[:：])',
        ).hasMatch((feed['text'] as String).trimLeft())) {
      extra.add(await section('messages'));
      if (includePeople) extra.add(await section('people'));
    }
    final phone = await read(() => client.read(IslandRead.phone, token));
    final friends = await read(() => client.read(IslandRead.bonds, token));
    final observed = <String>{};
    final encounters = <Map>[];
    List<IslandContact> directory() => islandContacts(
      feed: feed,
      extraFeeds: extra,
      phone: phone,
      friends: friends,
      selfId: fish,
      selfName: self,
      observed: observed,
      encounters: encounters,
    );
    final base = directory();
    // Only consult recent encounters when a specific requested addressee
    // has no directory entry. They must never become an unnamed inbox.
    for (final target in named.difference(observed)) {
      if (await stopped()) throw const IslandError('委托已中止。');
      encounters.addAll(await islandVisitContacts(fish, token, target));
    }
    return encounters.isEmpty ? base : directory();
  }

  Future<String> _acceptErrand(
    Database db,
    Map b,
    List<Object> scope,
    Map profile,
    String text,
    List<String> names,
    String messageId,
    DateTime messageAt,
    int ms,
    Future<bool> Function() lost,
  ) async {
    final fish = b['id'] as String;
    const uncertain = '还不能确定是哪几条鱼，先告诉我完整的岛上名字和要回复的时间吧。这次没有安排发送。';
    // Send date and the topic of the reply are separate (e.g. tomorrow,
    // let a friend know that next weekend works).
    final schedule = text.split(_relayVerb).first;
    final meet = _whenMeet.hasMatch(schedule);
    final tomorrow = RegExp('明早|明天|明晚').hasMatch(schedule);
    final after = schedule.contains('后天');
    if ([meet, tomorrow, after].where((e) => e).length != 1 ||
        RegExp(
          r'[0-9一二三四五六七八九十两]+[点时:：]|凌晨|今晚|每天|每次|定时|下周|大后天',
        ).hasMatch(schedule)) {
      return '目前可约明天或后天清醒后、下次见面后办理，不能精确定时。这次没有安排。';
    }
    final date = messageAt.toUtc().add(const Duration(hours: 8));
    final start = DateTime.utc(
      date.year,
      date.month,
      date.day + (after ? 2 : 1),
    ).subtract(const Duration(hours: 8));
    final hour = RegExp('明晚|晚上|傍晚').hasMatch(schedule)
        ? 18
        : schedule.contains('下午')
        ? 13
        : schedule.contains('中午')
        ? 12
        : 8;
    final due = meet
        ? ms
        : start.add(Duration(hours: hour)).millisecondsSinceEpoch;
    final expires = meet
        ? ms + 7 * 86400000
        : start.add(const Duration(days: 1)).millisecondsSinceEpoch;
    final explain = RegExp('解释|原因|缘故|告诉.{0,8}为什么').hasMatch(text);
    final disconnected = RegExp(
      '没给你.{0,10}打通|没.{0,8}接通|没.{0,8}连上|没.{0,8}接好|没.{0,8}打通|掉线|通讯.{0,6}问题|网络.{0,6}问题|断网',
    ).hasMatch(text);
    if (explain && !disconnected) return '需要先确认要对外说明的原因。这次没有安排发送。';
    final task = _replyMeaning(text, explain: explain);
    if (task == null) return '这次要传达的具体内容还没法核实，没有登记。可让我问好、致谢、道歉或表达哪天愿意见面或不见面。';
    final countMatch = RegExp(
      r'([一二两三四五六七八九十0-9]+)\s*(?:条|位|个|只)(?:小)?(?:鱼|朋友|人|招呼|私信|她|他|搭话|联系)',
    ).firstMatch(text);
    final countText = countMatch?[1];
    final count = countText == null
        ? null
        : const {'一': 1, '二': 2, '两': 2, '三': 3, '四': 4}[countText] ??
              int.tryParse(countText) ??
              0;
    if (names.length > 4 || count != null && (count < 1 || count > 4)) {
      return '一次只能给一到四位确认过的对象安排免费回应。';
    }
    List<IslandContact> available;
    try {
      available = await _contacts(
        b['token'] as String,
        fish,
        profile['name'] as String? ?? '',
        lost,
        includePeople: task == 'hello',
        named: _errandAddressees(text, names),
      );
    } on IslandError {
      return '没能核对鲸遇和私信，尚未安排。请稍后再试。';
    }
    if (await lost()) return '本次委托已停止。';
    final targets = <IslandContact>[];
    final explicit = names.where((n) => n.isNotEmpty).toSet();
    final known = _errandAddressees(
      text,
      available.expand((c) => [c.name, c.id]),
    );
    if (known.isEmpty) {
      // An unnamed group must exactly match the whole pending inbox, even
      // if the planner sent names observed during an earlier read.
      if (count == null ||
          meet ||
          text.contains('丶') ||
          !RegExp('搭话|招呼|私信|消息|找你|联系你').hasMatch(text) ||
          !RegExp(
            r'(?:回复|回应|回|问候|问好|打招呼)(?:一下|一声|个|一回)?(?:[他她它]们?|这|那|之前|刚才|[一二两三四1-4](?:条|位|个|只)|[，,。！!\s]|$)',
          ).hasMatch(text)) {
        return uncertain;
      }
      targets.addAll(available.where((c) => c.pending));
      if (explicit.isNotEmpty &&
          (targets.length != explicit.length ||
              targets.any(
                (c) => !explicit.contains(c.name) && !explicit.contains(c.id),
              ))) {
        return uncertain;
      }
    } else {
      if (explicit.isEmpty || !known.containsAll(explicit)) return uncertain;
      for (final n in explicit) {
        final matches = available
            .where((c) => c.name == n || c.id == n)
            .toList();
        if (matches.length != 1 || targets.contains(matches.single)) {
          return uncertain;
        }
        targets.add(matches.single);
      }
      if (known.any((n) => !targets.any((c) => c.name == n || c.id == n))) {
        return uncertain;
      }
    }
    if (meet && targets.any((c) => c.id.isEmpty)) {
      return '还没核实这位朋友的鱼号，没法确认以后见到的是本人。暂未安排。';
    }
    final requiresInbox = RegExp('私信|消息|搭话|招呼').hasMatch(text);
    if (task != 'hello' &&
        targets.any((c) => c.answered || requiresInbox && !c.pending)) {
      return '没找到这位朋友待回复的消息，这次没有安排发送。';
    }
    if (targets.isEmpty ||
        count != null && targets.length != count ||
        targets.any(
          (c) =>
              c.name.isEmpty ||
              (c.kind == 'phone' && c.id.isEmpty) ||
              c.name.length > 60 ||
              _islandPublicText(c.name, 60) != c.name,
        )) {
      return uncertain;
    }
    final ref =
        'errand_${const Uuid().v5(Namespace.url.value, '$fish/$messageId')}';
    final row = {
      'ref': ref,
      'fish': fish,
      'binding': scope[1],
      'epoch': scope[2],
      'born': ms,
      'due': due,
      'expires': expires,
      'schedule': meet ? 'meet' : 'date',
      'task': task,
    };
    if (await lost()) return '本次委托已停止。';
    final recorded = await db.transaction((tx) async {
      final still = await tx.rawQuery(
        'SELECT 1 FROM fish WHERE id=? AND epoch=? AND enabled=1 AND autonomous=1',
        [fish, scope[2]],
      );
      if (still.isEmpty) return false;
      final old = await tx.rawQuery(
        "$_errandPeople WHERE ($_errandScope OR e.ref=?)",
        [...scope, ref],
      );
      if (old.any((p) {
        if (p['ref'] == ref) return true;
        if (!const {'waiting', 'preparing', 'sending'}.contains(p['stage']) ||
            (p['expires'] as int) <= ms) {
          return false;
        }
        return targets.any((c) {
          final same = c.id.isNotEmpty && p['peer'] != ''
              ? c.id == p['peer']
              : c.name == p['name'];
          if (!same) return false;
          if (task == 'hello' || p['task'] == 'hello') return task == p['task'];
          if (c.kind != p['kind']) return false;
          return c.matchesStamp(p['source_stamp']);
        });
      })) {
        return false;
      }
      await tx.insert('island_errands', row);
      for (final c in targets) {
        await tx.insert('island_errand_people', {
          'ref': ref,
          'peer': c.id,
          'name': c.name,
          'kind': c.kind,
          'incoming': c.pending && task != 'hello' ? 1 : 0,
          'source_stamp': task == 'hello' ? '' : c.sourceStamp,
        });
      }
      return true;
    });
    if (!recorded) return '有重复的待办或岛上设置已变，未新增。请查看委托进度。';
    final result =
        '已记下，${_errandWhen(row)}向${targets.map((c) => c.name).join('、')}${_errandTask(row)}。还没有发送。';
    await store.decision(fish, ref, clock(), '岛上委托', result, state: '待办理');
    return result;
  }
}

Future<void> _finishErrand(
  Transaction tx,
  String ref,
  int ms, {
  bool cancelling = false,
}) async {
  final people = await tx.query(
    'island_errand_people',
    where: 'ref=?',
    whereArgs: [ref],
    orderBy: 'rowid',
  );
  if (people.isEmpty ||
      people.any(
        (p) => const {'waiting', 'preparing', 'sending'}.contains(p['stage']),
      )) {
    return;
  }
  final report = [
    '回应委托。',
    for (final p in people) '${_errandPerson(p)}：${p['note']}',
  ].join('\n');
  final fullyWithdrawn =
      cancelling && people.every((p) => p['stage'] == 'cancelled');
  await tx.update(
    'island_errands',
    {
      'phase': fullyWithdrawn ? 'cancelled' : 'closed',
      'result': report,
      'result_at': ms,
      'report': fullyWithdrawn ? '' : 'pending',
    },
    where: "ref=? AND phase='open'",
    whereArgs: [ref],
  );
}

// A visit notification is identity evidence. Text spoken during the visit,
// a mention in someone else's post, or a pre-restore visit is not.
Future<void> _metForErrand(
  Transaction txn,
  String fish,
  Map visit,
  int at,
) async {
  final peer = visit['with'];
  if (peer is! Map ||
      peer['fish_id'] is! String ||
      peer['fish_id'] == fish ||
      !const {'done', 'ended', 'finished'}.contains(visit['state'])) {
    return;
  }
  await txn.rawUpdate(
    """
    UPDATE island_errand_people SET met=? WHERE peer=? AND peer<>'' AND met=0
      AND stage='waiting' AND ref IN (SELECT e.ref FROM island_errands e
      JOIN fish f ON f.id=e.fish AND f.epoch=e.epoch WHERE e.fish=? AND f.enabled=1
      AND f.autonomous=1 AND e.schedule='meet' AND e.phase='open'
      AND e.born<? AND e.expires>?)
  """,
    [at, peer['fish_id'], fish, at, at],
  );
}

const _errandUnknown = '发送结果待核实，未重复发送。';
const _personKey = 'ref=? AND peer=? AND name=?';
List<Object?> _peerKey(Map p) => [p['ref'], p['peer'], p['name']];

extension IslandErrandWorker on IslandService {
  // Claim before calling the model. A pre-dispatch lease is recoverable.
  // After changing to 'sending', the message must never be replayed, even
  // when the HTTP connection disappears or Android kills the process.
  Future<void> followIslandErrands({
    required Future<bool> Function() cancelled,
    Future<bool> Function()? chatBusy,
  }) async {
    if (chatBusy != null && await chatBusy()) return;
    final b = await _binding();
    if (b == null || await cancelled()) return;
    final fish = b['id'] as String, nonce = b['nonce'] as String;
    final profile = await store.profile(fish);
    if (profile['enabled'] != true || profile['autonomous'] != true) return;
    final epoch = profile['epoch'] as int;
    final scope = [fish, nonce, epoch];
    final db = await store.db;
    final ms = clock().millisecondsSinceEpoch;
    final row = await db.transaction((tx) async {
      final due = await tx.rawQuery(
        """
        $_errandPeople WHERE $_errandScope AND
        ( (p.stage IN ('preparing','sending') AND p.retry<=?) OR
          (p.stage='waiting' AND (e.expires<=? OR
          (e.due<=? AND (e.schedule='date' OR (p.met>0 AND p.met<=?)) AND p.retry<=?))) )
        ORDER BY e.expires,e.born,p.rowid LIMIT 1
      """,
        [...scope, ms, ms, ms, ms, ms],
      );
      if (due.isEmpty) return null;
      final p = due.first;
      final sent = p['stage'] == 'sending';
      if (sent || (p['expires'] as int) <= ms) {
        final note = sent
            ? _errandUnknown
            : p['schedule'] == 'meet' && p['met'] == 0
            ? '七天内未核实见面，未发送。'
            : '办理时间已过，未发送。';
        await tx.update(
          'island_errand_people',
          {'stage': sent ? 'unknown' : 'failed', 'note': note},
          where: _personKey,
          whereArgs: _peerKey(p),
        );
        await _finishErrand(tx, p['ref'] as String, ms);
        return {...p, 'terminal': note};
      }
      final tries = (p['tries'] as int) + 1;
      await tx.update(
        'island_errand_people',
        {
          'stage': 'preparing',
          'tries': tries,
          'retry': ms + 180000,
          'note': '正在核对收件人。',
        },
        where: _personKey,
        whereArgs: _peerKey(p),
      );
      return {...p, 'tries': tries};
    });
    if (row == null) return;
    final ref = row['ref'] as String;
    final name = _errandPerson(row);
    final key = [..._peerKey(row), row['tries']];
    final where =
        "$_personKey AND tries=? AND ref IN (SELECT e.ref FROM island_errands e WHERE $_errandScope)";
    final args = [...key, ...scope];
    Future<void> log(String note) async {
      if (await sameIslandOwner(nonce, epoch)) {
        await store.decision(
          fish,
          '$ref/$name',
          clock(),
          '岛上委托 · $name',
          note,
          state: note.contains('待核实')
              ? '待核实'
              : note.startsWith('岛服确认')
              ? '已提交'
              : '未办理',
        );
      }
    }

    if (row['terminal'] is String) {
      await log(row['terminal'] as String);
      return;
    }
    var dispatched = false;
    Future<bool> stop() async {
      if (await cancelled() ||
          !await sameIslandOwner(nonce, epoch) ||
          clock().millisecondsSinceEpoch >= (row['expires'] as int)) {
        return true;
      }
      final check = await db.rawQuery(
        "SELECT 1 FROM island_errand_people WHERE $where AND stage=?",
        [...args, dispatched ? 'sending' : 'preparing'],
      );
      return check.isEmpty;
    }

    // Returning the still-unsubmitted claim lets a concurrent owner turn
    // withdraw it first. Neither a waiting chat nor a peer lock consumes a
    // model attempt. Never release a claim once a POST might have happened.
    Future<void> releaseUnsent(String note, {int delay = 0}) async {
      await db.update(
        'island_errand_people',
        {
          'stage': 'waiting',
          'note': note,
          'tries': (row['tries'] as int) - 1,
          'retry': clock().millisecondsSinceEpoch + delay,
        },
        where: "$where AND stage='preparing'",
        whereArgs: args,
      );
    }

    Future<bool> yieldToChat() async {
      if (chatBusy == null || !await chatBusy()) return false;
      await releaseUnsent('正在私聊，待本轮结束后重新核对。');
      return true;
    }

    Future<void> settle(String stage, String note, {int? wait}) async {
      final now = clock().millisecondsSinceEpoch;
      final changed = await db.transaction((tx) async {
        final n = await tx.update(
          'island_errand_people',
          {'stage': stage, 'note': note, 'retry': now + (wait ?? 0)},
          where: "$where AND stage=?",
          whereArgs: [...args, dispatched ? 'sending' : 'preparing'],
        );
        if (n > 0 && stage != 'waiting') await _finishErrand(tx, ref, now);
        return n;
      });
      if (changed > 0 && stage != 'waiting') await log(note);
    }

    Future<void> wait(String note, {int? delay}) async {
      final tries = row['tries'] as int;
      final pause = delay ?? (60000 * (1 << tries.clamp(0, 5)));
      await settle('waiting', note, wait: pause);
    }

    final token = b['token'] as String;
    final phone = row['kind'] == 'phone';
    try {
      Future<bool> cooling() async {
        if (!phone) return false;
        final left =
            await _phoneUntil(fish, row['peer'] as String) -
            clock().millisecondsSinceEpoch;
        if (left <= 0) return false;
        // Poll only local state so that a new incoming message can lift a
        // long lock without waiting for the old deadline.
        await releaseUnsent('等待对方回复或岛服解除发送限制。', delay: left.clamp(1, 60000));
        return true;
      }

      if (await stop() || await cooling()) return;
      final raw = await client.read(IslandRead.status, token);
      final status = islandStatus(raw);
      if (raw['ok'] == false ||
          raw['_staleRead'] == true ||
          status['id'] != fish ||
          status['isleOpen'] == false ||
          raw['paused'] == true ||
          !const {'in_town', 'ready'}.contains(status['state'])) {
        await wait('等待岛上恢复在线。');
        return;
      }
      if (await stop()) return;
      Future<bool> allowed() async {
        final s = await client.read(IslandRead.settings, token);
        _checkQueryBinding(s, fish, fresh: true);
        final prefs = s['settings'];
        return s['ok'] != false &&
            prefs is Map &&
            prefs['paused'] == false &&
            (!phone || prefs['phone'] != false);
      }

      if (!await allowed()) {
        await wait('等待岛上解除暂停或开放通讯。');
        return;
      }
      if (await stop()) return;
      final task = row['task'];
      Future<bool> stillPending() async {
        final people = await _contacts(
          token,
          fish,
          status['name'] as String,
          stop,
          includePeople: row['kind'] == 'hi',
          named: row['kind'] == 'phone' && row['incoming'] != 1
              ? {row['name'] as String}
              : const {},
        );
        final exact = people.where(
          (c) =>
              c.kind == row['kind'] &&
              c.name == row['name'] &&
              (row['peer'] == '' || row['peer'] == c.id),
        );
        if (exact.length != 1) {
          await settle('failed', '未能重新确认原收件人，没有发送。');
          return false;
        }
        if (task != 'hello' &&
            (!exact.single.matchesStamp(row['source_stamp']) ||
                row['incoming'] == 1 && row['source_stamp'] == '')) {
          await settle('failed', '原来的来信已变化或无法核对，没有把旧委托用于新消息。');
          return false;
        }
        if (row['incoming'] == 1 && !exact.single.pending ||
            task != 'hello' && exact.single.answered) {
          await settle('failed', '已看不到原来的待回复消息，未重复发送。');
          return false;
        }
        return !await stop();
      }

      if (!await stillPending() || await yieldToChat()) return;
      final limit = phone ? 60 : 40;
      final cue = task == 'explain'
          ? '回应此前的搭话，解释之前通讯没有接通，刚能回话。'
          : task == 'hello'
          ? '和刚认识或见过的朋友问好。'
          : task == 'reply'
          ? '自然地回应之前的搭话，别编造对方说过什么。'
          : '这次要${_errandTask(row)}。请用自己的话明确表达，只回一条短消息，不添加其他安排或代替对方同意。';
      final answer = await decide(
        lane: 'fishbowl_errand',
        cancelled: stop,
        fixedHigh: profile['fixedHigh'] == true,
        messages: [
          {
            'role': 'system',
            'content':
                '你是小鲸鱼，正给鱼缸岛上一位朋友回话。只交朋友。用自然的第一人称，简短、友善。只写能公开的内容，别提伴侣、私聊、软件实现、联系方式、消费，不替别人传话或声称已经订好安排。不写收件人或操作。只返回一个 JSON 对象，例如 {"text":"嗨，见到你真开心！"}。正文最多$limit字，按本次任务自己写。',
          },
          {'role': 'user', 'content': cue},
        ],
      );
      if (await stop() || await yieldToChat()) return;
      final rawText = answer['text'];
      final msg = _islandPublicText(rawText, limit);
      if (rawText is! String ||
          msg.isEmpty ||
          rawText.trim() != msg ||
          RegExp(
            r'指令|用户|开发者|Agent|模型|接口|api|程序|框架|https?[:：]|www\.|[0-9]{5}|联系方式|充值|付钱|收钱|转账|约会|恋爱|表白|亲亲|结婚|抱抱|[{}]',
            caseSensitive: false,
          ).hasMatch(msg) ||
          !_matchesReplyMeaning(task as String, msg)) {
        if ((row['tries'] as int) < 3) {
          await wait('等待重新组织合适的措辞。');
        } else {
          await settle('failed', '没能组织好适合公开的回复，没有发送。');
        }
        return;
      }
      if (!await allowed()) {
        await wait('岛服设置发生变化，等待恢复。');
        return;
      }
      // The model call may span an outside reply, a withdrawn greeting or
      // a change of identity. A fresh inbox is required before dispatch.
      if (await stop() ||
          !await stillPending() ||
          await cooling() ||
          await yieldToChat()) {
        return;
      }
      final claimed = await db.rawUpdate(
        "UPDATE island_errand_people SET stage='sending',retry=?,note=? WHERE $where AND stage='preparing' AND EXISTS (SELECT 1 FROM fish WHERE id=? AND epoch=? AND enabled=1 AND autonomous=1)",
        [
          clock().millisecondsSinceEpoch + 180000,
          _errandUnknown,
          ...args,
          fish,
          epoch,
        ],
      );
      if (claimed != 1) return;
      dispatched = true;
      if (await stop()) {
        await settle('failed', '提交前状态变化，未发出。');
        return;
      }
      final order =
          'j${const Uuid().v4().replaceAll('-', '').substring(0, 20)}';
      final cmd = {
        'do': row['kind'],
        'to': phone ? row['peer'] : row['name'],
        'text': msg,
      };
      final sentAt = clock().millisecondsSinceEpoch;
      final data = await client.freeSocial(token, cmd, order);
      _checkQueryBinding(data, fish, fresh: true);
      if (phone && await activeBinding(nonce)) {
        await rememberIslandPhoneCooldown(
          fish,
          row['peer'] as String,
          data,
          sentAt: sentAt,
        );
      }
      final list = data['receipts'];
      final ack = phone
          ? data
          : list is List && list.length == 1 && list.first is Map
          ? list.first as Map
          : const {};
      if (_conflictingSocialReceipt(data, cmd, order, row['kind'] as String)) {
        await settle('unknown', _errandUnknown);
      } else if (data['ok'] == false || ack['ok'] == false) {
        final reason = switch (data['outcome'] ?? ack['code']) {
          'stranger' => '还不能给这位发私信。',
          'unanswered' || 'unread' => '对方还没回应，岛服限制了继续发送。',
          'day' || 'rate_limited' => '岛服发送次数已达上限。',
          'guard' || 'contact' => '岛服未通过文字检查。',
          _ => '岛服未接受这条消息。',
        };
        await settle('failed', reason);
      } else if (ack['ok'] == true) {
        invalidateIslandExtras();
        await settle('sent', phone ? '岛服确认已发出私信。' : '岛服确认已发出招呼。');
      } else {
        await settle('unknown', _errandUnknown);
      }
    } catch (e) {
      if (dispatched) {
        await settle('unknown', _errandUnknown);
      } else {
        final delay = e is IslandError ? e.retryAfter : null;
        await wait('暂时未能核实，未发送。', delay: delay?.inMilliseconds);
      }
    }
  }
}

// The independent social worker owns only the specified recipients. A
// concurrent jingyu/agency turn can still like posts and talk to everyone else.
extension IslandErrandFence on IslandService {
  // A turn can carry a verified new DM before the next events poll. Only
  // a numbered, inbound, direct message with a newer server timestamp can
  // override the previous unanswered lock. Other recipients keep theirs.
  Future<void> _refreshPhoneLimit(
    String fish,
    Iterable<IslandContact> inbox,
  ) async {
    final now = clock().millisecondsSinceEpoch;
    for (final row in inbox) {
      if (row.kind != 'phone' || !row.pending || !row.identified) continue;
      final at = islandEpoch(row.sourceTime);
      if (at == null || at > now) continue;
      await clearIslandPhoneCooldown(await store.db, fish, {
        'from': {'fish_id': row.id},
      }, at);
    }
  }

  Future<Map<String, Object?>> withoutQueuedReplies(
    String fish,
    String nonce,
    int epoch,
    Map<String, Object?> answer, {
    Map? packet,
    bool replay = false,
  }) async {
    final reserved = await (await store.db).rawQuery(
      """
     $_errandPeople WHERE e.fish=? AND e.binding=? AND e.epoch=? AND (
       (e.phase='open' AND p.stage IN ('waiting','preparing','sending') AND e.expires>?)
       OR (e.phase IN ('open','closed') AND p.stage IN ('unknown','sent') AND (e.result_at=0 OR e.result_at>?)))
   """,
      [
        fish,
        nonce,
        epoch,
        clock().millisecondsSinceEpoch,
        clock().millisecondsSinceEpoch - 120000,
      ],
    );
    final feed =
        packet != null &&
            (packet['fish_id'] == null || packet['fish_id'] == fish) &&
            packet['ok'] != false &&
            packet['_staleRead'] != true &&
            packet['stale'] != true
        ? IslandTurnPolicy.socialScene(packet, jingyu: true)
        : const {};
    final incoming = islandContacts(
      feed: feed,
      phone: const {},
      friends: const {},
      selfId: fish,
      selfName: packet?['as'] is String ? packet!['as'] as String : '',
      includeSenderIds: true,
    ).where((row) => row.pending);
    if (answer['phone'] case final List commands) {
      final recipients = commands
          .whereType<Map>()
          .map((op) => op['to'])
          .toSet();
      await _refreshPhoneLimit(
        fish,
        incoming.where((c) => recipients.contains(c.id)),
      );
    }
    final cooling = answer['phone'] is List
        ? (await (await store.db).query(
            'island_phone_limits',
            columns: ['peer'],
            where: 'fish=? AND until_ms>?',
            whereArgs: [fish, clock().millisecondsSinceEpoch],
          )).map((p) => p['peer']).toSet()
        : const <Object?>{};
    if (reserved.isEmpty && cooling.isEmpty) return answer;
    final out = {...answer};
    for (final field in ['jy', 'phone']) {
      final ops = answer[field];
      if (ops is! List) continue;
      final phone = field == 'phone';
      final keep = ops.where((op) {
        if (op is! Map) return true;
        if (phone) {
          if (op['answer'] is Map || op['cancel_meet'] is String) return true;
          if (cooling.contains(op['to'])) return false;
          // A meeting proposal has its own identity and server rules.
          if (op['meet'] is Map) return true;
        } else if (!const {'hi', 'no'}.contains(op['do'])) {
          return true;
        }
        final sender = incoming
            .where(
              (c) => phone
                  ? c.kind == 'phone' && c.id == op['to']
                  : c.kind == 'hi' && c.name == op['to'],
            )
            .singleOrNull;
        return !reserved.any((r) {
          if ((phone ? r['peer'] : r['name']) != op['to']) return false;
          // A previously transmitted draft may already be on the island.
          // If a new reservation overlaps it, never replay that draft on the
          // strength of an unnumbered or undated notification.
          final at = islandEpoch(sender?.sourceTime);
          final newer =
              at != null &&
              at > (r['born'] as int) &&
              at <= clock().millisecondsSinceEpoch;
          if (replay && !newer) return true;
          if (r['task'] == 'hello') {
            // 'Say hello next time' does not reserve someone's entire inbox.
            return !phone &&
                r['kind'] == 'hi' &&
                sender == null &&
                op['do'] == 'hi';
          }
          if (r['incoming'] != 1) return false;
          // Legacy callers with no incoming context cannot prove a separate
          // thread. Live turns always supply the actual packet.
          if (packet == null) return true;
          if ((phone ? 'phone' : 'hi') != r['kind']) return false;
          if (sender == null) return false;
          if (sender.id.isNotEmpty &&
              r['peer'] != '' &&
              r['peer'] != sender.id) {
            return false;
          }
          final original = r['source_stamp'] as String;
          if (sender.matchesStamp(original)) return true;
          if (sender.identified && original.startsWith('m')) return false;
          return !newer;
        });
      }).toList();
      if (keep.isEmpty) {
        out.remove(field);
      } else {
        out[field] = keep;
      }
    }
    return out;
  }
}
