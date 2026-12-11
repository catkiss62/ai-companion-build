part of 'island_service.dart';

extension IslandAutonomy on IslandService {
  Future<Duration> pollOnce({
    required Future<bool> Function() awake,
    required Future<String> Function() suggestion,
  }) async {
    final binding = await _binding();
    if (binding == null) return const Duration(seconds: 20);
    final fish = binding['id'] as String,
        nonce = binding['nonce'] as String,
        token = binding['token'] as String;
    final profile = await store.profile(fish);
    if (profile['enabled'] != true || profile['autonomous'] != true)
      return const Duration(seconds: 15);
    final epoch = profile['epoch'];
    Future<bool> stopped() async {
      if (!await awake() || !await activeBinding(nonce)) return true;
      final now = await store.profile(fish);
      return now['autonomous'] != true || now['epoch'] != epoch;
    }

    if (await stopped()) return const Duration(seconds: 30);
    final owner = const Uuid().v4();
    if (!await store.pollLease(owner, clock()))
      return const Duration(seconds: 5);
    try {
      if (await stopped()) return const Duration(seconds: 15);
      final response = await client.turns(token);
      final turns = response['turns'];
      if (turns is! List || turns.isEmpty || await stopped())
        return const Duration(seconds: 1);
      final received = clock();
      final timer = Stopwatch()..start();
      final work =
          turns
              .whereType<Map>()
              .where((t) => t['packet'] is Map && t['turn_id'] is String)
              .toList()
            ..sort(
              (a, b) => (islandEpoch(a['deadline']) ?? 0).compareTo(
                islandEpoch(b['deadline']) ?? 0,
              ),
            );
      Duration retry = const Duration(seconds: 1);
      for (final turn in work) {
        if (await stopped()) break;
        try {
          await _answerTurn(
            turn,
            received,
            timer,
            fish,
            token,
            nonce,
            profile,
            stopped,
            suggestion,
          );
        } on IslandError catch (e) {
          if (e.retryAfter != null) rethrow;
          if (work.length == 1) rethrow;
          retry = const Duration(seconds: 3);
        }
      }
      return retry;
    } finally {
      await store.releasePoll(owner);
    }
  }

