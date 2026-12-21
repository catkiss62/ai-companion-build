part of 'island_service.dart';

const _outside = '/town/api/outside/';
const _hosts = {'api.fishbowltown.com', 'fishbowltown.com'};
const _binaryStep = 192 * 1024;

Map<String, dynamic> _wireError(String reason) => {
  'status': 409,
  'headers': {'content-type': 'application/json'},
  'body': base64Encode(
    utf8.encode(
      jsonEncode({'ok': false, 'error': 'LOCAL_POLICY', 'reason': reason}),
    ),
  ),
};

Map<String, dynamic> _wireObject(List<int> bytes) {
  if (bytes.isEmpty) return {};
  try {
    return _dshMap(jsonDecode(utf8.decode(bytes)));
  } on FormatException {
    return {};
  }
}

String _outcome(int status, Map row, {bool turn = false}) {
  if (turn &&
      (row['code'] ?? row['error']) == 'TOWN_OUTSIDE_TURN_CLOSED' &&
      row['receipt'] == null)
    return 'pending';
  if (status >= 500 ||
      row['code'] == 'unavailable' ||
      row['error'] == 'NETWORK' ||
      status == 408 ||
      status == 425 ||
      status == 202 ||
      row['_staleRead'] == true)
    return 'pending';
  if (status >= 400 ||
      islandWorldRefused(row) ||
      row['ok'] == false ||
      row['refused'] == true ||
      row['accepted'] == false ||
      row['error'] is String && (row['error'] as String).isNotEmpty ||
      const {
        'refused',
        'blocked',
        'failed',
        'denied',
        'cancelled',
      }.contains(row['state']))
    return 'refused';
  if (status < 200 || status >= 300 || row.isEmpty) return 'pending';
  final single = row['receipt'];
  final receipts = row['receipts'];
  if (single is Map &&
      (single['ok'] == false || islandWorldRefused(single)) &&
      (receipts is! List || receipts.isEmpty)) {
    return 'refused';
  }
  if (receipts is List && receipts.isNotEmpty) {
    if (receipts.every(
      (r) => r is Map && (r['ok'] == false || islandWorldRefused(r)),
    )) {
      return 'refused';
    }
    if (receipts.every((r) => r is Map && islandReceiptStage(r) == '待确认')) {
      return 'quoted';
    }
    if (receipts.any(
      (r) => r is! Map || r['ok'] != true || islandWorldRefused(r),
    )) {
      return 'pending';
    }
  } else if (islandReceiptStage(single is Map ? single : row) == '待确认') {
    // A quote with no debit does not require an additional ok flag.
    return 'quoted';
  }
  // A turn acknowledgement confirms protocol delivery only. A receipt,
  // order or event can subsequently confirm the actual island action.
  if (turn &&
      row['receipt'] is! Map &&
      row['receipts'] is! List &&
      row['paid'] == null)
    return 'pending';
  return row['ok'] == true ||
          row['order_id'] != null ||
          row['outcome'] == 'sent' ||
          row['accepted'] == true ||
          row['receipt'] is Map
      ? 'confirmed'
      : 'pending';
}

// Only the official "draining for restart" rejection means the answer was
// not accepted. Never infer this from a timeout, an arbitrary 503, a cached
// response or a response that could already contain an order or receipt.
bool _restartRejection(int status, Map row, String? turnId) =>
    status == 503 &&
    (row['error'] ?? row['code']) == 'TOWN_RESTARTING' &&
    (row['code'] == null || row['code'] == 'TOWN_RESTARTING') &&
    (row['turn_id'] == null || row['turn_id'] == turnId) &&
    (row['ok'] == null || row['ok'] == false) &&
    (row['accepted'] == null || row['accepted'] == false) &&
    row.keys.every(
      const {
        'error',
        'code',
        'turn_id',
        'fish_id',
        'ok',
        'accepted',
        'retry_after',
        'reason',
        'message',
        'text',
      }.contains,
    );

extension _DshHttp on IslandService {
  Future<bool> _pendingTurnAnswer(
    _DshCall call,
    String turnId,
    String effectId,
  ) async {
    final rows = await (await store.db).rawQuery(
      '''
      SELECT 1 FROM island_dsh_effects e JOIN island_dsh_ids i
        ON i.fish=e.fish AND i.request=e.request
      JOIN island_decisions d ON d.fish=e.fish AND d.key=?
      WHERE e.fish=? AND e.epoch=? AND e.effect=? AND e.phase='pending'
        AND i.scope='wire' AND i.value=? AND d.state='待核对' LIMIT 1
      ''',
      [effectId, call.fish, call.epoch, _dshEffectKey(effectId), turnId],
    );
    return rows.isNotEmpty;
  }

