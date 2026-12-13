part of 'island_service.dart';

enum IslandSpriteIntent { offer, confirm, progress, guide }

class IslandSprites {
  static const confirmWords = '确认制作鱼缸岛立绘';
  static final _topic = RegExp('立绘|序列帧|走路动画|行走动画');
  static final _place = RegExp('鱼缸岛|鲸鱼岛|岛上|岛内');
  static final _order = RegExp(r'立绘单号〔(spr_[a-f0-9]{24})〕');
  static IslandSpriteIntent? intent(String text, {bool islandContext = false}) {
    final s = text.trim().replaceFirst(RegExp(r'[。！!]$'), '');
    if (RegExp('发给我|用生图|在相册|用.{0,6}(?:画风|NovelAI)').hasMatch(s) &&
        !RegExp('走路|序列帧|行走').hasMatch(s))
      return null;
    if (s == confirmWords) return IslandSpriteIntent.confirm;
    if (!_topic.hasMatch(s) || !(_place.hasMatch(s) || islandContext))
      return null;
    if (RegExp('进度|好了没|做好|好了吗|完成了|到哪一步|查一下|查查|画完|做完|在画吗').hasMatch(s))
      return IslandSpriteIntent.progress;
    if (RegExp(
      '不[要用必做画]|别|取消|以后|假如|如果|假设|他说|她说|「|“|[？?]|多少钱|费用|怎么|能不能|是否|可以吗|能.*吗',
    ).hasMatch(s))
      return IslandSpriteIntent.guide;
    if (RegExp('请|帮我|帮你|去[做画]|给自己|重做|重画|制作|修改|换一套|做一套|画一套|画整套|生成').hasMatch(s))
      return IslandSpriteIntent.offer;
    return IslandSpriteIntent.guide;
  }

  // Only a total or upper bound for the entire sprite order may authorize it.
  static int? quotedCents(Map page) {
    final quote = page['quote'];
    if (quote is Map && quote['do'] == 'sprite_set') {
      final amount = islandMicros(
        quote['max_total_yuan'] ?? quote['fixed_total_yuan'],
      );
      if (amount != null && amount > 0) return (amount + 9999) ~/ 10000;
    }
    final text = page['text'];
    if (text is! String) return null;
    final pattern = RegExp(
      r'^(?:整套|全套)(?:地图)?立绘(?:制作)?[：:\s]*(?:整单封顶|整单最高|固定总价|一口价|最多)[：:\s]*[¥￥]?(\d+(?:\.\d{1,6})?)\s*元(?:饭票)?[。！]?\s*$',
    );
    final caps = <int>{};
    for (final line in text.split('\n')) {
      final m = pattern.firstMatch(line.trim());
      if (m != null) {
        final v = islandMicros(m[1]);
        if (v != null && v > 0) caps.add((v + 9999) ~/ 10000);
      }
    }
    return caps.length == 1 ? caps.single : null;
  }

  static String? shownRef(String assistantText) =>
      _order.firstMatch(assistantText)?[1];

  static String presentation(Map row, DateTime now) {
    final ref = row['ref'];
    if (row['phase'] == 'accepted') return '岛服已经受理这笔地图立绘。你可以问我「鱼缸岛立绘做到哪一步了」。';
    if (row['phase'] == 'refused') return '岛服没有受理这笔制作。\n${row['result']}';
    if (row['phase'] == 'unknown' || row['phase'] == 'sending')
      return '这笔立绘已经发出，结果还要核对。可以问我进度。要核对并重试，请回复「$confirmWords」，仍沿用原单号。立绘单号〔$ref〕。';
    if ((row['expires'] as int) <= now.millisecondsSinceEpoch)
      return '这次立绘询价已过期，可以重新让我询价。';
    return '准备按岛上已有的外观资料制作整套地图立绘，包括转身、走路、坐下、睡觉和干活，地图身高 ${row['height']} 米。整单最高 ${islandYuan(row['cents'] as int)} 元饭票。确认的话，十分钟内回复「$confirmWords」。立绘单号〔$ref〕。';
  }
}

extension IslandSpriteChat on IslandService {
  Future<String> spriteChat(
    String nonce,
    IslandSpriteIntent intent, {
    required String messageId,
    required DateTime messageAt,
    required String previousAssistant,
    required String restoreEpoch,
    required Future<bool> Function() cancelled,
  }) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String, token = b['token'] as String;
    final approvalScope = jsonEncode([nonce, restoreEpoch]);
    Future<Map<String, dynamic>> page(String topic) async {
      final p = await client.look(
        token,
        topic,
        verb: topic == '怎么做' ? 'sprite_set' : '',
      );
      if (p['_staleRead'] == true ||
          (p['fish_id'] != null && p['fish_id'] != fish))
        throw const IslandError('暂时核实不了当前鱼号的立绘资料。');
      await _require(nonce, enabled: true);
      return p;
    }

