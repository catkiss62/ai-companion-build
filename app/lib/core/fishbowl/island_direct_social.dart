part of 'island_service.dart';

/// §3h is also available on demand. A private-chat request has no island
/// turn to carry its result. Give each action a stable, opaque reference and
/// reserve it against the same ledger as ordinary autonomous activity.
extension IslandDirectSocial on IslandService {
  static const _labels = {
    'gift': '送礼物',
    'note': '登日报',
    'trip': '请朋友出游',
    'party': '办聚会',
    'no': '婉拒认识',
    'post': '发配图动态',
  };
  static bool handles(String op, Map args) =>
      _labels.containsKey(op) && (op != 'post' || args.containsKey('photo'));

  Future<String> directSocial(
    String nonce,
    String op,
    Map args,
    String messageId, {
    required String userText,
    required Future<bool> Function() cancelled,
    List<String> recent = const [],
  }) async {
    if (!handles(op, args) || messageId.isEmpty || messageId.length > 160) {
      return '本次社交请求还未核实。';
    }
    final order = _DirectOrder(op, args, userText, recent);
    if (!order.requested) return '我还没确认你现在要办这件事，没有提交。';
    final binding = await _require(nonce, enabled: true);
    final fish = binding['id'] as String, token = binding['token'] as String;
    final profile = await store.profile(fish, at: clock());
    final epoch = profile['epoch'] as int;
    if (profile['autonomous'] != true || profile['websitePaused'] == true) {
      return '岛上行动已暂停，未提交。';
    }
    final db = await store.db;
    Future<String?> saved() async =>
        (await db.query(
              'island_social_sends',
              columns: ['result'],
              where: 'fish=? AND message=?',
              whereArgs: [fish, messageId],
              limit: 1,
            )).firstOrNull?['result']
            as String?;
    final previous = await saved();
    if (previous != null) return previous;
    Future<bool> lost() async =>
        await cancelled() || !await sameIslandOwner(nonce, epoch);
    if (await lost()) return '社交操作已停止。';
    final start = clock();
    final paid = op != 'no' && op != 'post';
    Future<Map> read(IslandRead path) async {
      final page = await client.read(path, token);
      _checkQueryBinding(page, fish, fresh: true);
      if (page['ok'] == false || page['stale'] == true || page['on'] == false) {
        throw const IslandError('岛服暂时未开放这项操作。');
      }
      return page;
    }

    final pages = await Future.wait([
      read(IslandRead.status),
      read(IslandRead.settings),
      if (paid) read(IslandRead.social),
      if (paid && op != 'note' ||
          op == 'note' && (args['to'] != null || order.directedNote))
        read(IslandRead.bonds),
    ]);
    final status = islandStatus(Map<String, dynamic>.from(pages[0]));
    final settings = pages[1]['settings'];
    if (status['id'] != fish ||
        !const {'ready', 'in_town'}.contains(status['state']) ||
        status['isleOpen'] == false ||
        pages[0]['paused'] == true ||
        settings is! Map ||
        settings['paused'] != false) {
      return '岛服已暂停或状态未核实，未提交。';
    }
    if (await lost()) return '社交操作已停止。';
    final Map<String, Object?> fields;
    final Map<String, Object?>? charge;
    var coinComponent = 0;
    final action = op == 'note' ? 'paper_note' : op;
    try {
      if (paid) {
        final social = pages[2];
        final daily = settings['day_cap_cents'];
        if (settings['social_day_cents'] == 0 ||
            settings['social_day_cents_effective'] == 0 ||
            daily != null && (daily is! int || daily <= 0) ||
            !_mediaCny(social) ||
            social['enabled'] == false) {
          return '岛服当前未开放这项社交消费或今日没有可用额度。';
        }
        final roster = pages.length > 3 ? pages[3]['friends'] : const [];
        fields = order.social(roster is List ? roster : const [], fish, social);
        final quote = order.quote(fields, social);
        final coins = islandMicros(quote['coin']);
        final rate = islandMicros(
          profile['coinRateDay'] ?? profile['coinRateEstimate'],
        );
        final cost = coins != null && rate != null && rate > 0
            ? ((BigInt.from(coins) * BigInt.from(rate) + BigInt.from(999999)) ~/
                      BigInt.from(1000000))
                  .toInt()
            : islandMicros(quote['yuan']);
        final left = islandMicros(social['今天还能花']);
        final balance = islandMicros(status['piggy']);
        if (left == 0 ||
            coins == null && balance == 0 ||
            cost != null &&
                (left != null && cost > left ||
                    coins == null && balance != null && cost > balance)) {
          return '本次总价超过了岛服可用的社交额度或饭票余额。';
        }
        // An available ordinary action may be settled only on receipt.
        // A per-request price ceiling or a media add-on needs an actual quote.
        if (cost == null && fields.containsKey('photo') ||
            !order.withinPrice(cost, profile)) {
          return '未能核实合影费用或指定的最高价，未提交。';
        }
        if (daily is int) {
          final spent = _verifiedSpend(
            fish,
            status,
            await read(IslandRead.spending),
          );
          if (spent != null &&
              (spent >= daily * 10000 ||
                  cost != null && spent + cost > daily * 10000)) {
            return '未能确认本次费用在官网日限内，没有下单。';
          }
        }
        charge = {'kind': action, ...quote};
        if (coins != null) coinComponent = cost ?? 0;
      } else {
        charge = null;
        if (settings['jingyu'] == false) return '岛服已关闭鲸遇。';
        if (op == 'post') {
          fields = order.post(
            _islandImages(await read(IslandRead.album), fish),
          );
        } else {
          final requests = await client.ownerRead(token, '鲸遇', {
            'section': 'messages',
          });
          _checkQueryBinding(requests, fish, fresh: true);
          fields = order.decline(
            islandContacts(
              feed: islandSocialSection(requests, 'messages'),
              phone: const {},
              friends: const {},
              selfId: fish,
              selfName: status['name'] as String? ?? '',
            ),
          );
        }
      }
    } on _DirectOrderIssue catch (e) {
      return e.message;
    }
    if (await lost() || _islandSpendDay(clock()) != _islandSpendDay(start)) {
      return '状态或日期已变，未提交。';
    }
    final ref =
        'ds_${const Uuid().v5(Namespace.url.value, 'direct-social/$fish/$messageId').replaceAll('-', '')}';
    const unknown = '待核对社交回执，先不重复发送。';
    final claimed = await db.rawUpdate(
      'INSERT OR IGNORE INTO island_social_sends(fish,message,ref,result,at) '
      'SELECT ?,?,?,?,? FROM fish WHERE id=? AND enabled=1 AND autonomous=1 AND epoch=?',
      [
        fish,
        messageId,
        ref,
        unknown,
        clock().millisecondsSinceEpoch,
        fish,
        epoch,
      ],
    );
    if (claimed != 1) return (await saved()) ?? '操作已停止，未发送。';
    final label = _labels[op]!;
    final photo = fields.containsKey('photo') && paid;
    bool staged = false, dispatched = false, embedded = false;
    Future<String> finish(String result, String state) async {
      await db.update(
        'island_social_sends',
        {'result': result},
        where: 'fish=? AND ref=?',
        whereArgs: [fish, ref],
      );
      await store.decision(
        fish,
        'social:$ref',
        clock(),
        '鱼缸岛 · $label',
        result,
        state: state,
      );
      return result;
    }

    Future<String> refused() async {
      if (paid) await store.rejectCoinTurn(fish, ref, epoch);
      if (embedded) await _releaseEmbedded(fish, ref);
      return finish('岛服未受理这次$label。', '未办成');
    }

    try {
      if (charge != null) {
        final now = clock();
        if (photo) {
          embedded = await _reserveEmbedded(
            fish,
            ref,
            {op: fields},
            epoch,
            charge: charge,
          );
          if (!embedded) return await finish('合照额度、报价或订单未核实。', '未提交');
          // The shared media reservation adds the live group-photo quote.
          final fullCost = islandMicros(charge['yuan']);
          final fullPrice = fullCost == null ? null : fullCost + coinComponent;
          if (fullPrice == null || !order.withinPrice(fullPrice, profile)) {
            return await finish('含合影的总价不符合指定的最高价，未提交。', '未提交');
          }
        }
        staged = await store.stageTurn(
          fish,
          ref,
          {'action': 'none'},
          now.millisecondsSinceEpoch + 30000,
          now,
          coinIntent: charge,
          coinEpoch: epoch,
        );
        if (!staged) return await finish('本次超出岛上预算或订单已经处理。', '未提交');
      }
      if (await lost() ||
          paid &&
              !await store.dispatch(
                fish,
                ref,
                epoch,
                expectedSent: 0,
                now: clock(),
              )) {
        return await finish('账号、权限或额度已变化，没有发送。', '未提交');
      }
      dispatched = true;
      final reply = paid
          ? await client.socialOrder(token, fish, ref, fields)
          : await client.socialFeedAction(token, ref, fields);
      if (reply['_staleRead'] == true ||
          reply['stale'] == true ||
          reply['fish_id'] != null && reply['fish_id'] != fish ||
          reply['ref'] != null && reply['ref'] != ref ||
          reply['do'] != null && reply['do'] != op ||
          reply['to'] != null && reply['to'] != fields['to'] ||
          reply['receipt_pending'] == true) {
        return await finish(unknown, '待核对');
      }
      if (!paid) {
        if (_conflictingSocialReceipt(reply, fields, ref, op)) {
          return await finish(unknown, '待核对');
        }
        final receipts = reply['receipts'];
        final ack = receipts is List ? receipts.firstOrNull : null;
        if (reply['ok'] == false || ack is Map && ack['ok'] == false) {
          return await refused();
        }
        if (ack is! Map ||
            ack['ok'] != true ||
            ack['do'] != op ||
            ack['fish_id'] != null && ack['fish_id'] != fish ||
            ack['photo'] != null && ack['photo'] != fields['photo']) {
          return await finish(unknown, '待核对');
        }
      } else {
        final price = reply['price_yuan'] ?? reply['spent_yuan'];
        final fee = islandMicros(price);
        final coinFee = islandMicros(reply['spent_coin'] ?? reply['paid_coin']);
        if (reply['ok'] == false &&
            !const {
              'paid',
              'done',
              'pending',
              'making',
            }.contains(reply['state']) &&
            reply['receipt'] == null &&
            reply['order_id'] == null &&
            [
              'price_yuan',
              'spent_yuan',
              'spent_coin',
              'paid_coin',
              'amount_yuan',
              'amount_coin',
            ].every((k) => reply[k] == null || islandMicros(reply[k]) == 0)) {
          return await refused();
        }
        if (reply['ok'] != true ||
            !_mediaCny(reply) ||
            ((fee ?? 0) <= 0 && (coinFee ?? 0) <= 0) ||
            const {
              'refused',
              'failed',
              'cancelled',
              'pending',
              'refunded',
            }.contains(reply['state']) ||
            op == 'gift' &&
                reply['item'] != null &&
                reply['item'] != fields['item']) {
          return await finish(unknown, '待核对');
        }
        await IslandCoinLedger.observe(db, fish, clock(), {
          'turn': ref,
          'kind': 'purchase',
          'finalState': 'done',
          if ((coinFee ?? 0) > 0)
            'coins': reply['spent_coin'] ?? reply['paid_coin']
          else
            'yuan': price,
        });
        if (embedded) await _markEmbedded(fish, ref, reply);
        await store.markAnswered(fish, ref, label, clock());
      }
      invalidateIslandExtras();
      return await finish(
        '岛服确认已提交$label。${photo ? '合照交付以相册和回执为准。' : ''}',
        '已提交',
      );
    } on IslandError catch (e) {
      if (!dispatched) return await finish('没有核实岛上资料，本次未提交。', '未提交');
      if (e.turnRefused || e.status == 404) return await refused();
      return await finish(unknown, '待核对');
    } finally {
      if (!dispatched) {
        if (staged) await store.releaseCoinTurn(fish, ref);
        if (embedded) await _releaseEmbedded(fish, ref);
      }
    }
  }
}

