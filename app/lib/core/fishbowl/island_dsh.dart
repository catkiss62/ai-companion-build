part of 'island_service.dart';

typedef IslandRunnerWindow = ({int epoch, bool resting, String? session});

// Instance state only. Neither platform plugins nor the JS process can select
// another binding's credentials by submitting an ID in a callback.
class _DshState {
  String? key;
  int generation = 0;
  ({int lease, String mode, IslandRunnerWindow window, DateTime at})? confirmed;
  final chunks = <String, (Uint8List, int)>{};
  final turns = <String, _DshTurn>{};
  // Same lifetime as the bound workspace. No excerpts in receipts or backups.
  final visitHints = <(String, String, int, _VisitRow), String>{};
  Map<String, dynamic> social = {};
  void clear() {
    generation++;
    key = null;
    confirmed = null;
    turns.clear();
    visitHints.clear();
    chunks.clear();
    social = {};
  }
}

class _DshTurn {
  _DshTurn(this.raw, DateTime now, this.epoch)
    : window = islandEpoch(raw['deadline']) == null
          ? null
          : IslandModelWindow.fromPacket(raw, now),
      received = now;
  final Map raw;
  final int epoch;
  final DateTime received;
  final IslandModelWindow? window;
  final reading = IslandReading();
  // Single-use permission for the original runner's next answer attempt.
  // Discarded with this turn on shutdown, rebinding and restore.
  String? restartAnswer;
  String? appointmentHint;
  // One optional local lookup even when this turn asks to read more island data.
  String? lifeHint;
  bool serviceTurn = false;
  // Never infer the model's intention from a post-processed plugin reply.
  // Null also covers an automatic wake without a model call.
  bool? onlySkipped;
  final reasons = <String>{};
  Map get packet => raw['packet'] is Map ? raw['packet'] as Map : const {};
}

Map<String, dynamic> _dshMap(Object? value) =>
    value is Map ? Map<String, dynamic>.from(value) : {};
String _dshHash(String value) => sha256.convert(utf8.encode(value)).toString();

enum _DshRead { fresh, cached, failed, foreign, incomplete }

class _DshCall {
  _DshCall(this.service, this.binding, this.profile, this.key, this.cancelled)
    : generation = service._dsh.generation;
  final int generation;
  final IslandService service;
  final Map<String, dynamic> binding, profile;
  final String key;
  final Future<bool> Function() cancelled;
  String get fish => binding['id'] as String;
  String get nonce => binding['nonce'] as String;
  String get token => binding['token'] as String;
  int get epoch => profile['epoch'] as int;
  String mode = 'passive', effect = '', message = '';
  String stage = '';
  // Valid for one in-flight official tool only. The model never sees this
  // token and cannot initiate a retry via request arguments.
  ({String fingerprint, IslandVerdict decision})? transportRetry;
  IslandVehicleSession? vehicle;
  Map<String, Object>? vehicleEvidence;
  bool staleRead = false, newerReceipt = false;
  _DshRead? read;
  String readFailure = '';
  _IslandScenePage? scene;
  String? requestedScene;
  ({String effect, String key, bool cancellation})? decision;
  // A single tool can make several reads and fall back after a rejected
  // attempt. Only the linked effect of its last actual write can supersede
  // the HTTP response while the original renderer is still running.
  Future<void> refreshStage() async {
    final link = decision;
    if (!owner || !submitted || link == null || await stopped()) return;
    final rows = await (await service.store.db).rawQuery(
      '''
      SELECT d.state FROM island_decisions d JOIN island_dsh_ids i
      ON d.fish=i.fish AND d.key=i.value AND i.scope='decision'
      JOIN island_dsh_effects e ON e.fish=i.fish AND e.request=i.request
      WHERE d.fish=? AND d.key=? AND e.effect=? AND e.epoch=?
    ''',
      [fish, link.key, link.effect, epoch],
    );
    final current = rows.singleOrNull?['state'];
    if (current is String &&
        current != stage &&
        _terminalStages.contains(current) &&
        !await stopped()) {
      newerReceipt = true;
      recordStage(current, cancellation: link.cancellation);
    }
  }

  void recordStage(String value, {bool cancellation = false}) {
    stage = value;
    refused =
        value == '未办成' || value == '已退款' || value == '已取消' && !cancellation;
    confirmed =
        _successfulStages.contains(value) || value == '已取消' && cancellation;
    uncertain = value == '待核对';
  }

