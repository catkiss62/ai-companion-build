import 'dart:convert';
import 'mcp_protocol.dart';

/// One bounded envelope traversal for business failures, identity and state.
/// Inventory/entities are state data, not envelopes whose IDs identify a save.
abstract final class CedarPayloadEnvelope {
  static const wrappers = {'data', 'result', 'state', 'snapshot', 'structuredcontent', 'text'};
  static List<Object?>? unpack(Object? value) {
    final nodes = <Object?>[];
    var remaining = 2048;
    bool visit(Object? item, int depth) {
      if (depth > 16 || --remaining < 0) return false;
      if (item is String) {
        final text = item.trim();
        if (text.startsWith('{') || (text.startsWith('[') &&
            RegExp(r'^\[\s*(?:[\{\[\"0-9-]|true|false|null|\])').hasMatch(text)) || text.startsWith('"')) {
          try { return visit(jsonDecode(text), depth + 1); } catch (_) {
            if (!text.startsWith('"')) return false;
          }
        }
      }
      nodes.add(item);
      if (item is List) {
        for (final child in item) { if (!visit(child, depth + 1)) return false; }
      } else if (item is Map) {
        for (final entry in item.entries) {
          if (wrappers.contains(entry.key.toString().toLowerCase()) &&
              !visit(entry.value, depth + 1)) return false;
        }
      }
      return true;
    }
    return visit(value, 0) ? nodes : null;
  }

  static bool rejected(List<Object?> nodes) => nodes.any((value) {
    if (value is String) return CedarPlatformActionPolicy.explicitlyRejected(value);
    if (value is! Map) return false;
    for (final entry in value.entries) {
      final key = entry.key.toString().toLowerCase();
      final v = entry.value;
      if (const {'ok','success','accepted','action_accepted','ack','received'}.contains(key) && v == false) return true;
      if (key == 'iserror' && v == true) return true;
      if (const {'error','errors'}.contains(key) && v != null && v != false && v != 0 &&
          (v is! String || v.trim().isNotEmpty) &&
          (v is! List || v.isNotEmpty) && (v is! Map || v.isNotEmpty)) return true;
      if (const {'message','text'}.contains(key) && v is String &&
          CedarPlatformActionPolicy.explicitlyRejected(v)) return true;
    }
    return false;
  });
}

/// Explicit service feedback only; never infer a failure from NPC flavour text.
abstract final class CedarActionFeedback {
  static String businessText(String input) {
    const marker='[MCP_STRUCTURED_CONTENT]\n';
    var text=input.trim();
    if(text.contains(marker)) {
      final at=text.lastIndexOf(marker);
      final primary=businessText(text.substring(0,at));
      final structured=businessText(text.substring(at+marker.length));
      return primary.isEmpty?structured:primary==structured?primary:'$primary\n$structured';
    }
    for(var depth=0;depth<8;depth++) {
      try {
        final value=jsonDecode(text);
        if(value is String){text=value.trim();continue;}
        if(value is Map) {
          final inner=value['text']??value['result']??value['data'];
          if(inner is String){text=inner.trim();continue;}
          if(inner is Map){text=jsonEncode(inner);continue;}
        }
      } catch(_) { /* Plain service text is the normal case. */ }
      break;
    }
    return text;
  }
  // Only an explicit protocol response warrants a guide check. A character
  // saying they don't know somebody is not a protocol error.
  static final _unknownCommand = RegExp(
    r'^\s*(?:错误[:：]\s*)?(?:未知(?:指令|命令)|不认识(?:指令|命令)|unknown command\b|'
    r'不认识「[a-z][a-z0-9_ .:-]{0,80}」[。.!！]?\s*试试\s*(?:cmd\()?[^\n]{0,8}help\b)',
    caseSensitive: false);