class _DirectOrderIssue implements Exception {
  final String message;
  const _DirectOrderIssue(this.message);
}

/// Data from an island page supplies identity/price only. The current owner's
/// instruction supplies the action and destinations, never the previous chat.
class _DirectOrder {
  _DirectOrder(this.op, this.args, this.input, this.recent);
  final String op, input;
  final Map args;
  final List<String> recent;
  static final _quote = RegExp(r'“([^“”]+)”|「([^「」]+)」|"([^"]+)"');
  late final String header = IslandOwnerRequest.actionText(
    input,
  ).replaceAll(_quote, '〔正文〕').replaceAll(RegExp(r'\s+'), '');
  static const _gifts = {'贺卡', '一束小花', '贝壳风铃', '小夜灯', '星星瓶', '鲸鱼抱枕', '八音盒'};
  static const _places = {
    'beach': ['海边', '海滩', '沙滩'],
    'pier': ['码头', '码头看日落'],
    'aquarium': ['水族馆', '海洋馆'],
  };
  static const _venues = {
    'cafe': ['咖啡馆', '海风咖啡馆', '咖啡店'],
    'sweet': ['甜品铺', '贝壳甜品铺', '甜品店'],
    'beach': ['海边', '篝火'],
    'square': ['广场', '小舞台'],
  };
  static const _sizes = {'一行': 20, '加框': 40, '头条心意': 60};
  static const _reason = '生日|和好|恭喜|谢谢|想你了|就是想送';