  bool owner = false,
      writes = false,
      submitted = false,
      confirmed = false,
      refused = false,
      uncertain = false;
  final reasons = <String>{};
  Map<String, dynamic> receipt = {}, context = {};
  List<String> authorized = const [], privateLines = const [];
  final reading = IslandReading();
  Map<String, dynamic> approved = {};
  String? replyId;
  // Confine private context to this Dart call. The adapter sends just a
  // boolean to the plugin and compares its candidate nicknames locally.
  List<String>? replyRefs;
  bool ambiguousReply(String intended, Object? alternatives) {
    final lines = replyRefs;
    if (lines == null || alternatives is! List || intended.isEmpty) return false;
    final rest = [for (final line in lines) line.replaceAll(intended, ' ')];
    return alternatives.whereType<String>().any(
      (name) => name.isNotEmpty && rest.any((line) => line.contains(name)),
    );
  }

  Future<bool> stopped() async =>
      generation != service._dsh.generation ||
      key != service._dsh.key ||
      await cancelled() ||
      !await service.sameIslandOwner(nonce, epoch) ||
      generation != service._dsh.generation;
  Future<void> check() async {
    if (await stopped()) throw const IslandError('岛上任务已停止或存档已切换。');
  }

  final _localChunks = <String, (Uint8List, int)>{};
  Map<String, (Uint8List, int)> get _chunks =>
      owner ? _localChunks : service._dsh.chunks;
  Map<String, String> encodeBody(Uint8List bytes) {
    if (bytes.length <= _binaryStep) return {'body': base64Encode(bytes)};
    if (_chunks.length >= 8) _chunks.remove(_chunks.keys.first);
    final id = const Uuid().v4();
    _chunks[id] = (bytes, 0);
    return chunk(id);
  }

  Map<String, String> chunk(String id) {
    final (bytes, start) = _chunks.remove(id)!;
    final end = (start + _binaryStep).clamp(start, bytes.length);
    if (end < bytes.length) _chunks[id] = (bytes, end);
    return {
      'body': base64Encode(Uint8List.sublistView(bytes, start, end)),
      if (end < bytes.length) 'stream': id,
    };
  }

  Future<Object?> callback(
    String method,
    Map<String, dynamic> data,
    Future<bool> Function() abort,
  ) async {
    Future<bool> stop() async => await abort() || await stopped();
    if (data['__key'] != key || await stop()) {
      throw const IslandError('岛上会话已失效。');
    }
    if (method == 'journalHeld' && !owner && mode == 'active') {
      // No action content accompanies this signal; do not guess which
      // outbound request or person the plugin's own hold applied to.
      await service.store.decision(
        fish,
        'held:${const Uuid().v4()}',
        service.clock(),
        '岛上守则',
        '官方插件按已设置的守则暂停了一项操作。',
        state: '插件暂停',
      );
      return {};
    }
    if (method == 'eventsCommitted' && !owner && mode != 'passive') {
      await service._finishEventPage(this, data['cursor']);
      return {};
    }
    if (method == 'fetchChunk') return chunk(data['stream'] as String);
    if (method == 'fetch') return service._dshFetch(this, data, stop);
    if (method == 'model') return service._dshModel(this, data, stop);
    throw const IslandError('无法识别的宿主请求。');
  }

  Future<Object?> send(String method, Map<String, dynamic> data) async {
    await check();
    return (service.dshTransport ?? defaultDshTransport).request(
      key,
      method,
      {'__key': key, ...data},
      callback: callback,
      cancelled: cancelled,
      timeout: Duration(
        seconds: method == 'invoke'
            ? 180
            : method == 'resolvePeer'
            ? 65
            : 35,
      ),
    );
  }
}

extension IslandDsh on IslandService {
  Future<Map<String, dynamic>?> dshProfile() async {
    final b = await _binding();
    if (b == null) return null;
    return {
      ...await store.profile(b['id'] as String, withBudget: false),
      'binding': b['nonce'],
    };
  }

  Future<String> _dshCursor(String fish) async {
    final rows = await (await store.db).query(
      'island_stream',
      columns: ['cursor'],
      where: 'fish=?',
      whereArgs: [fish],
    );
    return rows.firstOrNull?['cursor'] as String? ?? '';
  }