  static final _possibleUnknown = RegExp('未知|不认识|unknown', caseSensitive: false);
  static bool unknownCommand(String text) =>
      _possibleUnknown.hasMatch(text) && _unknownCommand.hasMatch(businessText(text));
  static bool repairableRejection(String gameId, String action, String text) =>
      !CedarPlatformActionPolicy.isPlatformAction(action) &&
      (parameterError(text) || (gameId == 'arcade' && action == 'cmd' &&
          RegExp(r'已经拿过了|你已经有了|已经装上了|只赢到\s*\d+\s*winnings')
              .hasMatch(businessText(text))));
  static bool parameterError(String text)=>unknownCommand(text) || _explicitEnumError(text) || RegExp(
    r'^\s*(?:错误[:：]\s*)?(?:这杯目前调不出来|未知(?:指令|命令|配方)|参数无效|缺少必填|unknown (?:command|recipe)|invalid (?:command|recipe|argument))',
    caseSensitive:false,multiLine:true).hasMatch(businessText(text));
  static bool _explicitEnumError(String text)=>RegExp(r'^\s*(?:错误[:：]\s*)?(?:可选值|允许值)(?:为|是)[:：]?\s*[^\n]+',multiLine:true).hasMatch(businessText(text)) || RegExp(
    r'^\s*(?:错误[:：]\s*)?(?:[A-Za-z0-9_\u4e00-\u9fff]{0,24}(?:参数|方式|类型|模式|选项|字段)|(?:参数|字段)(?:\s+[a-z_][a-z0-9_.-]{0,30})?|[a-z_][a-z0-9_-]{0,30})\s*(?:必须(?:是|为)|可选值(?:为|是)|只能(?:是|为)|must be(?: one of)?)\s*[^\n]{1,240}',
    caseSensitive:false,multiLine:true).hasMatch(businessText(text));
  static bool gameRefusal(String text)=>RegExp(r'客人尚未购买，库存与资金都没有变化|^(?:答错了|猜错了|这步棋不合法)',multiLine:true).hasMatch(businessText(text));
  static bool noProgress(String text)=>parameterError(text)||gameRefusal(text)||RegExp(
    r'^\s*(?:还有客人在等酒|没有执行|尚未执行|未执行|动作未执行|局面没有变化|未发生变化)',
    caseSensitive:false,multiLine:true).hasMatch(businessText(text));
}

/// A transport acknowledgement or an empty JSON wrapper is not a snapshot.
/// Actual state fields may contain empty lists (an empty inventory is evidence).
abstract final class CedarStateSnapshotPolicy {
  static const targetKeys = ['room_id', 'slot', 'slot_id', 'save_slot', 'save_id',
    'session_id', 'world_id', 'slotId', 'saveSlot'];
  static const _identityGroups = [
    ['slot', 'slot_id', 'save_slot', 'slotId', 'saveSlot', 'slotid', 'saveslot'],
    ['room_id'], ['save_id'], ['session_id'],
    ['world_id'], ['game', 'game_id'],
  ];
  // Only the interrupted-write path needs positive evidence. New transport
  // fields (turn_hint, prompt variants, polling flags, etc.) are not proof.
  static const _facts = {
    'inventory', 'items', 'bag', 'stock', 'resources', 'balance', 'coins', 'cash', 'funds',
    'money', 'gold', 'score', 'scores', 'points', 'hp', 'health', 'energy', 'level', 'stage',
    'board', 'pieces', 'grid', 'map', 'position', 'location', 'scene', 'current_location',
    'players', 'hand', 'cards', 'deck', 'moves', 'move_history', 'winner', 'game_over',
    'guests', 'customers', 'orders', 'drinks', 'crops', 'plots', 'clues', 'progress',
    '背包', '道具', '库存', '资金', '余额', '金币', '得分', '生命值', '体力', '关卡',
    '棋盘', '棋子', '位置', '场景', '玩家', '手牌', '客人', '线索', '进度',
  };
  static bool _ack(String value) => RegExp(
    r'^(?:ok|success|successful|accepted|ack|done|成功|收到|已收到|已受理|请求已接收)[\s.!。！]*$',
    caseSensitive: false).hasMatch(value.trim());

  // Requests must carry the interrupted target. A reply may omit the echoed
  // identifiers, but every identifier it does echo must agree, including aliases.
  static bool matchesTarget(Map expected, Map actual, {bool reply = false}) {
    for (final group in _identityGroups) {
      Set<String> values(Map source) => {
        for (final key in group)
          if (source.containsKey(key)) source[key]?.toString().trim() ?? '',
      };
      final wanted = values(expected)..remove('');
      final received = values(actual);
      if (wanted.length > 1 || received.length > 1) return false;
      if (wanted.isEmpty || (reply && received.isEmpty)) continue;
      if (!received.contains(wanted.single)) return false;
    }
    return true;
  }

  static final _instruction = RegExp(
    r'^[【\[]?(?:系统提示|提示|操作提示|说明|请|轮到|等待|下一步|'
    r'hint\b|prompt\b|notice\b|please\b|your turn\b|next_actor\b)',
    caseSensitive: false);
  static final _stateText = RegExp(
    r'真实(?:状态|结果)|(?:当前|所在)(?:位置|地点|场景|局面)|你(?:正)?(?:位于|身处)|'
    r'(?:背包|库存|资金|余额|金币|得分|生命值|体力|关卡|棋盘|位置|场景|手牌|客人|线索|进度)\s*[:：=\d]|'
    r'\b(?:inventory|balance|coins|score|health|hp|board|position|location|players|hand)\s*[:=]',
    caseSensitive: false);
  static final _unconfirmed = RegExp(
    r'未知|暂不可用|(?:无法|尚未|没有|未能)(?:获取|确认|读取|判断|返回|取得)|'
    r'(?:读取|请求|查询)失败|\b(?:unknown|unavailable|pending)\b',
    caseSensitive: false);