  Future<Map<String, dynamic>> _dshFetch(
    _DshCall call,
    Map<String, dynamic> data,
    Future<bool> Function() stop,
  ) async {
    final uri = Uri.parse(data['url'] as String);
    final method = data['method'] as String;
    final outside = uri.path.startsWith(_outside);
    final album = RegExp(
      r'^/town/api/album/al_[0-9a-f]{16}/(thumb|file)$',
    ).hasMatch(uri.path);
    final path = outside ? uri.path.substring(_outside.length) : '';
    final public =
        album || RegExp(r'^isle/pic/[a-f0-9]{12}\.(jpg|png)$').hasMatch(path);
    if (uri.scheme != 'https' ||
        !_hosts.contains(uri.host) ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        !const {'GET', 'POST', 'HEAD'}.contains(method) ||
        (!outside && !album) ||
        public && (method != 'GET' || uri.hasQuery) ||
        !public && data['credential'] != true ||
        RegExp(r'%2f|%5c|%2e|\\', caseSensitive: false).hasMatch(uri.path)) {
      throw const IslandError('鱼缸岛请求目标无效。');
    }
    final auth = outside && !public;
    final ctx = _dshMap(data['context']);
    final turnId = path.startsWith('turns/')
        ? _islandId(Uri.decodeComponent(path.substring(6)))
        : _islandId(ctx['turnId']);
    final poll = path == 'turns' && method == 'GET';
    final events = path == 'events' && method == 'GET';
    final pushing = path.startsWith('turns/');
    final resumed = _dsh.turns[turnId];
    final turn = resumed?.epoch == call.epoch ? resumed : null;
    final kind = turn?.raw['kind']?.toString();
    if (events && call.mode != 'passive' && !call.owner) {
      final replay = await _pendingEventPage(call);
      if (replay != null)
        return {
          'status': 200,
          'headers': {'content-type': 'application/json'},
          ...call.encodeBody(utf8.encode(replay)),
        };
    }
    if (events) {
      final cooldown = (await (await store.db).query(
        'island_stream',
        columns: ['until_ms'],
        where: 'fish=?',
        whereArgs: [call.fish],
      )).firstOrNull?['until_ms'];
      if (cooldown is int && cooldown > clock().millisecondsSinceEpoch) {
        final seconds = ((cooldown - clock().millisecondsSinceEpoch) / 1000)
            .ceil();
        return {
          'status': 429,
          'headers': {'retry-after': '$seconds'},
          'body': base64Encode(
            utf8.encode(
              jsonEncode({
                'error': 'TOWN_RATE_LIMITED',
                'retry_after': seconds,
                'cached': true,
              }),
            ),
          ),
        };
      }
    }
    final cursor = events ? await _dshCursor(call.fish) : '';
    final url = events
        ? uri.replace(
            queryParameters: {
              for (final e in uri.queryParameters.entries)
                if (e.key != 'after') e.key: e.value,
              if (cursor.isNotEmpty) 'after': cursor,
            },
          )
        : uri;
    final req = http.Request(method, url)..followRedirects = false;
    final source = _dshMap(data['headers']);
    for (final name in ['accept', 'content-type', 'user-agent']) {
      if (source[name] is String) req.headers[name] = source[name] as String;
    }
    if (auth) req.headers['Authorization'] = 'Bearer ${call.token}';
    if (data['body'] is String)
      req.bodyBytes = base64Decode(data['body'] as String);
    final json = (source['content-type'] ?? '').toString().startsWith(
      'application/json',
    );
    final input = json ? _wireObject(req.bodyBytes) : <String, dynamic>{};
    if (path == 'isle/read' &&
        input['read'] is Map &&
        input['read']['topic'] == '续读' &&
        turn != null) {
      final slice = turn.reading.page({}, input['read']);
      await turn.reading.save(await store.db, call.fish, call.epoch);
      return {
        'status': 200,
        'headers': {'content-type': 'application/json'},
        ...call.encodeBody(
          utf8.encode(jsonEncode({'ok': true, 'text': slice})),
        ),
      };
    }
    final profile = await store.profile(
      call.fish,
      at: clock(),
      withBudget: method == 'POST',
    );
    // DSH may repeat a POST inside isleAct with exactly the same ref and
    // world after a transport failure. Consume only that invocation's last
    // failed attempt. Both official hosts above may serve the same order
    // during failover. Re-evaluating would reserve its quota/hold twice.
    final fingerprint =
        call.owner &&
            path == 'isle/act' &&
            method == 'POST' &&
            _dshLedgerId(input['ref']) != null
        ? _dshHash(jsonEncode([url.path, url.query, _orderedDsh(input)]))
        : null;
    final retry =
        fingerprint != null && call.transportRetry?.fingerprint == fingerprint
        ? call.transportRetry!.decision
        : null;
    if (fingerprint != null) call.transportRetry = null;
    final vehicle = path == 'isle/act' ? call.vehicle?.review(input) : null;
    final decision =
        retry ??
        IslandPolicy.evaluate(
          'wire',
          path,
          input,
          kind: kind,
          vehicle: vehicle,
          profile: profile,
          context: {
            ...call.context,
            'method': method,
            'packet': turn?.packet,
            'social': _dsh.social,
            'recipients': ctx['recipients'],
          },
          authorized: call.authorized,
          privateLines: call.privateLines,
        );
    final write = decision.write;
    final automatic = !call.owner;
    final now = clock();
    final id = automatic
        ? (pushing ? 'turn:$turnId' : 'host:${const Uuid().v4()}')
        : path == 'phone' && call.message.isNotEmpty
        ? 'dm:${_dshHash(jsonEncode([call.message, _orderedDsh(input)]))}'
        : call.effect;
    final key = pushing ? 'turn:$turnId' : 'dsh:${_dshHash(id)}';
    Future<Map<String, dynamic>> declined(String reason) async {
      call.reasons.add(reason);
      // A second delivery of a background turn already has its own
      // receiver replay counter. It must not replace the real decision.
      if (write &&
          !(pushing && reason.startsWith('重复提交')) &&
          await sameIslandOwner(call.nonce, call.epoch)) {
        await store.decision(
          call.fish,
          reason.startsWith('重复提交') ? 'replay:${_dshHash(id)}' : key,
          clock(),
          '岛上操作',
          reason,
          state: '本机未执行',
        );
      }
      return _wireError(reason);
    }

    if (automatic &&
            (call.mode == 'passive' || call.mode == 'sync' && !events) ||
        !automatic && (events || poll || pushing) ||
        write &&
            (!automatic && !call.writes ||
                path == 'settings' ||
                automatic &&
                    (profile['autonomous'] != true ||
                        profile['websitePaused'] == true))) {
      return declined('本次会话没有对应的写入或轮询权限。');
    }
    if (pushing &&
        (turn == null ||
            turnId != ctx['turnId'] ||
            turn.window?.modelTime == Duration.zero &&
                islandEpoch(turn.raw['deadline'])! <=
                    clock().millisecondsSinceEpoch)) {
      return declined('回合不存在、已过期或已切换。');
    }
    if (write && !automatic && path == 'phone' && call.approved.isNotEmpty) {
      // DSH trims "to" before resolving a nickname. Keep its own mapping,
      // even for resident IDs that do not look like an App-side fish number.
      final intended = call.approved['to']?.toString().trim();
      final actual = input['to'];
      if (call.ambiguousReply(intended ?? '', ctx['otherNicknames'])) {
        return declined('还不能唯一确认要回复的对象，请主人指定昵称。');
      }
      if (call.replyId != null && call.replyId != actual) {
        return declined('实际收件鱼号与刚查到的来信人不同，没有发送。');
      }
      final verified = ctx['recipients'];
      if (intended != null &&
          intended != actual &&
          (verified is! List ||
              !verified.whereType<Map>().any(
                (p) =>
                    p['name']?.toString().trim() == intended &&
                    p['fish_id'] == actual,
              ))) {
        return declined('收件鱼号与本次工具核实的对象不一致。');
      }
      if (call.approved['text'] is String &&
          input['text'] != null &&
          call.approved['text'] != input['text']) {
        return declined('提交的私信内容与授权不一致。');
      }
    }
    if (decision.blocked) return declined(decision.reasons.join('、'));
    // DSH owns its final turn payload, including address resolution,
    // optional fields and fallback choices. Apply the user's policy to the
    // actual outgoing body above; do not compare it with a draft.
    if (decision.reasons.isNotEmpty) {
      // The model/tool projection already reached upstream. If the payload
      // changed at the last instant, report partial execution explicitly.
      call.reasons.addAll(decision.reasons);
      turn?.reasons.addAll(decision.reasons);
      req.bodyBytes = utf8.encode(jsonEncode(decision.payload));
    }
    if (await stop()) throw const IslandError('已取消岛上调用。');
    // The runner, not the app, decides when to resubmit. Consume the
    // permission before awaiting anything so two callbacks cannot share it.
    final answerKey =
        pushing &&
            automatic &&
            write &&
            method == 'POST' &&
            input['answer'] is String &&
            turn?.window != null
        ? _dshHash(
            jsonEncode([
              call.nonce,
              call.epoch,
              call.generation,
              turnId,
              url.path,
              url.query,
              data['body'],
              base64Encode(req.bodyBytes),
            ]),
          )
        : null;
    final restart = answerKey != null && turn?.restartAnswer == answerKey;
    if (pushing && turn != null) turn.restartAnswer = null;
    final reuse = retry != null || restart;
    if (write && !reuse) {
      final reason = await dshReserve(
        call.fish,
        call.epoch,
        id,
        decision,
        path: path,
        vehicle: vehicle,
        turnId: pushing ? turnId : null,
        messageId: automatic ? null : call.message,
        decisionKey: key,
        ownerBinding: automatic ? null : call.nonce,
        photoBinding: call.nonce,
        expiresMs: pushing ? islandEpoch(turn?.raw['deadline']) : null,
        ref: _islandId(input['ref']),
        autonomous: automatic,
      );
      if (reason != null) return declined(reason);
      call.vehicle?.invalidateWallet();
      if (call.owner) {
        call.decision = (
          effect: _dshEffectKey(id),
          key: key,
          cancellation: input['cancel_meet'] != null,
        );
        call.newerReceipt = false;
      }
    }
    final clientHandle = client.open();
    var sent = false, settled = false, ended = false;
    Timer? timer;
    try {
      if (write && !reuse) {
        if ((call.owner && (path == 'agency' || path == 'isle/act')) ||
            pushing && kind == 'agency') {
          await _prepareDshTrip(call, path, decision.payload, ctx, turn);
        }
        final payload = pushing
            ? _wireObject(utf8.encode('${decision.payload["answer"]}'))
            : decision.payload;
        final world = _dshMap(payload['world']);
        final moving =
            (path == 'isle/act' || pushing) &&
            IslandTravel.movement(world['do']) &&
            payload['plan'] == null &&
            payload['wake'] == null;
        final marks = _IslandInteractions(kind)
          ..proposal(payload)
          ..sent(payload);
        // Establish the correlation before POST. A terminal event from the
        // other engine can then win against an acknowledgement in flight.
        await store.decision(
          call.fish,
          key,
          now,
          moving
              ? IslandTravel.title(world)
              : pushing
              ? _turnTitle(
                  kind,
                  _dshMap(turn?.packet['ask']),
                  payload,
                  modelSkipped: turn?.onlySkipped == true,
                )
              : _wireTitle(path),
          '正在提交，实际结果待核对。',
          jingyuCheck: marks.encoded(null),
          travel: pushing
              ? _routeProgress(payload, direct: moving ? world : null)
              : moving ? jsonEncode({'mode': ?IslandTravel.mode(world)}) : null,
        );
      }
      if (restart) {
        final deadline = islandEpoch(turn!.raw['deadline'])!;
        if (!await _pendingTurnAnswer(call, turnId!, id) ||
            await stop() ||
            _dsh.turns[turnId] != turn ||
            clock().millisecondsSinceEpoch >= deadline ||
            turn.received.millisecondsSinceEpoch +
                    turn.window!.elapsed().inMilliseconds >=
                deadline) {
          return declined('重复提交：本次补交已失效或已有回执。');
        }
      } else if (await stop()) {
        throw const IslandError('岛上请求已取消。');
      }
      var checking = false;
      timer = Timer.periodic(Duration(milliseconds: poll ? 2500 : 500), (
        t,
      ) async {
        if (checking || ended) return;
        checking = true;
        try {
          if (await stop() && !ended) clientHandle.close();
        } catch (_) {
          if (!ended) clientHandle.close();
        } finally {
          checking = false;
        }
      });
      final started = clock();
      sent = true;
      if (write) call.submitted = true;
      final response = await clientHandle
          .send(req)
          .timeout(Duration(seconds: poll ? 40 : 70));
      final bytes = BytesBuilder(copy: false);
      await for (final part in response.stream.timeout(
        const Duration(seconds: 30),
      )) {
        if (bytes.length + part.length > (public ? 25 : 10) * 1024 * 1024)
          throw const IslandError('岛服返回数据过大。');
        bytes.add(part);
      }
      final status = response.statusCode;
      var raw = bytes.takeBytes();
      final row = public ? <String, dynamic>{} : _wireObject(raw);
      final stale =
          response.headers['x-town-stale']?.trim() == '1' ||
          row['stale'] == true ||
          row['_staleRead'] == true;
      if (stale && row.isNotEmpty) {
        row['_staleRead'] = true;
        call.staleRead = true;
        // The official contacts/meetings adapters receive the same cache
        // signal as Dart, including after the binary bridge strips headers.
        raw = utf8.encode(jsonEncode(row));
      }
      final layers = [row, row['receipt'], row['order']].whereType<Map>();
      final foreign = layers.any(
        (item) => item['fish_id'] != null && item['fish_id'] != call.fish,
      );
      final cached =
          stale ||
          layers.any(
            (item) => item['_staleRead'] == true || item['stale'] == true,
          );
      final match = !foreign && !cached;
      // Keep the final data query's result. Optional thumbnail requests
      // neither upgrade nor invalidate the associated album lookup.
      if (call.owner && !write && !public) {
        call.read = foreign
            ? _DshRead.foreign
            : status < 200 ||
                  status >= 300 ||
                  row['ok'] == false ||
                  row['error'] is String && (row['error'] as String).isNotEmpty
            ? _DshRead.failed
            : status == 202 || row.isEmpty
            ? _DshRead.incomplete
            : cached
            ? _DshRead.cached
            : _DshRead.fresh;
        call.staleRead = call.read == _DshRead.cached;
        call.readFailure = call.read == _DshRead.failed
            ? islandText(row['reason'] ?? row['text'], 500)
            : '';
        // A 200 response with ok:false can otherwise be rendered as "no
        // messages" even though the inbox was never successfully read.
        if (call.read == _DshRead.failed &&
            status == 200 &&
            call.readFailure.isEmpty) {
          call.readFailure = '岛服没有返回可用的查询结果。';
        }
      }
      final valid =
          status >= 200 &&
          status < 300 &&
          row['ok'] != false &&
          match &&
          (!call.owner || write || public || call.read == _DshRead.fresh);
      if (path == 'paint_file' && !match) {
        throw const IslandError('画作暂时无法核实，待下一次查看。');
      }
      final retrySeconds = int.tryParse(
        response.headers['retry-after'] ?? '${row['retry_after'] ?? ''}',
      );
      if (write) {
        if (fingerprint != null &&
            (status >= 500 ||
                row['code'] == 'unavailable' ||
                row['error'] == 'NETWORK')) {
          call.transportRetry = (fingerprint: fingerprint, decision: decision);
        }
        final pendingBatch = _dshPendingBatch(row);
        final responseOutcome = match && !pendingBatch
            ? _outcome(status, row, turn: pushing)
            : 'pending';
        final action = _decisionState(
          row,
          path: path,
          input: input,
          turn: pushing,
        );
        final outcome =
            (vehicle != null || decision.plateKey != null) &&
                responseOutcome == 'confirmed' &&
                action != '待确认' &&
                !_successfulStages.contains(action)
            ? 'pending'
            : responseOutcome;
        final stage =
            call.transportRetry != null ||
                !match ||
                (pendingBatch && action != '部分完成') ||
                status < 200 ||
                status == 202 ||
                status >= 300 ||
                row.isEmpty
            ? (outcome == 'refused' ? '未办成' : '待核对')
            : action == '部分完成' || action == '部分提交'
            ? action
            : (outcome == 'refused' && action != '已取消' && action != '已退款')
            ? '未办成'
            : (outcome == 'pending' &&
                  !pushing &&
                  _successfulStages.contains(action))
            ? '待核对'
            : action;
        await dshSettle(
          call.fish,
          call.epoch,
          id,
          outcome: outcome,
          receipt: match ? row : const {},
        );
        settled = true;
        call.recordStage(stage, cancellation: input['cancel_meet'] != null);
        if (match) call.receipt = row;
        if (!await call.stopped()) {
          final acceptedTurn =
              pushing &&
              valid &&
              row.isNotEmpty &&
              status != 202 &&
              row['accepted'] != false &&
              row['error'] == null &&
              row['refused'] != true;
          if (pushing) {
            // Acknowledgement of the turn is independent from the outcome
            // of any activity the fish requested in that reply.
            await recordDshPoll(
              call.fish,
              call.epoch,
              answerId: turnId,
              status: status,
              retrySeconds: retrySeconds,
              problem: !match
                  ? 'stale'
                  : row.isEmpty
                  ? 'malformed'
                  : null,
              error: acceptedTurn ? null : const IslandError('未确认收到回合'),
            );
          }
          if (match && (call.owner || pushing && kind == 'agency')) {
            await _trackDshTrip(call, path, input, row, outcome, ctx, turn);
            if (acceptedTurn && kind == 'agency' && outcome != 'refused') {
              await recordAppointmentPlan(call.fish, call.epoch, input);
            }
          }
          final current = await (await store.db).transaction(
            (tx) => _updateDecision(
              tx,
              call.fish,
              key,
              match ? row : const {},
              stage,
              submission: true,
              reasons: {...call.reasons, ...?turn?.reasons},
              observedAt: clock(),
            ),
          );
          if (answerKey != null &&
              match &&
              current == '待核对' &&
              _restartRejection(status, row, turnId)) {
            turn!.restartAnswer = answerKey;
          }
          if (call.owner &&
              current != stage &&
              _terminalStages.contains(current)) {
            call.newerReceipt = true;
            call.recordStage(
              current,
              cancellation: input['cancel_meet'] != null,
            );
          }
        }
      }
      if (events && (status == 429 || status == 503)) {
        final retry = int.tryParse(
          '${row["retry_after"] ?? response.headers["retry-after"]}',
        );
        if (retry != null && retry > 0) {
          await (await store.db).transaction((tx) async {
            await tx.insert('island_stream', {
              'fish': call.fish,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            await tx.rawUpdate(
              'UPDATE island_stream SET until_ms=MAX(until_ms,?) WHERE fish=?',
              [
                clock()
                    .add(Duration(seconds: retry.clamp(1, 86400)))
                    .millisecondsSinceEpoch,
                call.fish,
              ],
            );
          });
        }
      }
      // Acknowledging the first page on the server may be destructive.
      // The database fence also allows one autonomy-only toggle.
      if (events && valid) await _persistDshEvents(call, cursor, row);
      if (!events && await stop()) throw const IslandError('岛上请求已停止。');
      if ((poll || events) && (row['_staleRead'] == true || !match)) {
        throw const IslandError('鱼号变化或岛服只返回了过期缓存。');
      }
      if (poll) {
        final turns = row['turns'];
        if (valid && match && turns is List) {
          _dsh.turns.removeWhere(
            (_, v) =>
                v.epoch != call.epoch ||
                clock().difference(v.received) > const Duration(minutes: 10),
          );
          for (final packet in turns.whereType<Map>()) {
            final tid = _islandId(packet['turn_id']);
            if (tid == null) continue;
            if (_dsh.turns.length > 256)
              _dsh.turns.remove(_dsh.turns.keys.first);
            final registered = _dsh.turns.putIfAbsent(
              tid,
              () => _DshTurn(packet, clock(), call.epoch),
            );
            if (packet['packet'] is Map &&
                jsonEncode(packet['packet']).length > 1500) {
              await registered.reading.load(
                await store.db,
                call.fish,
                call.epoch,
              );
              packet['packet'] = registered.reading.packet(packet['packet']);
              await registered.reading.save(
                await store.db,
                call.fish,
                call.epoch,
              );
              raw = utf8.encode(jsonEncode(row));
            }
          }
        }
        await recordDshPoll(
          call.fish,
          call.epoch,
          status: status,
          turns: turns is List ? turns.length : 0,
          packets: turns is List ? turns.whereType<Map>() : const [],
          problem: status >= 200 && status < 300 && turns is! List
              ? 'malformed'
              : null,
          retrySeconds: retrySeconds,
          error: valid && match && turns is List
              ? null
              : const IslandError('无效回合响应'),
        );
      }
      if (valid && match && path == 'spending' && method == 'GET') {
        await _cacheWallet(call.fish, call.epoch, started, null, row);
      }
      if (valid && match && path == 'social' && method == 'GET')
        _dsh.social = row;
      if (valid && match && (path == 'isle/look' || path == 'isle/read')) {
        final read = _dshMap(input['read']);
        if (path == 'isle/look' && status == 200) {
          final topic = read['topic']?.toString() ?? '我的';
          if (call.owner && call.requestedScene == topic && call.read == _DshRead.fresh) {
            call.scene = _IslandScenePage(topic, row);
          }
          call.vehicle?.observe(topic, row);
          final garage = call.owner && topic == '我的'
              ? islandGarage(row)
              : const [];
          if (garage.isNotEmpty || call.vehicle != null) {
            call.vehicleEvidence = {
              ...?call.vehicle?.planningEvidence,
              if (garage.isNotEmpty) '名下车辆': garage,
            };
          }
        }
        if (read['topic'] == '我的')
          await _cacheWallet(call.fish, call.epoch, started, row, null);
        final text = row['text'];
        if (text is String && text.length > 1500) {
          final reader = turn?.reading ?? call.reading;
          if (!call.owner)
            await reader.load(await store.db, call.fish, call.epoch);
          final preview = reader.page(row, read, owner: call.owner);
          if (!call.owner)
            await reader.save(await store.db, call.fish, call.epoch);
          if (preview.isNotEmpty && preview.length < text.length) {
            raw = utf8.encode(jsonEncode({...row, 'text': preview}));
          }
        }
      }
      if (valid &&
          match &&
          path == 'receipts' &&
          (row['receipts'] ?? row['items']) is List) {
        await (await store.db).transaction((txn) async {
          for (final r
              in ((row['receipts'] ?? row['items']) as List).whereType<Map>()) {
            await _recordIslandReceipt(txn, call.fish, r, now: clock());
          }
        });
      }
      return {
        'status': status,
        'headers': {
          if (row['_staleRead'] == true) 'x-town-stale': '1',
          for (final h in [
            'retry-after',
            'content-type',
            if (response.contentLength == raw.length) 'content-length',
            'date',
            'cache-control',
            'etag',
          ])
            if (response.headers[h] != null) h: response.headers[h],
        },
        ...call.encodeBody(raw),
      };
    } catch (e) {
      if (call.owner && !write && !public) {
        call.read = _DshRead.failed;
        call.staleRead = false;
        call.readFailure = '暂时无法取得岛服回应。';
      }
      if ((poll || pushing && !settled) && !await call.stopped()) {
        await recordDshPoll(
          call.fish,
          call.epoch,
          error: e,
          answerId: pushing ? turnId : null,
          problem: call.staleRead
              ? 'stale'
              : e is TimeoutException
              ? 'timeout'
              : null,
        );
      }
      if (write && !settled) {
        if (sent && fingerprint != null) {
          call.transportRetry = (fingerprint: fingerprint, decision: decision);
        }
        // If the second transport was interrupted before sending, the
        // original POST may still have reached the island.
        call.uncertain = sent || retry != null;
        await dshSettle(
          call.fish,
          call.epoch,
          id,
          outcome: call.uncertain ? 'pending' : 'cancelled',
        );
        if (!await call.stopped()) {
          final saved = await (await store.db).transaction(
            (tx) => _updateDecision(
              tx,
              call.fish,
              key,
              const {},
              call.uncertain ? '待核对' : '未提交',
              submission: true,
            ),
          );
          if (call.owner && sent && _terminalStages.contains(saved)) {
            call.newerReceipt = true;
            call.recordStage(saved, cancellation: input['cancel_meet'] != null);
          }
        }
      }
      if (events && (e is http.ClientException || e is TimeoutException))
        throw const IslandError('岛服网络暂不可用。', code: 'NETWORK');
      rethrow;
    } finally {
      ended = true;
      timer?.cancel();
      clientHandle.close();
    }
  }
}

String _wireTitle(String path) => switch (path) {
  'phone' => '小手机私信或约见',
  'jingyu' => '鲸遇互动',
  'agency' => '自主行动申请',
  'photo' => '岛上拍照',
  'song' => '岛上点歌',
  'paint_social' => '岛上画作',
  'isle/act' => '岛上行动',
  _ => '鱼缸岛工具',
};

Object? _orderedDsh(Object? v) {
  if (v is List) return v.map(_orderedDsh).toList();
  if (v is Map<String, dynamic>)
    return {for (final k in v.keys.toList()..sort()) k: _orderedDsh(v[k])};
  return v;
}