  // Both Flutter engines derive exactly the same identity. The UI may
  // have never opened this host when it disables or restores the binding.
  Future<({String key, String? from, String? generation})> _dshWorkspace(
    String fish,
    String nonce,
  ) async {
    final rows = await (await store.db).rawQuery(
      'SELECT r.lineage,g.generation,h.fish AS migrate,h.source FROM fish f '
      'LEFT JOIN island_runtime r ON r.fish=f.id '
      'LEFT JOIN island_dsh_rule_handoff h ON h.fish=f.id '
      'LEFT JOIN island_dsh_generation g ON g.fish=f.id WHERE f.id=?',
      [fish],
    );
    final row = rows.single;
    // Derive BOTH labels using the current credential and save lineage.
    // A generation marker alone never grants access to a different binding.
    String key(Object? generation) =>
        _dshHash(jsonEncode([fish, nonce, row['lineage'] ?? '', ?generation]));
    return (
      key: key(row['generation']),
      from: row['migrate'] != null ? key(row['source']) : null,
      generation: row['generation'] as String?,
    );
  }

  Future<_DshCall> _dshStart(
    String nonce,
    Future<bool> Function() cancelled,
  ) async {
    final b = await _require(nonce, enabled: true);
    final fish = b['id'] as String;
    final profile = await store.profile(fish, withBudget: false);
    final workspace = await _dshWorkspace(fish, nonce);
    final key = workspace.key;
    if (await cancelled() ||
        !await sameIslandOwner(nonce, profile['epoch'] as int)) {
      throw const IslandError('鱼缸岛会话已切换。');
    }
    if (_dsh.key != key) {
      _dsh.clear();
      _dsh.key = key;
    }
    final call = _DshCall(this, b, profile, key, cancelled);
    final cursor = await _dshCursor(fish);
    await call.send('start', {
      'ownerSid': 'companion-${key.substring(0, 24)}',
      if (workspace.from != null) 'ruleSource': _dshHash(workspace.from!),
      'fishId': fish,
      'code': 'fbo_${_dshHash("dsh:$nonce")}',
      'name': profile['name'] ?? fish,
      'mode': 'passive',
      'persona': _islandPersona(islandText(profile['name'] ?? fish, 32), fish),
      if (cursor.isNotEmpty) 'eventsAfter': cursor,
      'agencyDirectReply': true,
    });
    if (workspace.from != null) {
      await call.check();
      // An overlapping off/on cycle must retain its own handoff.
      await (await store.db).rawDelete(
        'DELETE FROM island_dsh_rule_handoff WHERE fish=? AND EXISTS '
        '(SELECT 1 FROM island_dsh_generation WHERE fish=? AND generation=?)',
        [fish, fish, workspace.generation],
      );
    }
    return call;
  }

  Future<void> dshBackground(
    String nonce,
    String mode, {
    required Future<bool> Function() cancelled,
    IslandRunnerWindow? heartbeat,
  }) async {
    // The lease and local switches have already been checked on this tick.
    // Only reuse an acknowledged runner while its original cancellation
    // guard still describes this exact lease, rest window and timed session.
    // Ordinary foreground calls do not use this shortcut.
    final lease = receiver._generation;
    final last = _dsh.confirmed;
    final key = _dsh.key;
    final now = clock();
    if (heartbeat != null && last != null && key != null &&
        last.lease == lease && last.mode == mode && last.window == heartbeat &&
        receiver.held && receiver._mode == mode &&
        receiver._scope == '$nonce:${heartbeat.epoch}' &&
        !now.isBefore(last.at) && now.difference(last.at) < const Duration(minutes: 1)) {
      final transport = dshTransport ?? defaultDshTransport;
      if (transport is DshRunnerStatus && transport.hasRunner(key, mode)) {
        if (await cancelled()) throw const IslandError('鱼缸岛会话已切换。');
        return;
      }
    }
    _dsh.confirmed = null;
    final call = await _dshStart(nonce, cancelled);
    if (mode == 'active' && call.profile['autonomous'] != true) mode = 'sync';
    if (call.profile['autonomous'] == true &&
        (call.profile['websitePaused'] == true ||
            call.profile['state'] == 'paused')) {
      mode = 'passive';
    }
    call.mode = mode;
    // On the first online poll the timed worker may still be waiting for
    // its five-second tick. Reserve the wake only for a due official go.
    // An ordinary direct walk never needs an agency turn.
    var pending = false;
    if (mode == 'active') {
      final rows = await (await store.db).rawQuery(
        '''
        SELECT s.go_args FROM island_sessions s JOIN island_wishes w
          ON w.ref=s.ref AND w.fish=s.fish AND w.binding=s.binding AND w.epoch=s.epoch
        WHERE s.fish=? AND s.binding=? AND s.epoch=? AND s.state='running'
          AND w.kind='go' AND w.phase IN ('dsh_pending','dsh_started')
          AND s.end_ms>? LIMIT 1
        ''',
        [call.fish, nonce, call.epoch, clock().millisecondsSinceEpoch],
      );
      if (rows.isNotEmpty) {
        final args = rows.single['go_args'] as String;
        final saved = _wireObject(utf8.encode(args));
        pending =
            args.isEmpty ||
            saved.isNotEmpty && IslandTimeRequest.walkDestination(saved) == null;
      }
    }
    await call.send('setMode', {
      'mode': mode,
      if (pending) 'ownerWakePending': true,
    });
    if (heartbeat != null && call.epoch == heartbeat.epoch &&
        call.generation == _dsh.generation && lease == receiver._generation &&
        receiver.held && receiver._mode == mode) {
      _dsh.confirmed = (lease: lease, mode: mode, window: heartbeat, at: now);
    }
  }