  static bool _hasStateText(String value) => value.split('\n').any((line) {
    final text = line.trim();
    return _stateText.hasMatch(text) && !_instruction.hasMatch(text) && !_unconfirmed.hasMatch(text) &&
        !CedarActionFeedback.noProgress(text);
  });

  static bool _hasFact(Object? value) {
    if (value is String) {
      final text = value.trim();
      return text.isNotEmpty && !_ack(text) && !_instruction.hasMatch(text) && !_unconfirmed.hasMatch(text);
    }
    return value is num || value is bool || value is List || value is Map;
  }

  static bool accepts(McpToolOutcome outcome, Map<String, Object?> target) {
    if (CedarPlatformActionPolicy.normalizeOutcome(outcome).isError) return false;
    final nodes = <Object?>[];
    for (final payload in [outcome.structuredContent,
        ...outcome.content.where((b) => b.kind == McpContentKind.text).map((b) => b.text)]) {
      final decoded = CedarPayloadEnvelope.unpack(payload);
      if (decoded == null) return false;
      nodes.addAll(decoded);
    }
    var evidence = false;
    for (final value in nodes) {
      if (value is Map) {
        final normalized = {for (final e in value.entries) e.key.toString().toLowerCase(): e.value};
        if (!matchesTarget(target, normalized, reply: true)) return false;
        if (normalized.entries.any((e) => _facts.contains(e.key) && _hasFact(e.value))) {
          evidence = true;
        }
      } else if (value is String && _hasStateText(value)) {
        evidence = true;
      }
    }
    return evidence;
  }
}

class CedarCatalogEntry {
  const CedarCatalogEntry({
    required this.id,
    required this.title,
    required this.description,
  });

  final String id;
  final String title;
  final String description;
}

/// Parses the live Cedar catalog. The catalog remains authoritative; this
/// class only turns its public `id·description·author` rows into presentation
/// metadata and never decides which games exist.
class CedarCatalogParser {
  const CedarCatalogParser._();

  static List<CedarCatalogEntry> parse(String catalog) {
    final entries = <CedarCatalogEntry>[];
    final seen = <String>{};
    final matches = RegExp(
      r'(?:^|[|：:\n]\s*)([A-Za-z][A-Za-z0-9_.:-]{1,79})·([^·|\n]{2,120})·([^|\n]{1,160})',
      multiLine: true,
    ).allMatches(catalog);
    for (final match in matches) {
      final id = match.group(1)?.trim() ?? '';
      final description = match.group(2)?.trim() ?? '';
      if (id.isEmpty || description.isEmpty || !seen.add(id)) continue;
      entries.add(CedarCatalogEntry(
        id: id,
        title: displayTitle(description),
        description: description,
      ));
    }
    return entries;
  }

  static String titleFor(String catalog, String gameId) {
    for (final entry in parse(catalog)) {
      if (entry.id == gameId) return entry.title;
    }
    return '';
  }

  static String displayTitle(String description) {
    final clean = description.trim();
    if (clean.isEmpty) return '';
    final separator = RegExp(r'[，,]').firstMatch(clean);
    final title = separator == null
        ? clean
        : clean.substring(0, separator.start).trim();
    return title.isEmpty ? clean : title;
  }

  /// Public Cedar front-end names can be shorter than the MCP catalog
  /// description. Keep only confirmed display aliases that cannot be derived
  /// by prefix matching; game existence still comes exclusively from catalog.
  static List<String> displayAliases(String gameId) => switch (gameId) {
        'eco' => const <String>['瓶中生态'],
        'white_room' => const <String>['白房间'],
        'fishing' => const <String>['钓鱼'],
        _ => const <String>[],
      };
}

/// Platform actions are declared by Cedar's live `play` tool schema rather
/// than repeated in every game's guide. They still go to Cedar for the final
/// permission decision; notably `rest` is accepted or rejected by the human's
/// server-side `allow_self_reset` switch.
class CedarPlatformActionPolicy {
  const CedarPlatformActionPolicy._();

  static const actions = <String>{'rest', 'announcements', 'vote'};

  /// Keep the original payload; normalize rejection once for every consumer.
  static McpToolOutcome normalizeOutcome(McpToolOutcome outcome, {bool? accepted}) {
    final payloads = [outcome.structuredContent,
      ...outcome.content.where((b) => b.kind == McpContentKind.text).map((b) => b.text)];
    final rejected = accepted == false || outcome.isError || payloads.any((payload) {
      final nodes = CedarPayloadEnvelope.unpack(payload);
      return nodes == null || CedarPayloadEnvelope.rejected(nodes);
    });
    return rejected && !outcome.isError
        ? McpToolOutcome(content: outcome.content, structuredContent: outcome.structuredContent, isError: true)
        : outcome;
  }