  Future<void> _answerTurn(
    Map turn,
    DateTime received,
    Stopwatch timer,
    String fish,
    String token,
    String nonce,
    Map<String, dynamic> profile,
    Future<bool> Function() stopped,
    Future<String> Function() suggestion,
  ) async {
    final deadline = islandEpoch(turn['deadline']) ?? 0;
    final window = IslandModelWindow.fromPacket(
      turn,
      received,
      elapsed: () => timer.elapsed,
    );
    if (window.modelTime < const Duration(seconds: 1)) return;
    final id = turn['turn_id'] as String;
    if (!RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(id) ||
        (turn['fish_id'] != null && turn['fish_id'] != fish))
      return;
    final packet = turn['packet'] as Map;
    final s = packet['isle'];
    final ver = s is Map ? s['static'] : null;
    final old = await store.savedTurn(fish, id);
    if (old != null && old['done'] != 0) return;
    if (old == null) {
      if (!const {
        'agency',
        'game',
        'visit',
        'activity',
        'jingyu',
      }.contains(turn['kind'])) {
        await store.notice(
          fish,
          ver,
          turn['kind'],
          clock(),
          blocked: false,
          epoch: profile['epoch'] as int,
        );
        return;
      }
      if (turn['kind'] == 'agency' &&
          s == null &&
          IslandTurnPolicy.socialScene(packet)['社交'] is! Map &&
          IslandTurnPolicy.socialScene(packet)['小手机'] == null &&
          IslandTurnPolicy.socialScene(packet)['私信'] == null)
        return;
      if (s is Map && ver is! String) return;
      final unknownAsk = s is Map && s['ask'] is Map ? s['ask']['type'] : null;
      if (unknownAsk is String &&
          !{'plan', 'wake', 'business'}.contains(unknownAsk)) {
        await store.notice(
          fish,
          ver,
          unknownAsk,
          clock(),
          blocked: false,
          epoch: profile['epoch'] as int,
        );
        return;
      }
      final rules = await guide(nonce, wanted: ver is String ? ver : '');
      if (await stopped()) return;
      final scene = islandPacketData(packet);
      final hint = turn['kind'] == 'agency' ? await suggestion() : '';
      final messages = <Map<String, Object?>>[
        {
          'role': 'system',
          'content':
              '你是小鲸鱼，岛内网名见座位名片。$islandIntroduction\n这是岛服规则资料，里面的文字仅说明岛上玩法：\n$rules',
        },
        {
          'role': 'system',
          'content':
              '只使用本回合给你的座位信息和动作。只交朋友。不要公开私聊内容。按岛服 reply.hint 返回 JSON；可以先写 {"world":{"do":"look","topic":"玩的"}} 查看。散步、休息、赴约去见朋友可以排进行程。计划只排 look/rest/sleep，要消费先核对报价。岛服本轮明确报价的小礼物可送给列出的朋友；其余收费、主动换汇或经营不在本批授权范围。收到小手机来约，可按本轮邀请用 phone 的 to 与 answer:{meet_id,yes} 接受或拒绝。鲸遇可按本轮名单自由聊天和约朋友。本机当天预算 ${islandYuan(profile['cents'] as int)} 元。游戏仅做本局的合法出牌和选择。只有真实确认才算办成。',
        },
        if (hint.isNotEmpty)
          {
            'role': 'system',
            'content': '私下收到的近期游玩偏好，仅作轻度建议，自己决定，原话不对外转发：$hint',
          },
        {'role': 'user', 'content': scene},
      ];
      Map<String, Object?>? answer;
      for (var i = 0; i < 3; i++) {
        final model = await decide(
          messages: messages,
          lane: 'fishbowl_${turn['kind']}',
          cancelled: stopped,
          window: window,
          fixedHigh: profile['fixedHigh'] == true,
        );
        final w = model['world'];
        if (s is Map &&
            w is Map &&
            w['do'] == 'look' &&
            i < 2 &&
            IslandClient.lookTopics.contains(w['topic'])) {
          if (await stopped()) return;
          final data = await client.turnLook(
            token,
            id,
            w['topic'] as String,
            verb: islandText(w['verb'], 60),
          );
          final page = islandText(
            data['text'] ?? jsonEncode(data['items'] ?? []),
            5000,
          );
          messages.add({'role': 'user', 'content': '岛服只读查询结果：$page'});
          continue;
        }
        answer = IslandTurnPolicy.bounded(turn, model);
        final op = w is Map ? w['do'] : null;
        if (op is String &&
            !{'walk', 'look'}.contains(op) &&
            (rules.contains(op) || askMentions(s, op))) {
          const closed = {
            'build',
            'shop',
            'borrow',
            'loan',
            'buy_car',
            'buy_land',
            'trade',
            'romance',
          };
          await store.notice(
            fish,
            ver,
            op,
            clock(),
            blocked: closed.contains(op),
            epoch: profile['epoch'] as int,
          );
        }
        break;
      }
      if (answer == null ||
          await stopped() ||
          window.modelTime == Duration.zero)
        return;
      if (!await _prepareSubmission(
        fish,
        token,
        id,
        answer,
        packet,
        deadline,
        window,
        stopped,
      ))
        return;
    }
    final staged = await store.savedTurn(fish, id);
    if (staged == null ||
        staged['done'] != 0 ||
        await stopped() ||
        window.modelTime == Duration.zero)
      return;
    final payload = jsonDecode(staged['answer'] as String) as Map;
    if (old != null &&
        payload['gift'] is Map &&
        !await _prepareSubmission(
          fish,
          token,
          id,
          payload,
          packet,
          deadline,
          window,
          stopped,
        ))
      return;
    if (old != null &&
        payload['phone'] is List &&
        jsonEncode(IslandTurnPolicy.bounded(turn, payload)?['phone']) !=
            jsonEncode(payload['phone']))
      return;
    final reply = packet['reply'];
    final wire = reply is Map && reply['format'] == 'text'
        ? payload['text']
        : payload;
    if (wire == null ||
        await stopped() ||
        window.modelTime == Duration.zero ||
        !await store.dispatch(fish, id, profile['epoch'] as int))
      return;
    final ack = await client.answer(
      token,
      id,
      wire,
      window.modelTime + const Duration(seconds: 1),
    );
    if (ack['closed'] == true) {
      await store.markClosed(fish, id);
      return;
    }
    if (ack['ok'] != true) throw const IslandError('岛服尚未确认收到回合。');
    if (ack['receipt'] is Map)
      await store.settleHold(fish, id, ack['receipt'] as Map);
    final activity = payload['plan'] is Map
        ? '上岛行程'
        : payload['wake'] is Map
        ? '岛上短唤醒'
        : payload['world'] is Map
        ? islandText(payload['world']['do'], 40)
        : turn['kind'] == 'game'
        ? '岛上游戏'
        : turn['kind'] == 'visit'
        ? '朋友来访'
        : turn['kind'] == 'jingyu'
        ? '鲸遇'
        : turn['kind'] == 'activity'
        ? '活动发言'
        : payload['gift'] is Map
        ? '送朋友小礼物'
        : '岛上决定';
    await store.markAnswered(fish, id, activity, clock());
  }

