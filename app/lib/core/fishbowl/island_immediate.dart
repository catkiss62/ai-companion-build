part of 'island_service.dart';

/// Explicit, single-step owner requests share the turn ledger. Ordinary
/// outings still use the normal agency decision and are not double-submitted.
extension IslandImmediate on IslandService {
  static const operations = {...IslandTurnPolicy.directActivities, 'fx_buy'};

  // Resolve only the amount explicitly stated by the owner. Treat an
  // unfamiliar unit or an ambiguous amount as a request to clarify.
  static num? _amount(String text) {
    final raw = RegExp(
      r'^(?:用|拿|花|换|兑换)([0-9]{1,6}(?:\.[0-9]{1,2})?|[一二两三四五六七八九]?十[一二三四五六七八九]?|[一二两三四五六七八九])元(?:的?饭票)?(?:换成|换|兑换成|兑换)?的?鲸币$',
    ).firstMatch(text)?[1];
    if (raw == null) return null;
    final numeric = num.tryParse(raw);
    if (numeric != null) return numeric;
    const digits = '零一二三四五六七八九';
    final parts = raw.replaceAll('两', '二').split('十');
    if (parts.length == 1) return digits.indexOf(parts.single);
    return (parts.first.isEmpty ? 1 : digits.indexOf(parts.first)) * 10 +
        (parts.last.isEmpty ? 0 : digits.indexOf(parts.last));
  }

  static final _prefix = RegExp(
    r'^(?:小鲸鱼[，,]?)?(?:你|请|帮我|在|去|现在|马上|直接){0,5}(?:鱼缸岛上?|鲸鱼岛上?|上岛|岛上|岛里|岛内)[，,]?(?:请|你|就|现在|直接|马上|立刻|先|自己|给你?自己){0,6}',
  );
  static final _target = RegExp(r'^[a-zA-Z0-9_\-\u3400-\u9fff·]{1,32}$');
  static final _veto = RegExp(
    r'转账|借贷|买地|经营|换头像|拍照|画画|点歌|私信|不要|别买|如果|是否|付费|限价|最多|订单|提交|鲸币|饭票|多少钱|能不能|帮我|然后|再去|不想|问问|看看|撤销|取消|另一个|给(?:我|他|她|朋友|小)|吗$|呢$',
  );

  static Map<String, Object>? requested(
    String input,
    String op,
    String target,
  ) {
    if (!operations.contains(op) ||
        target.trim() != target ||
        target.isEmpty ||
        IslandOwnerRequest.blocked(input) ||
        IslandOwnerRequest.message(input) != null ||
        islandOwnerReadOnly(input)) {
      return null;
    }
    final compact = input.replaceAll(RegExp(r'\s+'), '');
    final prefix = _prefix.firstMatch(compact);
    if (prefix == null) return null;
    final body = compact
        .substring(prefix.end)
        .replaceFirst(RegExp(r'[吧啊呀啦哦。！!]+$'), '');
    if (op == 'fx_buy') {
      final amount = _amount(body);
      if (amount == null || amount <= 0 || num.tryParse(target) != amount) {
        return null;
      }
      return {'do': op, 'yuan': amount};
    }
    if (!_target.hasMatch(target) || _veto.hasMatch(target)) return null;
    final (verb, key) = switch (op) {
      'treat_self' => (r'(?:买|吃|喝|点)(?:一?(?:杯|碗|份|个|瓶|块|包|顿))?', 'item'),
      'arcade' => (r'(?:到?电玩城)?玩(?:一局|一次|一下)?', 'machine'),
      _ => (r'报名(?:参加)?(?:活动)?', 'activity'),
    };
    final request = RegExp(
      '^(?:(?:在|到|去)([a-zA-Z0-9_\\-\\u3400-\\u9fff·]{1,32}?)?[，,]?)?$verb${RegExp.escape(target)}\$',
    ).firstMatch(body);
    if (request == null) return null;
    // Derive the venue from the command, not a model-generated guess.
    // Keep the generic arcade phrase as a verb rather than a shop name.
    final shop = request[1];
    if (shop != null &&
        (_veto.hasMatch(shop) ||
            RegExp(
              r'^(?:给|替|帮|请|晚点|之后|下次|先|明天|不要)|之前|等我|先问|约好|再说|别去|别再|不要去|'
              r'(?:不|别|没|勿|不能|禁止|不要|不许|不必|不用|停止|不想|别再)$',
            ).hasMatch(shop))) {
      return null;
    }
    return {
      'do': op,
      key: target,
      if (shop != null && !(op == 'arcade' && shop == '电玩城')) 'shop': shop,
    };
  }