  static bool isStateQuery(String action, Map<String,Object?> params) {
    if (!isReadOnlyCall(action, params)) return false;
    if (const {'state','status','observe','look'}.contains(action)) return true;
    return action == 'cmd' && const {'state','status','observe','look'}
        .contains(params['command']?.toString().trim());
  }

  static bool isPlatformAction(String action) => actions.contains(action);

  /// Gameplay bookkeeping only. A first visit can initialize a server save,
  /// so these queries never expand permissions for retries or reconciliation.
  static String? arcadeQueryCommand(
      String gameId, String action, Map<String, Object?> params) {
    if (gameId != 'arcade' || action != 'cmd' ||
        params.keys.any((key) => key != 'command' && key != 'slot')) return null;
    final slot = params['slot'];
    if (params.containsKey('slot') &&
        (slot is! int || slot < 1 || slot > 5)) return null;
    final raw = params['command'];
    if (raw is! String || raw.contains(RegExp(r'[^a-zA-Z \t]'))) return null;
    final command = raw.trim().toLowerCase().replaceAll(RegExp(r'[ \t]+'), ' ');
    return const {'chips', 'prize browse', 'prize mine'}.contains(command)
        ? command : null;
  }

  static bool isGameQuery(
      String gameId, String action, Map<String, Object?> params) =>
      isReadOnlyCall(action, params) ||
      arcadeQueryCommand(gameId, action, params) != null;

  static bool isReadOnly(String action) => isResultSnapshot(action) || const <String>{
        'state',
        'status',
        'observe',
        'rooms',
        'actions',
        'catalog',
        'help',
        'look',
        'inventory',
        'announcements',
      }.contains(action);

  static bool isReadOnlyCall(String action, Map<String, Object?> params) {
    if (params['message']?.toString().trim().isNotEmpty ?? false) return false;
    if (isReadOnly(action)) return true;
    if (action != 'cmd' || params['command'] is! String) return false;
    final command = (params['command'] as String).trim();
    if (command.isEmpty) return false;
    // cmd is a transport envelope, not an action classification. Only known
    // query verbs are read-only; a mixed batch or malformed quoting is a write.
    final pieces = <String>[];
    var start = 0;
    String? quote;
    var escaped = false;
    for (var i=0;i<command.length;i++) {
      final c=command[i];
      if (escaped) { escaped=false; continue; }
      if (c.codeUnitAt(0)==92) { escaped=true; continue; }
      if (quote!=null) { if(c==quote)quote=null; continue; }
      if (c=='"' || c=="'") { quote=c; continue; }
      if(c==';' || c=='\n') { pieces.add(command.substring(start,i).trim());start=i+1; }
    }
    if(quote!=null || escaped)return false;
    pieces.add(command.substring(start).trim());
    return pieces.every((part) {
      final verb=RegExp(r'^([a-z_?]+)(?:\s|$)').firstMatch(part)?.group(1);
      // A bare '?' can be intentional narrative input, not a help query.
      return (verb != null && isResultSnapshot(verb)) || const {'status','state','observe','look','inventory','help',
        'view','viewer','archive','drinks','recipe','guests','ledger','memory','reviews'}.contains(verb);
    });
  }

  static bool isReadOnlyEvent(String action, String inputJson) {
    try {
      final raw=jsonDecode(inputJson);
      if(raw is Map)return isReadOnlyCall(action,Map<String,Object?>.from(raw));
    } catch (_) { /* Unknown payloads stay conservative. */ }
    return isReadOnly(action);
  }

  /// Explicit rejection evidence supports repairing arguments, never replaying
  /// an unknown write. A normal successful MCP envelope is not action success.
  static bool explicitlyRejected(String outcome) {
    final rejection = RegExp(
      r'^\s*(?:错误[:：]\s*)?(?:这杯目前调不出来|没有执行|尚未执行|未执行|参数无效|缺少必填|'
      r'unknown (?:command|recipe)|invalid (?:command|recipe|argument)|not enough (?:cash|funds))',
      caseSensitive:false);
    final text=outcome.trim();
    if(rejection.hasMatch(text))return true;
    // McpToolOutcome.text appends this envelope even when there are no text
    // blocks. Decode that exact transport projection as well as plain JSON;
    // do not search arbitrary NPC prose for a rejection substring.
    const marker='[MCP_STRUCTURED_CONTENT]\n';
    final markerAt=text.lastIndexOf(marker);
    final encoded=markerAt<0 ? text : text.substring(markerAt+marker.length);
    try {
      final raw=jsonDecode(encoded);
      return raw is Map && raw['text'] is String && rejection.hasMatch(raw['text'] as String);
    } catch (_) { return false; }
  }

  /// Reading a completed result is a snapshot, not a new shareable outcome.
  static bool isResultSnapshot(String action) =>
      action == 'get_result' || action.endsWith('_get_result');