    Future<String> progress() async {
      final p = await page('我的');
      final source = p['text']?.toString() ?? '';
      final items = p['items'];
      final lines = [
        ...source.split('\n'),
        if (items is List) ...items.whereType<String>(),
      ];
      final summary = lines
          .where((s) => RegExp('立绘|序列帧').hasMatch(s))
          .take(3)
          .map((s) => islandText(s, 240))
          .join('\n');
      return summary.isEmpty ? '岛服的「我的」页这次没有列出立绘进度。' : '岛服当前记录：\n$summary';
    }

    if (intent == IslandSpriteIntent.progress) return progress();
    if (intent == IslandSpriteIntent.guide) {
      final p = await page('怎么做');
      return '岛服负责制作走路等地图动作。要换参考形象，可以先在官网「小鱼的长相」设置形象图。\n${islandText(p['text'], 650)}';
    }
    final now = clock();
    if (messageId.isEmpty ||
        now.difference(messageAt).isNegative ||
        now.difference(messageAt) > const Duration(minutes: 10) ||
        await cancelled())
      return '这条制作请求已失效，请在当前私聊重新发起。';
    String ref;
    Map<String, Object?>? order;
    if (intent == IslandSpriteIntent.confirm) {
      final shown = IslandSprites.shownRef(previousAssistant);
      if (shown == null) return '我还没在这段私聊给你立绘单。先对我说「帮我做一套鱼缸岛走路立绘」。';
      ref = shown;
      order = await store.spriteOrder(fish, ref);
      if (order == null || order['nonce'] != approvalScope)
        return '这张立绘单与当前绑定不符，请重新询价。';
      if (order['phase'] == 'accepted' ||
          order['phase'] == 'refused' ||
          (order['expires'] as int) <= now.millisecondsSinceEpoch)
        return IslandSprites.presentation(order, now);
      if (order['phase'] != 'offered') await progress();
    } else {
      ref =
          'spr_${const Uuid().v5(Namespace.url.value, 'fishbowl/$fish/$approvalScope/$messageId').replaceAll('-', '').substring(0, 24)}';
      final known = await store.spriteOrder(fish, ref);
      if (known != null) return IslandSprites.presentation(known, now);
    }
    final guide = await page('怎么做');
    final cents = IslandSprites.quotedCents(guide);
    if (cents == null) return '岛服这次没有列出整套立绘的封顶价。官网公示 ¥0.78 起，按实际生成成本扣费；我还没有提交。';
    final beforeBill = order == null
        ? null
        : await IslandStore.settledSnapshot(
            await store.db,
            fish,
            _islandSpendDay(now),
          );
    final pages = await Future.wait([
      client.read(IslandRead.status, token),
      client.read(IslandRead.settings, token),
      client.read(IslandRead.spending, token),
    ]);
    final status = islandStatus(pages[0]);
    final settings = pages[1];
    final prefs = settings['settings'];
    final spent = _verifiedSpend(fish, status, pages[2]);
    final balance = islandMicros(status['piggy']);
    if (pages[0]['ok'] == false ||
        spent == null ||
        balance == null ||
        _islandSpendDay(now) != _islandSpendDay(clock()) ||
        settings['_staleRead'] == true ||
        settings['ok'] == false ||
        (settings['fish_id'] != null && settings['fish_id'] != fish) ||
        prefs is! Map ||
        prefs['paused'] != false ||
        !prefs.containsKey('day_cap_cents') ||
        (prefs['day_cap_cents'] != null &&
            (prefs['day_cap_cents'] is! int || prefs['day_cap_cents'] < 0)) ||
        !{'ready', 'in_town'}.contains(status['state']))
      return '岛服暂停了行动，或这次没能核实鱼号、余额和日限。立绘还没提交。';
    final profile = await store.profile(fish, withBudget: false),
        cap = prefs['day_cap_cents'] as int?;
    final retry = order != null && order['phase'] != 'offered';
    if (!retry) {
      final amount = cents * 10000;
      final db = await store.db;
      final pending = (await db.query(
        'island_sprite_orders',
        columns: ['ref', 'cents'],
        where: "fish=? AND phase IN ('sending','unknown')",
        whereArgs: [fish],
        limit: 1,
      )).firstOrNull;
      // A fresh inquiry may re-present the same outstanding order. Only
      // that reference, at its original price, can reuse its reservation.
      final except =
          order == null && pending != null && pending['cents'] == cents
          ? pending['ref'] as String
          : null;
      final left = await _walletLocalLeft(db, fish, now, except: except);
      final bool over;
      if (left != null) {
        final ledger = await IslandStore.spendLedger(
          db,
          fish,
          _islandSpendDay(now),
          spent,
          except: except,
        );
        over =
            amount > left ||
            cap != null && ledger.base + amount > cap * 10000 ||
            ledger.held + amount > balance;
      } else {
        final localCap = profile['cents'] as int;
        final limit = (cap != null && cap < localCap) ? cap : localCap;
        final pendingReservation = pending == null
            ? 0
            : pending['cents'] as int;
        over =
            (balance < amount && pending == null) ||
            spent +
                    await store.heldMicros(fish) -
                    pendingReservation * 10000 +
                    amount >
                limit * 10000;
      }
      if (over) {
        return '整套立绘最高 ${islandYuan(cents)} 元，超过这次可用的饭票或今日余额，尚未下单。';
      }
    }
    await _require(nonce, enabled: true);
    if (await cancelled()) throw const IslandError('立绘操作已停止。');
    if (order == null) {
      double? height;
      try {
        height = await client.spriteHeight(token, fish);
      } on IslandError {
        /* Display the proposed example height if the profile has none. */
      }
      await _require(nonce, enabled: true);
      if (await cancelled()) throw const IslandError('立绘操作已停止。');
      final row = await store.offerSprite(
        fish,
        ref,
        approvalScope,
        profile['epoch'] as int,
        cents,
        height ?? 1.6,
        now,
      );
      return IslandSprites.presentation(row, now);
    }
    if (cents != order['cents']) return '岛服的立绘报价变了，原确认已失效。请等这张十分钟询价单过期后重新询价。';
    final checkedAt = clock();
    if (_islandSpendDay(checkedAt) != _islandSpendDay(now)) {
      return '已跨日，请重新核对立绘预算。还没有提交。';
    }
    final sent = await store.stageTurn(
      fish,
      ref,
      {
        'world': {'do': 'sprite_set', 'tall': order['height']},
      },
      order['expires'] as int,
      checkedAt,
      reserveCents: cents,
      availableMicros: balance,
      spentMicros: spent,
      serverCapCents: cap,
      spriteBinding: approvalScope,
      beforeBill: beforeBill,
    );
    if (!sent)
      return IslandSprites.presentation(
            await store.spriteOrder(fish, ref) ?? order,
            clock(),
          ) +
          '\n本次没有再次发送，请核对当前预算和设置。';
    if (_islandSpendDay(clock()) != _islandSpendDay(now)) {
      if (!retry) {
        await store.spriteResult(
          fish,
          ref,
          'refused',
          '已跨日，未提交。',
          chargedMicros: 0,
        );
      }
      return '已经跨日，这次没有发送。请重新核对立绘预算。';
    }
    try {
      final ack = await client.makeMapSprites(
        token,
        ref,
        (order['height'] as num).toDouble(),
      );
      final rec = ack['receipt'];
      bool validId(Object? id) =>
          id == null ||
          islandText(id, 128).isNotEmpty &&
              islandText(id, 128) == id.toString();
      final matches =
          ack['_staleRead'] != true &&
          _mediaCny(ack) &&
          validId(ack['receipt_id']) &&
          ack['ref'] == ref &&
          (ack['fish_id'] == null || ack['fish_id'] == fish) &&
          ack['do'] == 'sprite_set' &&
          (rec == null ||
              rec is Map &&
                  (validId(rec['receipt_id']) &&
                      (rec['fish_id'] == null || rec['fish_id'] == fish) &&
                      rec['_staleRead'] != true &&
                      _mediaCny(rec) &&
                      (rec['ref'] == null || rec['ref'] == ref) &&
                      (rec['ok'] == null || rec['ok'] == ack['ok']) &&
                      (rec['receipt_id'] == null ||
                          ack['receipt_id'] == null ||
                          rec['receipt_id'].toString() ==
                              ack['receipt_id'].toString()) &&
                      !(ack['ok'] == true &&
                          const {
                            'refused',
                            'failed',
                            'cancelled',
                            'declined',
                          }.contains(rec['state'])) &&
                      !(ack['ok'] == false && rec['state'] == 'done') &&
                      (rec['action'] == null ||
                          rec['action'] == 'isle:sprite_set')));
      final explicitRefusal =
          ack['ok'] == false &&
          {
            'paused',
            'day_cap',
            'jailed',
            'not_ready',
            'not_connected',
            'off',
            'turn_only',
            'use_look',
            'no_do',
            'cobuild',
          }.contains(ack['code']);
      final reason = islandText(ack['text'] ?? ack['reason'], 420);
      final amount = rec is Map ? islandMicros(rec['spent_yuan']) : null;
      final accepted = matches && ack['ok'] == true;
      final refused =
          matches &&
          ack['ok'] == false &&
          ack['code'] != 'unavailable' &&
          ((explicitRefusal && (amount == null || amount == 0)) || amount == 0);
      if (!accepted && !refused) throw const IslandError('岛服尚未确认。');
      await store.spriteResult(
        fish,
        ref,
        accepted ? 'accepted' : 'refused',
        reason,
        receipt: islandText(
          (rec is Map ? rec['receipt_id'] : null) ?? ack['receipt_id'],
          128,
        ),
        chargedMicros: refused
            ? 0
            : (rec is Map && rec['state'] == 'done' ? amount : null),
      );
      return (accepted ? '岛服已受理这笔地图立绘，成品进度可随时问我。' : '这次岛服没有受理。') +
          (reason.isEmpty ? '' : '\n$reason');
    } catch (_) {
      await store.spriteResult(fish, ref, 'unknown', '待核对');
      return '立绘提交后还没有确定回执。可以问我进度；十分钟内再发「${IslandSprites.confirmWords}」只会核对并沿用同一单号。立绘单号〔$ref〕。';
    }
  }
}