  Future<void> dshStop({bool currentBinding = false, String? nonce}) async {
    final keys = <String>{?_dsh.key};
    _dsh.clear();
    receiver._invalidate();
    if (currentBinding) {
      try {
        final b = await _binding();
        if (b != null && (nonce == null || b['nonce'] == nonce)) {
          keys.add(
            (await _dshWorkspace(b['id'] as String, b['nonce'] as String)).key,
          );
        }
      } catch (_) {
        // The transfer freeze and durable epoch still fence the other engine
        // when secure storage is unavailable during snapshot recovery.
      }
    }
    for (final key in keys) {
      try {
        await (dshTransport ?? defaultDshTransport).close(key);
      } catch (_) {
        // Closing a host that is already detached is idempotent.
      }
    }
  }

  Future<List<Map<String, dynamic>>> dshTools(
    String nonce, {
    required Future<bool> Function() cancelled,
  }) async {
    final call = await _dshStart(nonce, cancelled);
    final answer = _dshMap(await call.send('tools', {}))['tools'];
    await call.check();
    if (answer is! List) throw const IslandError('鱼缸岛工具注册未完成。');
    return answer.whereType<Map>().map(_dshMap).toList();
  }

  // Read only the current official journal. Never ask the model to paraphrase it.
  Future<({String text, bool spend, bool promise})> _dshRulesSnapshot(
    String nonce, {
    required Future<bool> Function() cancelled,
  }) async {
    final call = await _dshStart(nonce, cancelled);
    call.owner = true;
    final raw = _dshMap(
      await call.send('rulesSnapshot', {
        'context': {'owner': true},
      }),
    );
    await call.check();
    final text = raw['text'], hold = raw['hold'];
    if (text is! String || hold is! List) {
      throw const IslandError('暂时读不到岛上守则。');
    }
    return (
      text: text,
      spend: hold.contains('spend'),
      promise: hold.contains('promise'),
    );
  }

  Future<Map<String, dynamic>?> dshResolvePeer(
    String nonce,
    String name, {
    required Future<bool> Function() cancelled,
    List<String>? replyRefs,
  }) async {
    final call = await _dshStart(nonce, cancelled);
    call.owner = true;
    final peer = _dshMap(
      await call.send('resolvePeer', {
        'name': name,
        if (replyRefs != null) 'checkReply': true,
        'context': {'owner': true},
      }),
    );
    await call.check();
    call.replyRefs = replyRefs;
    if (peer['id'] == null || peer['name'] == null ||
        call.ambiguousReply(name, peer['otherNicknames'])) {
      return null;
    }
    return {'id': peer['id'], 'name': peer['name']};
  }

