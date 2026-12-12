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
bool islandErrandCancel(String user) =>
    !islandOwnerReadOnly(user) &&
    !_errandVeto.hasMatch(user) &&
    RegExp(
      '取消|撤回|不用.{0,5}回|别.{0,5}回|不必.{0,5}回|不要.{0,5}回|不用.{0,8}问好|别.{0,8}打招呼|算了',
    ).hasMatch(user) &&
    RegExp('委托|回[应复]|回[她他]|打招呼|问好|私信|回消息|回了|回那|回这').hasMatch(user) &&
    !RegExp(
      '不要撤回|别去撤回|别去取消|不许取消|不许撤回|没叫|怎么|可以吗|取消了吗|取消没|什么时候|能否|要不要|别取消|不取消|不用取消|不要取消|不撤回|不用撤回|别撤回',
    ).hasMatch(user);

bool islandErrandRequest(String user) =>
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
  SELECT e.*,p.peer,p.name,p.kind,p.incoming,p.met,p.stage,p.retry,p.tries,p.note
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

String _errandTask(_ErrandRow row) => switch (row['task']) {
  'hello' => '问好',
  'explain' => '回应并解释之前通讯没接通',
  _ => '回应',
};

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
  return RegExp(
    r'^(?:算了)?(?:请|麻烦你|帮我|请帮我)?(?:鱼缸岛|岛上)?(?:全部|都)?(?:取消|撤回|不用|不必|不要|别)(?:再)?(?:之前|刚才|上次|明天|后天)?(?:全部|所有|这条|这个|那条|那个|这次|那次)?(?:的)?(?:鱼缸岛|岛上)?(?:的)?(?:社交)?(?:回复|回应|回消息|回私信|打招呼|问好|回|回复他们|回复她们)?(?:的)?(?:委托|安排|任务)?(?:了|吧)?$',
  ).hasMatch(plain);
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
      return _withdrawErrand(local, scope, names, userText, lost);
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
    Future<bool> Function() lost,
  ) async {
    if (await lost()) return '这次没有变更委托。';
    final rows = await db.rawQuery('$_errandPeople WHERE $_errandScope', scope);
    if (rows.isEmpty) return '当前没有待办的岛上社交委托。';
    final clauses = text.split(RegExp('[，,。！!；;]'));
    final withdrawals = clauses.where(RegExp('取消|撤回|不用|不必|不要|别').hasMatch);
    if (withdrawals.length != 1 ||
        RegExp('保留|照旧|继续|照常').hasMatch(withdrawals.single)) {
      return '请单独说明要撤回哪一项岛上委托。';
    }
    final explicit = _errandAddressees(
      withdrawals.single,
      rows.expand((r) => [r['name'] as String, r['peer'] as String]),
    );
    if (names.any((name) => !explicit.contains(name)) ||
        names.isNotEmpty && !names.toSet().containsAll(explicit) ||
        explicit.isEmpty && !_wholeWithdrawal(text)) {
      return '请说完整的岛上名字，避免撤错。';
    }
    final peers = rows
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
            rows.map((e) => e['ref']).toSet().length > 1 &&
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
      return n == 0 ? '没有仍可撤回的消息，已送出的消息无法撤回。' : '已撤回 $n 项未发出的社交委托。已提交的消息不受影响。';
    });
  }

  Future<List<IslandContact>> _contacts(
    String token,
    String fish,
    String self,
    Future<bool> Function() stopped, {
    required bool includePeople,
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
    return islandContacts(
      feed: feed,
      extraFeeds: extra,
      phone: phone,
      friends: friends,
      selfId: fish,
      selfName: self,
    );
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
    final meet = _whenMeet.hasMatch(text);
    final tomorrow = RegExp('明早|明天|明晚').hasMatch(text);
    final after = text.contains('后天');
    if ([meet, tomorrow, after].where((e) => e).length != 1 ||
        RegExp(
          r'[0-9一二三四五六七八九十两]+[点时:：]|凌晨|今晚|每天|每次|定时|下周|大后天',
        ).hasMatch(text)) {
      return '目前可约明天或后天清醒后、下次见面后办理，不能精确定时。这次没有安排。';
    }
    final date = messageAt.toUtc().add(const Duration(hours: 8));
    final start = DateTime.utc(
      date.year,
      date.month,
      date.day + (after ? 2 : 1),
    ).subtract(const Duration(hours: 8));
    final hour = RegExp('明晚|晚上|傍晚').hasMatch(text)
        ? 18
        : text.contains('下午')
        ? 13
        : text.contains('中午')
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
    final task = explain
        ? 'explain'
        : RegExp('问.{0,2}好|打.{0,2}招呼').hasMatch(text)
        ? 'hello'
        : 'reply';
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
      if (old.any(
        (p) =>
            p['ref'] == ref ||
            targets.any(
              (c) =>
                  c.name == p['name'] || c.id.isNotEmpty && c.id == p['peer'],
            ),
      )) {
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
  }) async {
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
      if (await stop()) return;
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
        if (row['incoming'] == 1 && !exact.single.pending ||
            task != 'hello' && exact.single.answered) {
          await settle('failed', '已看不到原来的待回复消息，未重复发送。');
          return false;
        }
        return !await stop();
      }

      if (!await stillPending()) return;
      final limit = phone ? 60 : 40;
      final cue = task == 'explain'
          ? '回应此前的搭话，解释之前通讯没有接通，刚能回话。'
          : task == 'hello'
          ? '和刚认识或见过的朋友问好。'
          : '自然地回应之前的搭话，别编造对方说过什么。';
      final answer = await decide(
        lane: 'fishbowl_errand',
        cancelled: stop,
        fixedHigh: profile['fixedHigh'] == true,
        messages: [
          {
            'role': 'system',
            'content':
                '你是小鲸鱼，正给鱼缸岛上一位朋友回话。只交朋友。用自然的第一人称，简短、友善。只写能公开的内容，别提伴侣、私聊、软件实现、联系方式、消费或约定，不替别人传话。不写收件人或操作。只返回一个 JSON 对象，例如 {"text":"嗨，见到你真开心！"}。正文最多$limit字，按本次任务自己写。',
          },
          {'role': 'user', 'content': cue},
        ],
      );
      if (await stop()) return;
      final rawText = answer['text'];
      final msg = _islandPublicText(rawText, limit);
      if (rawText is! String ||
          msg.isEmpty ||
          rawText.trim() != msg ||
          RegExp(
            r'指令|用户|开发者|Agent|模型|接口|api|程序|框架|https?[:：]|www\.|[0-9]{5}|联系方式|充值|付钱|收钱|转账|约会|恋爱|表白|亲亲|结婚|抱抱|[{}]',
            caseSensitive: false,
          ).hasMatch(msg) ||
          (task == 'explain' &&
              !RegExp(
                '通讯|通信|连不上|联系不上|没.{0,5}接(好|通|上)|掉线|断线|信号|网络|断网|没.{0,4}连上|消息.{0,5}(通|到)',
              ).hasMatch(msg))) {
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
      if (await stop() || !await stillPending()) return;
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
      final data = await client.freeSocial(token, cmd, order);
      _checkQueryBinding(data, fish, fresh: true);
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
  Future<Map<String, Object?>> withoutQueuedReplies(
    String fish,
    String nonce,
    int epoch,
    Map<String, Object?> answer,
  ) async {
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
    if (reserved.isEmpty) return answer;
    final out = {...answer};
    for (final field in ['jy', 'phone']) {
      final ops = answer[field];
      if (ops is! List) continue;
      final keep = ops
          .where(
            (op) =>
                op is! Map ||
                (field == 'jy' && !const {'hi', 'no'}.contains(op['do'])) ||
                (field == 'phone' && op['answer'] is Map) ||
                !reserved.any(
                  (r) => r['name'] == op['to'] || r['peer'] == op['to'],
                ),
          )
          .toList();
      if (keep.isEmpty) {
        out.remove(field);
      } else {
        out[field] = keep;
      }
    }
    return out;
  }
}