  bool get requested {
    if (input.isEmpty ||
        IslandOwnerRequest.blocked(input) ||
        islandOwnerReadOnly(header) ||
        IslandOwnerRequest.message(input) != null ||
        RegExp(
          r'不许|不要|不可以|禁止|假设|假如|如果|转述|举例|她说|他说|只问|只是想问|先别|别再|(?:不|别|不用|不必|没有让|没让|不是让|暂缓|取消)(?:帮我|给|替我|去|现在|再|邀请|请|拒绝|婉拒|送|发|登|办|组|传)|改成|换成|改给|等会|以后|下次|(?:明天|后天|有空|改天)(?:再|记得|请|帮|送|给|去|约|找|登|发|组织|邀请)|先看|草稿|确认后|先写|不发|撤销|算了|[？?]|吗[。！!]*$',
        ).hasMatch(header)) {
      return false;
    }
    return switch (op) {
      'gift' =>
        RegExp(r'送|赠').hasMatch(header) &&
            !RegExp('发消息|发私信|转送|发送给').hasMatch(header),
      'note' =>
        RegExp(r'日报|登报').hasMatch(header) &&
            RegExp('登|发|刊|写|投').hasMatch(header),
      'trip' =>
        RegExp('邀请|请|带|出游|出行').hasMatch(header) &&
            RegExp('出游|去|玩|游玩|旅游').hasMatch(header),
      'party' =>
        RegExp('聚会|聚餐|组局|派对|生日会|庆功宴|聚一聚').hasMatch(header) &&
            RegExp('组织|办|开|请|邀请|组局|召集|聚一聚|安排').hasMatch(header),
      'no' => RegExp('婉拒|拒绝|回绝|不想认识|拒收').hasMatch(header),
      'post' =>
        RegExp(
              r'(?:发(?:布)?|晒|分享)(?:一条|个|条|到|在|一下|一张|公开|鲸遇){0,4}(?:动态|鲸遇)|鲸遇(?:上|里)?[，,]?(?:发(?:布)?|晒|分享)|(?:发|晒|分享).{0,18}(?:到|在)鲸遇',
            ).hasMatch(header) &&
            RegExp(
              '照片|相片|相册|配图|那张|合照|合影|旧照|al_[0-9a-f]{16}',
            ).hasMatch(header) &&
            !RegExp(
              '现拍|新拍一张|拍张|拍一张|发给|给我看看|仅限|仅自己|仅熟客|只给|不要公开|私信|私发|发了|发过|发的|看到',
            ).hasMatch(header),
      _ => false,
    };
  }