  /// Discovery reads normally need one more planning decision in the same
  /// user goal. Passive state/status/observe polls are deliberately excluded:
  /// their next timing and actor come from the service response instead.
  static bool continuesPlanning(String action) => const <String>{
        'list_games',
        'get_guide',
        'rooms',
        'actions',
        'catalog',
        'help',
        'look',
        'inventory',
        'announcements',
      }.contains(action);

  static bool isRemoteExit(String action) => const <String>{
        'leave',
        'resign',
        'quit',
        'exit',
      }.contains(action);
}

/// Cedar save slots are a player-visible protocol shared by the long-running
/// games that advertise it in their live guide. The guide remains the source
/// of truth: room/session games without the five-slot clause are untouched.
class CedarSaveSlotPolicy {
  const CedarSaveSlotPolicy._();

  static bool supportsFiveSlots(String guide) => RegExp(
        r'(?:每游戏\s*5\s*槽|slot\s*=\s*1\s*[-~～至到]\s*5|slot=1-5)',
        caseSensitive: false,
      ).hasMatch(guide);

  static bool isOverwriteConfirmation({
    required String guide,
    required Map<String, Object?> params,
  }) =>
      supportsFiveSlots(guide) && params['confirm'] == true;

  static bool outcomeIndicatesExistingSave(String outcome) {
    final text = outcome.trim().toLowerCase();
    if (text.isEmpty) return false;
    return text.contains('confirm: true') ||
        text.contains('confirm=true') ||
        text.contains('already exists') ||
        text.contains('overwrite') ||
        (text.contains('已有') &&
            RegExp(r'(存档|池塘|世界|花园|旅程|游戏)').hasMatch(text)) ||
        (text.contains('覆盖') &&
            RegExp(r'(无法恢复|原存档|重新调用|确认)').hasMatch(text));
  }

  static bool isNewOrResetAction(String action) => RegExp(
        r'(?:^|[_.:-])(new|create|start|reset|import)$',
        caseSensitive: false,
      ).hasMatch(action.trim());

  static bool blocksAutonomousAction({
    required String guide,
    required String lastOutcome,
    required String action,
    required Map<String, Object?> params,
  }) {
    if (!supportsFiveSlots(guide)) return false;
    if (params['confirm'] == true) return true;
    return outcomeIndicatesExistingSave(lastOutcome) &&
        isNewOrResetAction(action);
  }

  static bool userExplicitlyApprovesOverwrite(String text) {
    final clean = text.trim();
    if (!RegExp(r'(覆盖|重开|重置|清空|删档)').hasMatch(clean)) return false;
    if (RegExp(
      r'(不要|别|不能|不许|不想|不需|不确认|先不|拒绝|为什么|为何|怎么|怎样|什么|是否|是不是|会不会|吗|？)',
    ).hasMatch(clean)) {
      return false;
    }
    return true;
  }

  static String promptGuidance(String guide, String lastOutcome) {
    if (!supportsFiveSlots(guide)) return '';
    final existing = outcomeIndicatesExistingSave(lastOutcome)
        ? '最新结果已经提示该槽有存档：不要再次调用 new/create/start/reset；先按指南观察或继续。'
        : '';
    return '''【Cedar 五槽存档边界】
此游戏明确支持 slot=1..5，缺省为 slot 1；每个 game 的五个槽彼此独立，不同 game 的同号槽也互不覆盖。已有存档默认继续。turn 0/尚未推进的初始存档可能由 Cedar 官方人类前端或服务自动建立，应视为可继续的有效存档，不能据此声称与另一游戏串档。
她确实想开新周目/新世界时，可以自主选择已知空槽并在 params_json 明确传 slot，不必为每次使用空槽询问用户；不知道某槽是否为空时不得猜成空槽。任何已有槽的覆盖、导入覆盖或 confirm:true 都是破坏性操作，后台绝不自主执行，用户回合也必须先得到用户对覆盖的明确同意。$existing''';
  }
}

/// Keeps a Cedar action and a server-side long poll as two different durable
/// operations. CedarDuet may commit `new`/`move` before waiting for the other
/// player; the generic MCP transport times out sooner than that wait window,
/// so carrying `wait=true` on an ordinary action makes a successful write look
/// like a failed one. The immediate outcome is persisted first and its
/// `next_call` is then owned by the background continuation loop.
class CedarActionTransportPolicy {
  const CedarActionTransportPolicy._();

  static Map<String, Object?> immediateResponseParams({
    required String gameId,
    required Map<String, Object?> params,
  }) {
    final normalized = Map<String, Object?>.from(params);
    if (gameId == 'duel' && normalized['wait'] == true) {
      normalized['wait'] = false;
    }
    return normalized;
  }
}

/// Turns a model decision into the smallest executable call by carrying
/// forward only transport identity already returned by Cedar. Business
/// choices such as a move, target or purchase are never invented locally.
class CedarExecutableCallPolicy {
  const CedarExecutableCallPolicy._();