  Future<String> actImmediately(
    String nonce,
    String messageId,
    String input,
    String op,
    String target,
    Future<bool> Function() stopped,
  ) async {
    final world = requested(input, op, target);
    if (world == null || messageId.isEmpty || await stopped())
      return '这次没核实到要马上办理的具体项目，未提交。';
    final binding = await _require(nonce, enabled: true);
    final fish = binding['id'] as String, token = binding['token'] as String;
    final ref =
        'ia_${const Uuid().v5(Namespace.url.value, 'fishbowl/act/$fish/$messageId').replaceAll('-', '')}';
    final profile = await store.profile(fish, at: clock());
    if (profile['autonomous'] != true || profile['websitePaused'] == true)
      return '岛上行动已暂停，未提交。';
    if (await store.savedTurn(fish, ref) != null)
      return '这条消息已经处理，先核对原回执，没有重复发起。';
    final epoch = profile['epoch'] as int;
    final start = clock();
    final watch = Stopwatch()..start();
    final expires = start
        .add(const Duration(seconds: 25))
        .millisecondsSinceEpoch;
    final turn = <String, dynamic>{
      'kind': 'agency',
      'turn_id': ref,
      'deadline': expires / 1000,
      'packet': <String, dynamic>{},
    };
    final window = IslandModelWindow.fromPacket(
      turn,
      start,
      elapsed: () => watch.elapsed,
    );
    final exchange = op == 'fx_buy';
    if (!exchange) await _ensureCoinRate(fish, token, window, stopped);
    final current = await store.profile(fish, at: clock());
    final answer = IslandTurnPolicy.bounded(
      turn,
      {'world': world},
      allowExchange: exchange,
      allowOrdinarySpend: current['canSpend'] == true,
    );
    if (answer == null ||
        answer['world'] is! Map ||
        current['epoch'] != epoch ||
        current['websitePaused'] == true) {
      return '本次活动未通过预算或状态核对，没有提交。';
    }
    if (exchange && !await _exchangeAllowed(fish, token, answer, window)) {
      return '这次没有换币，请核对可用饭票与岛上状态。';
    }
    final charge = IslandTurnPolicy.spendIntent(turn, answer);
    if (!exchange && charge == null) return '没有核实消费项目，未提交。';
    if (await stopped() ||
        !await store.stageTurn(
          fish,
          ref,
          answer,
          expires,
          clock(),
          coinIntent: charge,
          coinEpoch: epoch,
        )) {
      return '额度不足、项目已处理或绑定已变，未提交。';
    }
    final title = _turnTitle('agency', const {}, answer);
    Future<void> log(String state, String detail) async {
      try {
        await store.decision(
          fish,
          'act:$ref',
          clock(),
          title,
          detail,
          state: state,
        );
      } catch (_) {}
    }

    var sent = false;
    try {
      if (await stopped() ||
          window.modelTime == Duration.zero ||
          !await store.dispatch(
            fish,
            ref,
            epoch,
            expectedSent: 0,
            now: clock(),
          )) {
        return '本次请求状态已变，没有发出。';
      }
      sent = true;
      final data = await client.dailyAction(token, fish, ref, world);
      final receipt = data['receipt'];
      if (data['_staleRead'] == true ||
          [data, if (receipt is Map) receipt].any(
            (r) =>
                r['fish_id'] != null && r['fish_id'] != fish ||
                r['ref'] != null && r['ref'] != ref ||
                r['do'] != null && r['do'] != op,
          )) {
        await log('待核对', '岛服返回的项目与本次操作不一致。');
        return '结果待核对，没有重复提交。';
      }
      final code = data['code'];
      if (data['ok'] == false &&
          data['receipt_pending'] != true &&
          receipt == null &&
          const {
            'day_cap',
            'jailed',
            'not_ready',
            'not_connected',
            'off',
            'paused',
            'rate_limited',
            'bad_request',
            'refused',
          }.contains(code) &&
          [
            'spent_yuan',
            'spent_coin',
            'amount_coin',
            'amount_yuan',
          ].every((k) => data[k] == null || islandMicros(data[k]) == 0)) {
        await store.rejectCoinTurn(fish, ref, epoch);
        await store.markClosed(fish, ref);
        await log('未办成', '岛服明确未受理本次活动。');
        return '岛服没有受理这次活动。';
      }
      await _observeIslandSpend(await store.db, fish, {
        ...data,
        'ref': ref,
      }, clock());
      if (receipt is Map) {
        await (await store.db).transaction(
          (tx) => _recordIslandReceipt(tx, fish, {
            'ts': clock().millisecondsSinceEpoch / 1000,
            ...receipt,
            'ref': ref,
          }, now: clock()),
        );
      }
      final line = IslandPhotoLibrary.safeText(data['text'], 180);
      if (data['ok'] == true &&
          data['receipt_pending'] != true &&
          code != 'unavailable') {
        await store.markAnswered(fish, ref, title, clock());
        await log('已受理', '岛服已接收本次操作，费用以回执为准。');
        return line.isEmpty ? '已接收，结果以本次岛服回执为准。' : '岛服确认收到本次操作，返回的资料为「$line」。';
      }
      await log('待核对', '尚无完整回执，没有重复提交。');
      return '结果待核对，没有重复提交。';
    } on IslandError catch (e) {
      if (!sent) rethrow;
      if (e.turnRefused && e.code != 'TOWN_OUTSIDE_TURN_CLOSED') {
        await store.rejectCoinTurn(fish, ref, epoch);
        await store.markClosed(fish, ref);
        await log('未办成', '本次请求已被明确拒绝。');
        return '岛服没有受理本次操作。';
      }
      await log('待核对', '提交后未收到明确结果。');
      return '结果待核对，没有重复提交。';
    } finally {
      if (!sent) await store.releaseCoinTurn(fish, ref);
    }
  }
}