  String word(Object? value, int n, String need) {
    final s = _islandPublicText(value, n);
    if (s.isEmpty || s != value) throw _DirectOrderIssue(need);
    return s;
  }

  // The model may compose the public line, but cannot substitute another
  // text for a literal, expose credentials, or recycle private snippets.
  String line(String key, int n, {String fallback = '', bool literal = true}) {
    final text = args[key] ?? fallback;
    final quotes = _quote.allMatches(input);
    final q = quotes.isNotEmpty ? quotes.last : null;
    final body = q == null ? null : q[1] ?? q[2] ?? q[3];
    // A nearby quote can just be private context (e.g. a friend's words).
    // Only an explicitly designated line overrides the private-chat filter.
    final exact =
        literal &&
        q != null &&
        body != null &&
        RegExp(
          r'(?:配文|配字|留言|写上|就说|祝福语|内容|附言|赠言|题词|字样|写|标题|主题|发布动态|发鲸遇动态|登报祝福)(?:是|为|用)?[：:，,\s]*$',
        ).hasMatch(input.substring(0, q.start));
    if (!exact && text != '' && body != null && body == text) {
      throw const _DirectOrderIssue('请明确这句引文是要公开的正文。');
    }
    if (exact && text != '' && text != body) {
      throw const _DirectOrderIssue('要发的原话和拟发文字不一致，没有发送。');
    }
    if (!exact && text == '') return '';
    final s = word(exact ? body : text, n, '要公开的内容不完整、过长或含私密信息，未提交。');
    if (!exact && IslandTurnPolicy.echoes(s, [...recent, input])) {
      throw const _DirectOrderIssue('内容和私聊有重合，请用引号说明要公开的文字。');
    }
    return s;
  }