  static const _transportKeys = <String>{
    'room_id',
    'session_id',
    'match_id',
    'revision',
  };

  static Map<String, Object?> hydrateTransportParams({
    required Map<String, Object?> planned,
    required String continuationParamsJson,
    required String lastOutcome,
  }) {
    final result = Map<String, Object?>.from(planned);
    for (final raw in <String>[continuationParamsJson, lastOutcome]) {
      final source = _decodeObject(raw);
      if (source == null) continue;
      final flattened = <String, List<Object?>>{};
      _collectKnownTransportValues(source, flattened);
      for (final key in _transportKeys) {
        final values = flattened[key] ?? const <Object?>[];
        if (_isMissing(result[key]) && values.length == 1) {
          result[key] = values.single;
        }
      }
    }
    return result;
  }

  static bool unresolvedRevisedIdentity(String continuation, String outcome, Map<String, Object?> params,
      {required bool readOnly}) {
    final values = <String, List<Object?>>{};
    _collectKnownTransportValues(_decodeObject(outcome), values);
    final explicit = hydrateTransportParams(planned: const {}, continuationParamsJson: continuation, lastOutcome: '');
    for (final key in const ['room_id', 'session_id', 'match_id']) {
      if (explicit[key] == null && (values[key]?.length ?? 0) > 1 &&
          (!readOnly || !_isMissing(params[key]))) return true;
    }
    return false;
  }

  /// Reads only explicit action-scoped `required` declarations. Ambiguous
  /// prose is ignored so the APK cannot become a second, stricter game server.
  static Set<String> missingExplicitRequiredFields({
    required String action,
    required Map<String, Object?> params,
    required String guide,
    required String playProtocol,
  }) {
    final required = <String>{};
    for (final source in <String>[playProtocol, guide]) {
      final decoded = _decodeObject(source);
      if (decoded != null) {
        _collectActionRequired(decoded, action, required, actionScoped: false);
      }
      required.addAll(_requiredFromExplicitText(source, action));
    }
    return required.where((key) => _isMissing(params[key])).toSet();
  }

  /// Returns a transport identity only when Cedar exposed exactly one value.
  /// This is safe for deterministic read hydration (for example rooms ->
  /// state), but deliberately refuses to choose between multiple rooms.
  static String uniqueTransportValue({
    required String key,
    required Object? structuredContent,
    required String text,
  }) {
    final values = <String>{};
    void collect(Object? node) {
      if (node is Map) {
        for (final entry in node.entries) {
          if (entry.key.toString() == key) {
            final value = entry.value?.toString().trim() ?? '';
            if (value.isNotEmpty) values.add(value);
          }
          collect(entry.value);
        }
      } else if (node is List) {
        for (final item in node) {
          collect(item);
        }
      }
    }

    collect(structuredContent);
    collect(_decodeObject(text));
    if (values.isEmpty) {
      final escaped = RegExp.escape(key);
      final pattern = RegExp(
        '["\']$escaped["\']\\s*:\\s*["\']([^"\']{1,160})["\']',
      );
      for (final match in pattern.allMatches(text)) {
        final value = match.group(1)?.trim() ?? '';
        if (value.isNotEmpty) values.add(value);
      }
    }
    return values.length == 1 ? values.single : '';
  }

  static Map<String, Object?>? _decodeObject(String raw) {
    const marker = '[MCP_STRUCTURED_CONTENT]\n';
    final boundary = raw.lastIndexOf(marker);
    final clean = (boundary < 0 ? raw : raw.substring(boundary + marker.length)).trim();
    if (clean.isEmpty) return null;
    try {
      final decoded = jsonDecode(clean);
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
    } catch (_) {
      final start = clean.indexOf('{');
      final end = clean.lastIndexOf('}');
      if (start >= 0 && end > start) {
        try {
          final decoded = jsonDecode(clean.substring(start, end + 1));
          if (decoded is Map) {
            return decoded.map((key, value) => MapEntry(key.toString(), value));
          }
        } catch (_) {}
      }
    }
    return null;
  }

  static void _collectKnownTransportValues(
    Object? node,
    Map<String, List<Object?>> output,
  ) {
    if (node is Map) {
      for (final entry in node.entries) {
        final key = entry.key.toString();
        if (_transportKeys.contains(key) && !_isMissing(entry.value)) {
          final values = output.putIfAbsent(key, () => <Object?>[]);
          final fingerprint = entry.value.toString();
          if (!values.any((value) => value.toString() == fingerprint)) {
            values.add(entry.value);
          }
        }
        _collectKnownTransportValues(entry.value, output);
      }
    } else if (node is List) {
      for (final item in node) {
        _collectKnownTransportValues(item, output);
      }
    } else if (node is String && node.trim().startsWith('{')) {
      final decoded = _decodeObject(node);
      if (decoded != null) _collectKnownTransportValues(decoded, output);
    }
  }