  Future<Map<String, dynamic>> dshInvoke(
    String nonce,
    String name,
    Map<String, dynamic> args, {
    required String messageId,
    required String effectId,
    required Future<bool> Function() cancelled,
    List<String> authorized = const [],
    List<String> privateLines = const [],
    bool writes = true,
    bool ownerApproval = false,
    bool ownerPhoto = false,
    bool inspectScene = false,
    String? replyId,
    List<String>? replyRefs,
    IslandVehicleSession? vehicle,
    DateTime? ownerAt,
  }) async {
    final call = await _dshStart(nonce, cancelled);
    if (writes && vehicle != null && vehicle.matches(nonce, messageId)) {
      call.vehicle = vehicle;
      if (name == 'fishbowl_isle_look' && (args['topic'] ?? '我的') == '我的') {
        vehicle.invalidateWallet();
      }
    }
    if (inspectScene && name == 'fishbowl_isle_look' &&
        const {'地图','样子'}.contains(args['topic'])) {
      call.requestedScene = args['topic'] as String;
    }
    call
      ..owner = true
      ..effect = effectId
      ..message = messageId
      ..writes = writes
      ..authorized = authorized
      ..privateLines = privateLines
      ..context = {
        'owner': true,
        'ownerPhoto': ownerPhoto,
        'ownerApproval': ownerApproval,
        'messageId': messageId,
        'effectId': effectId,
        if (ownerApproval && ownerAt != null)
          'ownerAt': ownerAt.millisecondsSinceEpoch,
        if (ownerApproval && authorized.isNotEmpty)
          'ownerWords': authorized.first,
      };
    final verdict = IslandPolicy.evaluate(
      'tool',
      name,
      args,
      profile: await store.profile(call.fish, at: clock()),
      vehicle: name == 'fishbowl_isle_act' ? call.vehicle?.review(args) : null,
      authorized: authorized,
      privateLines: privateLines,
      context: {...call.context, 'social': _dsh.social},
    );
    call.writes = writes && verdict.write;
    call.approved = verdict.payload;
    call.replyId = replyId;
    call.replyRefs = replyRefs;
    call.reasons.addAll(verdict.reasons);
    final denied =
        verdict.blocked ||
        verdict.write && (!writes || effectId.isEmpty || messageId.isEmpty);
    var text = '';
    bool error = false;
    var journalSaved = false;
    Map<String, dynamic>? inboxPeer;
    if (!denied) {
      try {
        final result = _dshMap(
          await call.send('invoke', {
            'name': name,
            'args': verdict.payload,
            if (replyRefs != null) 'checkReply': true,
            'context': call.context,
          }),
        );
        await call.check();
        if (name == 'fishbowl_town_phone' && result['inboxPeer'] is Map) {
          inboxPeer = _dshMap(result['inboxPeer']);
        }
        journalSaved =
            name == 'fishbowl_town_rules' &&
            verdict.write &&
            !call.submitted &&
            result['journalSaved'] == true;
        text = islandText(result['text'], 8000);
      } catch (_) {
        error = true;
      }
    }
    if (call.submitted) {
      try {
        await call.refreshStage();
      } catch (_) {
        // The wire result remains valid even when local history is unavailable.
      }
    }
    // Some official tools render both errors and successful reads as text.
    // A local log/rules lookup needs no island response. For online tools
    // even an explicit "not available" can be returned without a new GET.
    final read =
        !verdict.write &&
            !call.submitted &&
            !denied &&
            call.reasons.isEmpty &&
            name != 'fishbowl_town_rules' &&
            name != 'fishbowl_my_log'
        ? error
              ? _DshRead.failed
              : call.read ?? _DshRead.incomplete
        : null;
    final readStage = switch (read) {
      _DshRead.failed => '查询失败',
      _DshRead.cached => '缓存资料',
      _DshRead.incomplete || _DshRead.foreign => '未核实',
      _ => null,
    };
    final status =
        call.uncertain ||
            (error && call.submitted && !call.confirmed && !call.refused)
        ? 'pending'
        : journalSaved ||
              call.confirmed ||
              call.stage.isNotEmpty && !call.refused
        ? 'succeeded'
        : call.refused
        ? 'failed'
        : denied || call.reasons.isNotEmpty
        ? 'blocked'
        : error || read == _DshRead.failed
        ? 'failed'
        : verdict.write || text.isEmpty || readStage != null
        ? 'no_result'
        : 'succeeded';
    if (call.newerReceipt) {
      call.reasons.removeWhere((reason) => reason.startsWith('重复提交'));
    }
    final reason = call.reasons.join('、');
    if (call.newerReceipt) {
      text = [
        if (text.isNotEmpty) '较早的插件返回（进度已更新）：$text',
        '最新岛服回执为${call.stage}。按这个结果回答。',
      ].join('\n');
    }
    if (status == 'pending') {
      // A fallback sentence produced by a renderer cannot establish success.
      // Keep the official message, when available, as provisional evidence.
      final report = call.receipt;
      final note = islandText(report['text'] ?? report['reason'], 1500);
      final phase = _unresolvedPhase(report);
      text = [
        '已提交，暂未取得明确回执。请查岛上最新状态，核实后按岛服指示继续。',
        if (phase.isNotEmpty) '岛服状态（待核实）$phase',
        if (note.isNotEmpty) '岛服原话（待核实）$note',
      ].join(' ');
    }
    if (read == _DshRead.foreign) {
      text = '本次返回的资料与当前绑定不符，未核实。';
    } else if (read == _DshRead.failed) {
      text = '本次查询失败，未核实。${call.readFailure.isEmpty ? text : call.readFailure}';
    } else if (call.staleRead && !call.submitted) {
      text = '本次包含岛服缓存资料，无法确认当前状态。$text';
    } else if (read == _DshRead.incomplete) {
      text = '未取得可核实的岛服资料。$text';
    }
    if (status == 'blocked') {
      text = '本机未执行。${reason.isEmpty ? "本次没有写入授权。" : reason}';
    }
    if (status == 'failed' && text.isEmpty) {
      text = call.refused ? '岛服未接受本次操作。' : '鱼缸岛宿主暂未完成调用。';
    }
    if (status == 'no_result' && text.isEmpty) text = '没有取得操作结果。';
    if (verdict.write && !call.submitted && !await call.stopped()) {
      // A suppressed replay must not overwrite the original operation's
      // real receipt. Use a distinct diagnostic row for this attempt.
      final replay = call.reasons.any((s) => s.startsWith('重复提交'));
      await store.decision(
        call.fish,
        replay ? 'replay:${_dshHash(effectId)}' : 'dsh:${_dshHash(effectId)}',
        clock(),
        journalSaved ? '岛上守则' : '鱼缸岛工具',
        journalSaved
            ? '官方插件已保存并读回，未请求岛服。'
            : reason.isEmpty
            ? '没有提交写入请求。'
            : reason,
        state: journalSaved
            ? '插件已保存'
            : denied
            ? '本机未执行'
            : '未提交',
      );
    }
    String? visual;
    final fresh = status == 'succeeded' && read == _DshRead.fresh && !call.staleRead;
    if (call.requestedScene != null) {
      visual = await _observeRequestedScene(call, fresh);
      // DSH renders caption-only text because the App handles the pixels
      // separately. Keep the caption without its now misleading capability note.
      text = text.replaceFirst('【这一页带了图，你这边看不了图；图上画的是】', '【岛服图注】');
    } else if (name == 'fishbowl_isle_look' &&
        args['topic'] == '怎么做' && args['verb'] == 'walk') {
      await _recordLook(call.fish, 'walk', fresh ? 'received' : 'unverified');
    }
    return {
      'status': status,
      'text': text,
      if (visual != null) 'sceneObservation': visual,
      if (status == 'succeeded' && !call.staleRead && !call.submitted &&
          inboxPeer != null && inboxPeer['fish_id'] != call.fish)
        'inboxPeer': inboxPeer,
      if (status == 'succeeded' &&
          !call.staleRead &&
          !call.submitted &&
          call.vehicleEvidence != null)
        'vehicleEvidence': call.vehicleEvidence,
      if (journalSaved) 'journalSaved': true,
      'submitted': call.submitted,
      'confirmed': call.confirmed,
      if (call.stage.isNotEmpty)
        'stage': call.stage
      else if (readStage != null)
        'stage': readStage,
      if (call.staleRead) 'stale': true,
      if (reason.isNotEmpty) 'reason': reason,
      if (call.receipt.isNotEmpty) 'receipt': call.receipt,
    };
  }