  bool withinPrice(int? price, Map profile) {
    final limit = RegExp(
      r'(?:最多|不超过|不能超过|不高于|上限|至多|限价|不多于|预算)(?:是|为|花|用|给)?([0-9]+(?:\.[0-9]+)?)(元|块钱?|鲸币)|([0-9]+(?:\.[0-9]+)?)(元|块钱?|鲸币)(?:以内|之内)',
    ).allMatches(header);
    if (limit.isEmpty) {
      return !RegExp(r'限价|最多|不超过|上限|至多|不多于|不高于|以内|之内|不能超过|预算').hasMatch(header);
    }
    if (price == null) return false;
    return limit.every((m) {
      final amount = islandMicros(m[1] ?? m[3]);
      if (amount == null) return false;
      if ((m[2] ?? m[4]) != '鲸币') return price <= amount;
      final rate = islandMicros(profile['coinRateDay']);
      return rate != null &&
          rate > 0 &&
          BigInt.from(price) * BigInt.from(1000000) <=
              BigInt.from(rate) * BigInt.from(amount);
    });
  }

  bool get directedNote =>
      op == 'note' &&
      RegExp(r'(?:给|向|为|替)[^，,。；;]{1,20}(?:登|祝|写|发|在)').hasMatch(header);

  // Use action clauses instead of names from the surrounding conversation.
  late final String _targets = header
      .split(RegExp(r'[。；;！!]'))
      .where((part) {
        return switch (op) {
          'gift' => RegExp('送|赠').hasMatch(part),
          'trip' => RegExp('出游|邀请|去|带|玩|请').hasMatch(part),
          'party' => RegExp('聚|请|组局|派对|召集').hasMatch(part),
          'no' => RegExp('婉拒|拒绝|回绝|不想认识|拒收').hasMatch(part),
          'note' => RegExp('登|日报|祝福').hasMatch(part),
          _ => false,
        };
      })
      .join('。');