  static void _collectActionRequired(
    Object? node,
    String action,
    Set<String> output, {
    required bool actionScoped,
  }) {
    if (node is List) {
      for (final item in node) {
        _collectActionRequired(item, action, output, actionScoped: actionScoped);
      }
      return;
    }
    if (node is! Map) return;
    final map = node.map((key, value) => MapEntry(key.toString(), value));
    var scoped = actionScoped || map['action']?.toString() == action;
    final properties = map['properties'];
    if (properties is Map) {
      final actionSchema = properties['action'];
      if (actionSchema is Map) {
        final constant = actionSchema['const']?.toString();
        final values = actionSchema['enum'];
        if (constant == action ||
            (values is List && values.map((e) => e.toString()).contains(action))) {
          scoped = true;
        }
      }
      if (scoped && properties['params'] is Map) {
        final required = (properties['params'] as Map)['required'];
        if (required is List) {
          output.addAll(required.map((item) => item.toString()));
        }
      }
    }
    if (map[action] case final actionNode?) {
      _collectActionRequired(actionNode, action, output, actionScoped: true);
    }
    for (final entry in map.entries) {
      if (entry.key != action) {
        _collectActionRequired(entry.value, action, output, actionScoped: scoped);
      }
    }
  }

  static Set<String> _requiredFromExplicitText(String source, String action) {
    if (source.trim().isEmpty) return const <String>{};
    final escaped = RegExp.escape(action);
    final result = <String>{};
    final patterns = <RegExp>[
      RegExp(
        '$escaped[^\\n]{0,240}(?:required|必填)[：: ]+([A-Za-z0-9_,./\\s-]{1,160})',
        caseSensitive: false,
      ),
      RegExp(
        '$escaped[^\\n]{0,120}params[^\\n]{0,80}(?:required|必填)[：: ]*([A-Za-z0-9_,./\\s-]{1,160})',
        caseSensitive: false,
      ),
    ];
    for (final pattern in patterns) {
      for (final match in pattern.allMatches(source)) {
        result.addAll(RegExp(r'[A-Za-z_][A-Za-z0-9_]{1,63}')
            .allMatches(match.group(1) ?? '')
            .map((item) => item.group(0)!)
            .where((item) => !const <String>{'and', 'or', 'true', 'false'}
                .contains(item.toLowerCase())));
      }
    }
    for (final line in source.split('\n')) {
      if (!RegExp(
        // A guide may qualify an action as `game.action` (for example
        // `duel.new`). The dot is a valid left boundary for the action name;
        // letters, digits and protocol punctuation are not.
        '(^|[^A-Za-z0-9_:-])$escaped([^A-Za-z0-9_.:-]|\$)',
        caseSensitive: false,
      ).hasMatch(line)) {
        continue;
      }
      result.addAll(
        RegExp(
          r'([A-Za-z_][A-Za-z0-9_]{1,63})\s*(?:为|是)?\s*(?:必填|required)',
          caseSensitive: false,
        )
            .allMatches(line)
            .map((item) => item.group(1)!)
            .where((item) => !const <String>{
                  'action',
                  'params',
                  'required',
                }.contains(item.toLowerCase())),
      );
    }
    return result;
  }

  static bool _isMissing(Object? value) =>
      value == null ||
      (value is String && value.trim().isEmpty) ||
      (value is Map && value.isEmpty) ||
      (value is List && value.isEmpty);
}

/// Merely displaying the APK chat page is not active foreground work. A real
/// chat lease preempts Cedar atomically; page visibility alone must not strand
/// a committed room turn forever.
class CedarContinuationPriorityPolicy {
  const CedarContinuationPriorityPolicy._();

  static bool shouldDefer({required bool chatTurnLeaseHeld}) =>
      chatTurnLeaseHeld;
}

/// Minimal player-operation signatures for a known upstream guide omission.
///
/// These fields describe how to submit an action; they contain no strategy,
/// source material, hidden state, room identity or puzzle answer. The live MCP
/// schema and game guide remain authoritative whenever they provide the same
/// contract.
class CedarPlayerProtocolContract {
  const CedarPlayerProtocolContract._();

  static String actionSignaturesFor(String gameId) => switch (gameId.trim()) {
        'duel' => '''【玩家动作参数签名补充 · 不是攻略】
duel.new 的 params：game_type 必填，值必须来自刚才 duel.catalog 的精确 game_type；mode 可填 human_first 或 ai_first；stake 可填非负整数。仅当 catalog 允许多人/NPC 时，才可按 catalog 填 target_player_count 与 fill_with_npcs。身份、绑定人类与 player_id 由 Cedar 凭据确定，不得自行填写或换人。''',
        _ => '',
      };
}

class CedarGameAdvicePolicy {
  const CedarGameAdvicePolicy._();

  static const maxNotes = 3;
  static const maxNoteChars = 500;
  static const lifetime = Duration(hours: 24);