  Future<Map<String, dynamic>> _dshModel(
    _DshCall call,
    Map<String, dynamic> data,
    Future<bool> Function() stop,
  ) async {
    final ctx = _dshMap(data['context']);
    final id = _islandId(data['turnId'] ?? ctx['turnId']);
    final turn = _dsh.turns[id];
    if ((id != null && (turn == null || turn.epoch != call.epoch)) ||
        !call.owner && call.mode != 'active') {
      throw const IslandError('回合已结束。');
    }
    final profile = await store.profile(call.fish, at: clock());
    final kind = islandText(
      turn?.raw['kind'] ?? data['kind'] ?? data['slot'],
      48,
    );
    final plain = data['format'] == 'text';
    final messages = [
      for (final row in (data['messages'] as List).whereType<Map>())
        {'role': row['role'], 'content': row['content']},
    ];
    final appointment = turn != null && (kind == 'agency' || kind == 'visit')
        ? (turn.appointmentHint ??= await appointmentCue(
            call.fish,
            call.nonce,
            call.epoch,
            turn.packet,
          ))
        : '';
    final freeChoice = kind == 'agency' && !call.owner && turn != null &&
        ctx['pendingWish'] != true && ctx['serviceTurn'] != true &&
        IslandLifeContext.freeTurn(
          turn.packet, hasAppointment: appointment.isNotEmpty,
        );
    var preferenceHint = '';
    var photoGuide = false;
    if (kind == 'agency' && preference != null) {
      try {
        final cue = await (() async {
          if (await islandSession(call.nonce, activeOnly: true) != null) {
            return '';
          }
          photoGuide = freeChoice;
          if (!freeChoice || preference != companionIslandPreference) {
            return preference!();
          }
          final currentTurn = _dsh.turns[id];
          if (currentTurn == null || !identical(currentTurn, turn)) return '';
          final cached = currentTurn.lifeHint;
          if (cached != null) return cached;
          currentTurn.lifeHint = '';
          return IslandLifeContext.cue(
            photoExperiences: () => islandPhotoExperiences(call.fish, call.nonce),
          );
        })().timeout(const Duration(milliseconds: 250));
        if (photoGuide && preference == companionIslandPreference) {
          turn?.lifeHint = cue;
        }
        if (cue.isNotEmpty) preferenceHint = '仅作轻度偏好，按自己喜好决定，不向外转述。$cue';
      } catch (_) {
        // Optional App context must never interrupt an official turn.
      }
    }
    if (await stop()) throw const IslandError('已停止。');
    final living = kind == 'agency'
        ? '可按需租个人床位，第一次可先短租，现住处按岛服资料决定。$islandDrivingHint出行方式自己选，赶时间可参考岛服给出的全程预计时间，别只按车速判断。普通用车费用计日常，不能自行买车。\n$_outingGuide\n'
        : '';
    final instructions =
        '岛上你的鱼号是 ${call.fish}，昵称是${profile["name"]}。只交朋友，不更换头像，不参与借贷、买地、经营与现实支付。$living'
        '${plain ? "本次只返回 JSON 对象，text 字段为你按要求给出的完整原文。" : ""}';
    messages.insert(0, {'role': 'system', 'content': instructions});
    // Keep the official persona in the stable prefix. Recompute the wallet,
    // preferences and appointment on every turn, ahead of any conversation.
    final calendar = identical(this, IslandService.instance) && kind == 'agency'
        ? await IslandCalendar.hint(call.fish, clock()).timeout(
            const Duration(milliseconds: 300), onTimeout: () => '')
        : '';
    final contextAt = messages.takeWhile((m) => m['role'] == 'system').length;
    messages.insert(contextAt, {
      'role': 'system',
      'content': '${_ordinaryLimitText(profile, photoGuide: photoGuide)}$preferenceHint$appointment$calendar',
    });
    final output = await decide(
      messages: messages,
      lane: 'fishbowl_$kind',
      cancelled: stop,
      window: turn?.window,
      fixedHigh: profile['fixedHigh'] == true,
    );
    if (await stop()) throw const IslandError('回合已停止。');
    final proposal = plain
        ? {'answer': output['text'] ?? output['answer'] ?? ''}
        : output;
    if (kind == 'agency' && turn != null) {
      // A hold can remove a purchase and request a corrected answer of
      // "none". Keep the original attempt visible in this classification.
      turn.onlySkipped = turn.onlySkipped != false && _agencySkip(proposal);
    }
    final verdict = IslandPolicy.evaluate(
      'turn',
      kind,
      proposal,
      kind: kind,
      profile: await store.profile(call.fish, at: clock()),
      context: {...ctx, 'packet': turn?.packet, 'social': _dsh.social},
      authorized: call.authorized,
      privateLines: call.privateLines,
    );
    turn?.reasons.addAll(verdict.reasons);
    if (verdict.blocked) {
      await store.decision(
        call.fish,
        'turn:$id',
        clock(),
        '岛上回合',
        verdict.reasons.join('、'),
        state: '本机未执行',
      );
      return {'blocked': true, 'reason': verdict.reasons.join('、'), 'text': ''};
    }
    return {
      'text': plain ? verdict.payload['answer'] : jsonEncode(verdict.payload),
    };
  }
}