  bool _named(String value) {
    if (value.isEmpty) return false;
    final id = RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value);
    final end = id
        ? r'(?![A-Za-z0-9_-])'
        : r'(?=$|[、，。；：！？\s,.!?]|送|赠|发|去|一|买|条|办|请|和|与|跟|及|都|聚|到|的|玩|出|在|登|写|祝|呀|啊|吧|了|做|这|同|认识|打招呼|拒绝|来|看|参加|贺卡|贝壳|小夜灯|星星瓶|鲸鱼抱枕|八音盒|〔)';
    return RegExp(
      '(?:^|[，、,。！： ]|给|送|请|带|和|跟|及|与|帮|为|替|向|对|同|让|邀请|鱼号|好友|朋友|拒绝|婉拒|回绝|认识|@)${RegExp.escape(value)}$end',
    ).hasMatch(_targets);
  }

  String peer(List roster, Object? target, String self) {
    if (target is! String || target.isEmpty) {
      throw const _DirectOrderIssue('请告诉我这次要找哪位朋友。');
    }
    final eligible = roster
        .whereType<Map>()
        .where(
          (row) =>
              row['fish_id'] != self &&
              _mediaId(row['fish_id']) &&
              row['name'] is String &&
              row['ok'] != false &&
              row['stale'] != true &&
              row['blocked'] != true &&
              row['friend'] != false &&
              row['is_group'] != true &&
              row['group'] != true,
        )
        .toList();
    final proposed = eligible
        .where((row) => row['fish_id'] == target || row['name'] == target)
        .toList();
    final verified = proposed.singleOrNull;
    if (verified == null) throw const _DirectOrderIssue('没有核实到唯一好友，请说完整名字或鱼号。');
    final id = verified['fish_id'] as String, name = verified['name'] as String;
    if (!_named(id) &&
        (!_named(name) ||
            eligible.where((r) => r['name'] == name).length != 1)) {
      throw const _DirectOrderIssue('这次没有核实到要邀请或送礼的朋友。');
    }
    return id;
  }

  String where(Object? chosen, Map<String, List<String>> choices) {
    final known = choices.keys
        .where(
          (key) => header.contains(key) || choices[key]!.any(header.contains),
        )
        .toList();
    final matched = choices.keys
        .where((key) => key == chosen || choices[key]!.contains(chosen))
        .singleOrNull;
    if (known.length > 1 ||
        known.isNotEmpty && matched != null && matched != known.single ||
        chosen != null && matched == null) {
      throw const _DirectOrderIssue('还没确认具体地点，没有提交。');
    }
    if (known.length == 1) return known.single;
    if (matched != null) return matched;
    if (op == 'party') return 'cafe';
    throw const _DirectOrderIssue('需要先选一个出游地点。');
  }

  Map<String, Object?> social(List roster, String self, Map menu) {
    final data = <String, Object?>{'do': op};
    final withNames = args['with'] ?? const [];
    if (withNames is! List || withNames.isNotEmpty && args['to'] != null) {
      throw const _DirectOrderIssue('请确认这次要约的朋友名单。');
    }
    final to = args['to'];
    switch (op) {
      case 'gift':
        final item = word(args['item'], 40, '请告诉我想送什么礼物。');
        final live = menu['礼物'] ?? menu['送礼'];
        final catalog = {
          ..._gifts,
          if (live is Map) ...live.keys.whereType<String>(),
        };
        final namedItem = catalog.where(header.contains).toSet();
        if (!catalog.contains(item) ||
            namedItem.isNotEmpty && !namedItem.contains(item) ||
            !header.contains(item) &&
                (item != '一束小花' || !header.contains('花')) &&
                !RegExp(r'礼物|礼品|你选|你挑|自己挑|自己选').hasMatch(header)) {
          throw const _DirectOrderIssue('没能核实指定的礼物，未发送。');
        }
        final why = args['occasion'] ?? '就是想送';
        if (why is! String || !RegExp('^(?:$_reason)\$').hasMatch(why)) {
          throw const _DirectOrderIssue('需要普通朋友之间的赠礼缘由。');
        }
        final words = line('words', 80);
        data.addAll({
          'to': peer(roster, to, self),
          'item': item,
          'occasion': why,
          if (words.isNotEmpty) 'words': words,
        });
      case 'note':
        if (directedNote && to == null) {
          throw const _DirectOrderIssue('请确认这条日报指定给哪位朋友。');
        }
        final kind = args['kind'] ?? '祝福';
        final size = args['size'] ?? '一行';
        final n = _sizes[size];
        if (n == null ||
            !const {'祝福', '找人'}.contains(kind) ||
            size != '一行' && !header.contains(size == '头条心意' ? '头条' : '加框') ||
            kind == '找人' && !header.contains('找人')) {
          throw const _DirectOrderIssue('需明确日报的类别和版面。');
        }
        final text = line('text', n);
        if (text.isEmpty) throw const _DirectOrderIssue('需要先写好要刊登的文字。');
        data.addAll({
          'kind': kind,
          'size': size,
          'text': text,
          if (to != null) 'to': peer(roster, to, self),
        });
      case 'trip':
        if (withNames.length > 1) {
          throw const _DirectOrderIssue('一趟出游最多再带一位朋友。');
        }
        final buddy = to ?? withNames.singleOrNull;
        if (buddy == null && !RegExp('自己|独自|单人|一个人').hasMatch(header)) {
          throw const _DirectOrderIssue('还没确认这次跟谁出游。');
        }
        data.addAll({
          'place': where(args['place'], _places),
          if (buddy != null) 'with': peer(roster, buddy, self),
        });
      case 'party':
        final ids = withNames
            .map<String>((name) => peer(roster, name, self))
            .toList();
        if (ids.length < 2 ||
            ids.length > 4 ||
            ids.toSet().length != ids.length) {
          throw const _DirectOrderIssue('办聚会需点名邀请两到四位不同的朋友。');
        }
        final kind = line('kind', 20, fallback: '小聚会', literal: false);
        final title = line('title', 60);
        data.addAll({
          'kind': kind,
          'venue': where(args['venue'], _venues),
          'guests': ids,
          'title': title,
        });
      default:
        throw const _DirectOrderIssue('未知的社交订单。');
    }
    if (op == 'trip' || op == 'party') {
      final requested = RegExp('合照|合影|拍张|拍一张|拍照|写真|艺术照').hasMatch(header);
      final style = args['photo'];
      if (requested != (style != null) ||
          style != null &&
              style != (RegExp('写真|艺术照').hasMatch(header) ? 'art' : 'plain')) {
        throw const _DirectOrderIssue('活动附带的照片和指定的要求不一致，没有下单。');
      }
      if (style != null) data['photo'] = style;
    }
    return data;
  }

  Map<String, Object?> quote(Map fields, Map social) {
    if (op == 'gift') {
      final catalog = social['礼物'] ?? social['送礼'];
      final item = fields['item'];
      if (catalog is Map && catalog[item] != null) {
        final price = catalog[item];
        if (price == false ||
            price is Map &&
                (price['enabled'] == false ||
                    price['on'] == false ||
                    price['ok'] == false ||
                    price['stale'] == true)) {
          throw const _DirectOrderIssue('岛服当前未开放这份礼物。');
        }
        return IslandSocialActions.giftQuote(price);
      }
      return {'yuan': '0.02'};
    }
    final action = op == 'note' ? 'paper_note' : op;
    final intent = IslandTurnPolicy.spendIntent(
      {
        'kind': 'agency',
        'packet': {
          'messages': [
            {
              'role': 'user',
              'content': jsonEncode({'社交': social}),
            },
          ],
        },
      },
      {action: fields},
    );
    return {
      if (intent?['coin'] != null) 'coin': intent!['coin'],
      if (intent?['yuan'] != null) 'yuan': intent!['yuan'],
    };
  }

  Map<String, Object?> decline(List<IslandContact> contacts) {
    final target = args['to'];
    final person = contacts
        .where(
          (p) =>
              p.pending &&
              p.kind == 'hi' &&
              (p.name == target || p.id == target) &&
              (_named(p.name) || _named(p.id)),
        )
        .singleOrNull;
    if (person == null) throw const _DirectOrderIssue('未能核实这条待处理的招呼，没有拒绝。');
    return {'do': 'no', 'to': person.name};
  }

  Map<String, Object?> post(List<Map> items) {
    final requested = args['photo'];
    if (requested is! String ||
        (requested != 'latest' && !_islandImageId.hasMatch(requested))) {
      throw const _DirectOrderIssue('请先确认要发的岛上照片。');
    }
    final ids = RegExp(
      'al_[a-f0-9]{16}',
    ).allMatches(header).map((m) => m[0]!).toSet();
    if (ids.length > 1 || ids.isNotEmpty && !ids.contains(requested)) {
      throw const _DirectOrderIssue('相片号与指定照片不一致，未发布。');
    }
    final latest = RegExp('最近|最新|刚拍|刚才|上一张|最后一张').hasMatch(header);
    final subject = header
        .split(RegExp(r'配文|配字|〔正文〕|文案|附言|留言|写上|内容'))
        .first
        .replaceAll(
          RegExp(
            r'发(?:布)?(?:到|在)?鲸遇|鲸遇(?:上|里)?|发布|公开|动态|用|一条|分享|最后一张|上一张|刚拍|之前|来一条|任选|随便选|你选|挑选|一则|加上|配上|旧照|一条|个|条|旧|配图',
          ),
          ' ',
        );
    final eligible = items.where((i) => i['kind'] == 'photo').toList();
    // Preserve the actual subject (including names, ordinals and image
    // description), even when the planner reduced it to "latest".
    final selected = IslandPhotoLibrary.selectExisting(
      eligible,
      requested == 'latest' || latest ? '' : requested,
      ownerRequest: subject,
    );
    if (selected == null ||
        requested != 'latest' && selected['item_id'] != requested) {
      throw const _DirectOrderIssue('指定照片与已核实的相册内容不一致，未发布。');
    }
    final text = line('text', 80);
    if (text.isEmpty) throw const _DirectOrderIssue('鲸遇配图动态还需要一段公开配文。');
    return {'do': 'post', 'photo': selected['item_id'], 'text': text};
  }
}