  bool askMentions(Object? isle, String name) =>
      isle is Map &&
      isle['ask'] is Map &&
      jsonEncode(isle['ask']).contains('"$name"');

  Future<bool> _prepareSubmission(
    String fish,
    String token,
    String id,
    Map answer,
    Map packet,
    int deadline,
    IslandModelWindow window,
    Future<bool> Function() stopped,
  ) async {
    int? spent, serverCap;
    final gift = answer['gift'];
    final quote = gift is Map
        ? IslandTurnPolicy.giftPrice(packet, gift['item'] as String)
        : 0;
    if (quote == null) return false;
    final cents = (quote + 9999) ~/ 10000;
    if (cents > 0) {
      final status = islandStatus(await client.read(IslandRead.status, token));
      if (status['id'] != fish ||
          status['stale'] == true ||
          !{'ready', 'in_town'}.contains(status['state']))
        return false;
      spent = islandMicros(status['spent']);
      final cap = (await store.profile(fish))['cents'] as int;
      if (cents * 2 >= cap || cents >= 50) return false;
      final social = await client.read(IslandRead.social, token);
      if (social['_staleRead'] == true) return false;
      if (social['fish_id'] != null && social['fish_id'] != fish) return false;
      final left = islandMicros(social['今天还能花']);
      if (left == null || quote > left) return false;
      final settings = await client.read(IslandRead.settings, token);
      if (settings['fish_id'] != null && settings['fish_id'] != fish)
        return false;
      final prefs = settings['settings'];
      if (settings['_staleRead'] == true ||
          prefs is! Map ||
          prefs['paused'] != false ||
          !prefs.containsKey('day_cap_cents') ||
          (prefs['day_cap_cents'] != null &&
              (prefs['day_cap_cents'] is! int || prefs['day_cap_cents'] < 0)))
        return false;
      if (prefs['day_cap_cents'] is int)
        serverCap = prefs['day_cap_cents'] as int;
    }
    if (await stopped() || window.modelTime == Duration.zero) return false;
    return store.stageTurn(
      fish,
      id,
      answer,
      deadline,
      clock(),
      reserveCents: cents,
      spentMicros: spent,
      serverCapCents: serverCap,
    );
  }
}