  static bool fresh(int? written, int now) => written != null && written > 0 &&
      written <= now && now - written < lifetime.inMilliseconds;

  // A current game alone is not evidence that an ordinary chat message
  // concerns it. Also filter the legacy three-item cache on deserialization.
  static final _other = RegExp(
    r'鱼缸岛|鱼缸小镇|鲸鱼岛|岛服|上岛|鲸遇|鲸币|镇公所|饭票|上牌|车牌|买车|购车|车行|下班|上班|'
    r'午休|吃饭|睡觉|晚安|改代码|跑代码|修改代码|工作模式|QQ群|群聊|GPT',
    caseSensitive: false,
  );
  static final _play = RegExp(
    r'游戏|规则|指南|这一局|这局|回合|玩法|攻略|棋|棋盘|下一手|落子|走中间|守中间|'
    r'选项|机台|兑换|筹码|点数|发牌|停牌|要牌|下注|转盘|轮盘|扭蛋|街机|'
    r'线索|关卡|谜题|存档|升级|技能|道具|装备|副本|血量|客人|酒馆|鱼饵|钓鱼|'
    r'种子|浇水|施肥|收获|花园|(?:守|走|下|放|落|选|点)(?:在|到)?(?:中间|这里|那边|左上|左下|右上|右下|第[一二三四五六七八九十0-9]+[格项个])',
  );
  static final _advice = RegExp(
    r'建议|主意|策略|思路|试试|不如|可以|记得|别忘了|先|然后|(?:下|落|走|放|选|用|买|卖|种).{0,12}(?:这里|那边|中间|左|右|上|下|这个|那个|张|格|列|行)',
  );

  /// Keep only the piece explicitly tied to this game in mixed messages.
  /// Never use an island instruction as a switch, correction or a hint.
  static String scoped(String text, {String gameId = '', String title = ''}) {
    // Older island follow-ups could omit the island name entirely. Keep
    // building mechanics available to games which actually use them.
    bool foreign(String part) => _other.hasMatch(part) || (gameId == 'arcade' &&
        RegExp(r'建筑|限高|楼层|楼高|盖楼|层高|地块|买地|民宿').hasMatch(part));
    final clean = text.trim();
    if (!foreign(clean)) return clean;
    return clean.split(RegExp(r'[，,。！？!?；;\n]'))
        .where((part) => !foreign(part) &&
            (title.isNotEmpty && part.contains(title) ||
             gameId.isNotEmpty && part.toLowerCase().contains(gameId.toLowerCase())))
        .join('，').trim();
  }

  static bool isLikelyAdvice(String text, {bool named = false}) {
    final clean = text.trim();
    if (clean.isEmpty || _other.hasMatch(clean)) return false;
    return _advice.hasMatch(clean) && (named || _play.hasMatch(clean));
  }

  static String bounded(String text) {
    final clean = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return clean.length <= maxNoteChars
        ? clean
        : '${clean.substring(0, maxNoteChars)}…';
  }

  // A successful lookup can settle a request to *look*. It never settles
  // a purchase, a standing preference, or an unrelated next move.
  static bool fulfilled(String note, String gameId, String action, Map<String,Object?> params) {
    if (!RegExp(r'看|查|瞅|逛|浏览|确认').hasMatch(note) ||
        RegExp(r'每次|总是|一直|以后都|每局|不要|别再|然后|再去|之后|顺便').hasMatch(note)) return false;
    final cmd = CedarPlatformActionPolicy.arcadeQueryCommand(gameId, action, params);
    if (cmd != null) {
      if (RegExp(r'已有|拥有|持有|领过|换过|我的奖品').hasMatch(note)) return cmd == 'prize mine';
      if (RegExp(r'余额|筹码|额度|winnings|chips').hasMatch(note)) return cmd == 'chips';
      if (RegExp(r'兑换|兑奖|奖品|奖柜').hasMatch(note)) return cmd == 'prize browse';
    }
    return RegExp(r'规则|帮助|指南').hasMatch(note) &&
        (action == 'help' || (action == 'cmd' && params['command'] == 'help')) &&
        CedarPlatformActionPolicy.isGameQuery(gameId, action, params);
  }
}


/// MCP transport success can still contain an explicit business failure.
class CedarGameResultPolicy {
  static bool succeeded(String text) {
    var raw=text.trim();
    const marker='[MCP_STRUCTURED_CONTENT]';
    if(raw.contains(marker))raw=raw.substring(raw.lastIndexOf(marker)+marker.length).trim();
    if(raw.isEmpty)return false;
    if(!raw.startsWith('{')&&!raw.startsWith('['))return true;
    try {
      final nodes=CedarPayloadEnvelope.unpack(jsonDecode(raw));
      return nodes != null && !CedarPayloadEnvelope.rejected(nodes);
    } catch(_){return false;}
  }
}
