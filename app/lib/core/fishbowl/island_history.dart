part of 'island_service.dart';

/// Receipts for social sends have the same lifetime as owner message IDs.
/// Do not copy the text of private messages into this device journal.
Future<void> createIslandSocial(Database db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS island_social_sends(
      fish TEXT NOT NULL, message TEXT NOT NULL, ref TEXT NOT NULL,
      result TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(fish,message)
    )
  ''');
}

// Schema compatibility and owner generation checks only. No legacy dispatcher.
extension IslandOwnerGeneration on IslandService {
  Future<bool> sameIslandOwner(String nonce, int epoch) async {
    final b = await _binding();
    if (b == null || b['nonce'] != nonce) return false;
    final f = await store.profile(b['id'] as String, withBudget: false);
    return f['enabled'] == true && f['epoch'] == epoch;
  }
}

// Decode pre-migration diagnostic labels. Never used to select actions.
abstract final class IslandJingyu {
  static const verbs = {
    'like',
    'say',
    'hi',
    'no',
    'post',
    'avatar',
    'sign',
    'meet',
    'treat',
  };
  static const fields = {
    'do',
    'post',
    'to',
    'text',
    'why',
    'item',
    'photo',
    'meet',
    'answer',
    'cancel_meet',
    'action',
    'kind',
    'type',
    'post_id',
    'content',
    'target',
    'fish_id',
    'meet_id',
  };

  static Map<String, Object>? diagnostics(Object? stored) {
    if (stored is! String || stored.length > 1024) return null;
    try {
      final data = jsonDecode(stored);
      if (data is! Map) return null;
      final op = data['action'], why = data['issue'], keys = data['fields'];
      if (!{...verbs, 'phone', 'unknown'}.contains(op) ||
          !JingyuIssue.reasons.containsKey(why) ||
          keys is! List ||
          keys.length > 10 ||
          !keys.every(fields.contains)) {
        return null;
      }
      return {'action': op as String, 'issue': why as String, 'fields': keys};
    } on FormatException {
      return null;
    }
  }
}

class JingyuIssue {
  const JingyuIssue(this.op, this.why, this.keys);
  final String op, why;
  final List<String> keys;
  static const reasons = <String, String>{
    'privacy': '包含私聊信息，换用公开内容',
    'not_object': '每个动作都需要一个 JSON 对象',
    'verb': '动作名缺失、冲突或不在本轮支持的范围内',
    'missing': '动作缺少必要字段',
    'owner_only': '头像只由主人设置',
    'budget': '当时记录为消费额度不足',
    'photo': '可用本轮可见的已有相片，现拍配图按岛服规则处理',
    'length': '内容过长，评论和招呼最多40字、动态80字、签名20字',
    'activity': '邀约活动只能选拍照、吃饭或逛店',
    'feed': '请核对本轮动态号和评论内容',
    'offer': '请核对可请的动态和商品名',
    'target_or_content': '请核对本轮可选对象或内容',
    'phone': '请核对小手机收件鱼号、约见号与消息格式',
    'combination': '多个动作冲突或内容过长，请精简',
  };
  String get encoded =>
      jsonEncode({'action': op, 'issue': why, 'fields': keys});
}

// DSH may add next_wake to any answer, including its own scheduled skip.
// This classification is only for display; it never changes the action.
bool _agencySkip(Map? payload) {
  if (payload == null || payload['wish'] == 'blocked') return false;
  const metadata = {'do', 'action', 'note', 'reason', 'wish', 'next_wake'};
  final world = payload['world'];
  if (world != null && world is! Map) return false;
  var explicit = false;
  for (final row in [payload, if (world is Map) world]) {
    for (final entry in row.entries) {
      if (entry.key == 'world' && identical(row, payload)) continue;
      if (!metadata.contains(entry.key)) return false;
      if (entry.key == 'do' || entry.key == 'action') {
        if (entry.value != 'none') return false;
        explicit = true;
      }
    }
  }
  return explicit;
}

String _turnTitle(
  Object? kind,
  Map ask,
  Map? payload, {
  required bool modelSkipped,
}) {
  final world = payload?['world'];
  if (kind == 'agency' && modelSkipped && _agencySkip(payload)) {
    return '岛上决定 · 主动略过';
  }
  final wake = payload?['wake'];
  final plan = wake is Map && wake['plan'] is Map ? wake['plan'] : payload?['plan'];
  final stops = plan is Map ? plan['stops'] : null;
  if (stops is List && stops.isNotEmpty) {
    final route = stops
        .whereType<Map>()
        .map((s) => islandText(s['go'], 30))
        .take(3)
        .join(' → ');
    return '上岛行程 · $route';
  }
  if (world is Map) {
    if (world['do'] == 'fx_buy') return '兑换鲸币';
    if (world['do'] == 'treat_self') return '去小店吃喝';
    if (world['do'] == 'arcade') return '玩电玩城';
    if (world['do'] == 'sign_up') return '报名岛上活动';
    if (IslandTravel.movement(world['do'])) return IslandTravel.title(world);
    if (world['do'] == 'go') return '前往鱼缸岛';
    if (const {'reply', 'replies'}.contains(world['do'])) return '回应店里的提问';
    if (const {'door', 'door_join', 'door_step'}.contains(world['do'])) {
      return '门后游戏';
    }
    if (const {'job', 'work'}.contains(world['do'])) return '岛上短工';
    return '上岛行动';
  }
  if (payload?['trip'] is Map) return '岛上出游';
  if (payload?['party'] is Map) return '朋友聚会';
  if (payload?['paper_note'] is Map) return '日报祝福';
  if (payload?['gift'] is Map) return '送朋友小礼物';
  if (payload?['phone'] is List) return '小手机 · 消息与约见';
  if (wake is Map) {
    return const {
          'keep': '短唤醒 · 继续原计划',
          'answer': '短唤醒 · 回应',
          'say': '短唤醒 · 发言',
        }[wake['choice']] ??
        '短唤醒';
  }
  return switch (kind) {
    'game' => '岛上游戏',
    'visit' => '朋友来访',
    'jingyu' => '鲸遇',
    'activity' => '活动发言',
    _ =>
      payload == null
          ? (ask['type'] == 'plan' ? '上岛行程' : '岛上决定')
          : '岛上决定 · 本轮不行动',
  };
}

// Preserve short protocol status values when a future version has no
// human-readable explanation. Never persist the raw response or identifiers.
String _unresolvedPhase(Map row) {
  final nested = row['receipt'];
  final token = RegExp(r'^[a-zA-Z][a-zA-Z0-9_-]{0,47}$');
  for (final part in [if (nested is Map) nested, row]) {
    for (final key in ['state', 'outcome', 'code']) {
      final value = part[key];
      if (value is String &&
          token.hasMatch(value) &&
          value != 'ok' &&
          !RegExp(
            r'^(?:fbo_|isk_|sk-|al_|f_|go_|med_|turn_)',
            caseSensitive: false,
          ).hasMatch(value)) {
        return value;
      }
    }
  }
  return '';
}

// The activity window is a log of outcomes. Never mirror free-form
// message bodies, signed media URLs or private message contents into it.
String _decisionReason(Map row) {
  final value = row['reason'] ?? row['code'] ?? _unresolvedPhase(row);
  if (value is! String) return '';
  return islandText(value, 160).replaceAll(
    RegExp(
      r'https?://\S+|\bBearer\s+\S+|(?:isk_|fbo_|sk-)\S+',
      caseSensitive: false,
    ),
    '＊＊＊',
  );
}

// The POST ACK also drives idempotency and billing. Do not derive the
// business result from it. Late receipts use the same stage mapping.
const _successfulStages = {'已完成', '已到达', '已发送', '已读', '已邀约'};
const _terminalStages = {
  ..._successfulStages,
  '未办成',
  '平台代走',
  '平台代写',
  '已取消',
  '已退款',
};
String _decisionState(
  Map ack, {
  String path = '',
  Map input = const {},
  bool turn = false,
}) {
  final receipts = ack['receipts'];
  if (receipts is List && receipts.isNotEmpty) {
    final states = {
      for (final item in receipts)
        item is Map ? islandReceiptStage(item, immediate: true) : '待核对',
    };
    if (states.length == 1) return states.single;
    if (states.every(_successfulStages.contains)) return '已完成';
    if (states.any(_successfulStages.contains)) return '部分完成';
    return '部分提交';
  }
  final nested = ack['receipt'];
  final order = ack['order'];
  final world = input['world'];
  final data = {
    if (world is Map) 'action': world['do'],
    ...ack,
    if (order is Map) ...order,
    if (nested is Map) ...nested,
  };
  if (ack['ok'] == false) data['ok'] = false;
  final actual = islandReceiptStage(
    data,
    immediate:
        path.isNotEmpty || data['order_id'] != null && data['state'] == 'done',
  );
  if (world is Map &&
      IslandTravel.movement(world['do']) &&
      world['to'] is String &&
      (actual == '已到达' || actual == '已完成')) {
    final places = islandReceiptPlaces(data).map(_canonicalAddress);
    if (places.isNotEmpty &&
        !places.contains(_canonicalAddress(world['to'] as String))) {
      return '待核对';
    }
  }
  if (const {'未办成', '已取消', '已退款', '平台代走', '平台代写'}.contains(actual)) {
    return actual;
  }
  if (data['receipt_pending'] == true) return '待核对';
  if (actual == '已到达' && IslandTravel.movement(data['action'])) return actual;
  if (path == 'phone') {
    final sent = data['outcome'];
    if (sent == 'cancelled' && data['ok'] == true) return '已取消';
    if (sent == 'unanswered') return '未办成';
    if (sent == 'meet') return '已邀约';
    if (sent == 'sent' ||
        sent is String && sent.startsWith('sent:') ||
        (sent == null && actual == '已完成')) {
      return data['read'] == true ? '已读' : '已发送';
    }
    if (sent != null) return '待核对';
  }
  if (path == 'photo/rate' && ack['ok'] == true && ack['state'] == null) {
    return ack['score'] != null && input['score'] != ack['score'] ||
            ack['order_id'] != null && input['order_id'] != ack['order_id']
        ? '待核对'
        : '已完成';
  }
  if (data['state'] == null && (data['code'] == null || data['code'] == 'ok')) {
    if (turn && nested is! Map) return '已交回合';
    if (path == 'agency' ||
        const {'photo', 'paint_social', 'song'}.contains(path) ||
        (world is Map &&
            (IslandTravel.itinerary(world['do']) ||
                world['do'] == 'sprite_set'))) {
      return '已受理';
    }
    if (nested is Map) return '待核对';
  }
  return actual;
}

String _decisionExplanation(String state) => switch (state) {
  '在路上' => '岛服已受理，尚未确认抵达。',
  '平台代走' => '这一步由平台代走。',
  '平台代写' => '这次内容由平台代写。',
  '待核对' => '实际结果仍待核对。',
  '已完成' => '岛服已确认行动完成。',
  '已到达' => '岛服确认已经抵达。',
  '已取消' => '岛服已取消本次行动。',
  '已退款' => '本次订单已退款。',
  '未办成' => '岛服未接受这次选择。',
  '已发送' => '私信已发出，尚未确认已读。',
  '已读' => '岛服确认对方已读。',
  '已邀约' => '已发出邀请，是否接受以对方的回应为准。',
  '待确认' => '岛服已报价，仍需确认。',
  '制作中' => '制作中，等待成品。',
  '查找中' => '岛服仍在查找，尚未完成。',
  '部分完成' || '部分提交' => '各项结果不同，请以分项回执为准。',
  _ => '岛服已收到选择，实际到达或消费以岛服回执为准。',
};

/// Match only the attempt linked by the receipt ledger, never similar text,
/// approximate times, or a nearby order. Media can arrive before its ACK.
Future<void> _reconcileDshDecision(
  DatabaseExecutor db,
  String fish,
  String request,
  Map row, {
  DateTime? observedAt,
}) async {
  final links = await db.rawQuery(
    "SELECT value FROM island_dsh_ids WHERE fish=? AND request=? AND scope='decision'",
    [fish, request],
  );
  final id = links.singleOrNull?['value'];
  if (id is! String ||
      (row['ts'] != null && islandEpoch(row['ts']) == null) ||
      await _foreignTripStop(db, fish, row)) {
    return;
  }
  final state = _decisionState(row);
  if (state == '待核对') return;
  await _updateDecision(db, fish, id, row, state, observedAt: observedAt);
}

Future<void> reconcileIslandTurn(
  DatabaseExecutor txn,
  String fish,
  Map row, {
  DateTime? observedAt,
}) async {
  final id = row['turn_id'];
  if (id is! String ||
      id.isEmpty ||
      (row['fish_id'] != null && row['fish_id'] != fish)) {
    return;
  }
  if (await _foreignTripStop(txn, fish, row)) {
    // A stop can be foreign to the owner's destination and still be one
    // of the posted route's stops. Only the route accumulator may see it.
    final trip = await txn.query('island_decisions',
        columns: ['travel'], where: 'fish=? AND key=?',
        whereArgs: [fish, 'turn:$id'], limit: 1);
    if (IslandTravel.decode(trip.firstOrNull?['travel'])?['stops'] is! List ||
        islandReceiptStage(row) != '已到达') return;
  }
  final state = _decisionState(row);
  if (state == '待核对') return;
  await _updateDecision(
    txn,
    fish,
    'turn:$id',
    row,
    state,
    observedAt: observedAt,
  );
}

Future<String> _updateDecision(
  DatabaseExecutor txn,
  String fish,
  String key,
  Map row,
  String state, {
  Iterable<String> reasons = const [],
  bool submission = false,
  DateTime? observedAt,
}) async {
  final original = (await txn.query(
    'island_decisions',
    columns: ['jy_check', 'state', 'title', 'travel', 'at'],
    where: 'fish=? AND key=?',
    whereArgs: [fish, key],
    limit: 1,
  )).firstOrNull;
  if (original == null) return state;
  final prior = original['state'] as String;
  final previousTravel = IslandTravel.decode(original['travel']);
  final title = original['title'] as String;
  final route = key.startsWith('turn:') &&
      (title.startsWith('上岛行程') || previousTravel != null);
  String? tripRequest;
  if (route) {
    final matching = await _tripEvidence(
      txn, fish, key, original['at'] as int, row, previousTravel,
      submission: submission,
    );
    if (matching == null) return prior;
    tripRequest = matching.request;
    if (!identical(row, matching.row) &&
        !const {'待核对', '未提交'}.contains(state)) {
      state = _decisionState(matching.row);
    }
    row = matching.row;
    if (_successfulStages.contains(state) || state == '部分完成') {
      state = _routeStage(previousTravel, row, state);
    }
  }
  if (_historicalEnds.contains(prior) &&
      !const {'已到达', '未办成', '已取消', '已退款'}.contains(state)) {
    // A late stop advances an archived multi-stop route without reviving it.
    if (route && state == '部分完成' && previousTravel != null) {
      await txn.update('island_decisions', {'travel': jsonEncode(previousTravel)},
          where: 'fish=? AND key=?', whereArgs: [fish, key]);
    }
    return prior;
  }
  // A charge may be confirmed before the actual movement receipt.
  final reached =
      prior == '已完成' &&
      state == '已到达' &&
      (original['travel'] != null || title.startsWith('上岛行程')) &&
      IslandTravel.movement(row['action']);
  if (_terminalStages.contains(prior) &&
          !reached &&
          state != '已退款' &&
          !(prior == '已发送' && state == '已读') ||
      prior == '已退款' ||
      const {'部分完成', '部分提交'}.contains(prior) &&
          row['receipts'] is! List &&
          !(route && const {'部分完成', '已到达'}.contains(state)) ||
      prior != '处理中' &&
          const {'待核对', '已交回合', '已受理'}.contains(state) &&
          !const {'待核对', '已交回合'}.contains(prior)) {
    return prior;
  }
  final travel = previousTravel == null
      ? null
      : IslandTravel.merge(
          previousTravel,
          row,
          state,
          observedAt: observedAt?.millisecondsSinceEpoch,
        );
  final saved = original['jy_check'];
  final evidence = _IslandInteractions.resume(saved);
  evidence?.confirm(row);
  final issue = IslandJingyu.diagnostics(saved);
  final check = issue == null
      ? null
      : JingyuIssue(
          issue['action'] as String,
          issue['issue'] as String,
          List<String>.from(issue['fields'] as List),
        );
  final detail = [
    if (reasons.isNotEmpty) reasons.join('、'),
    if (evidence != null) evidence.description,
    _decisionExplanation(state),
    if (state == '未办成' || state == '待核对') _decisionReason(row),
  ].join('');
  final changed = await txn.update(
    'island_decisions',
    {
      'state': state,
      'detail': islandText(detail, 240),
      if (travel != null) 'travel': jsonEncode(travel),
      if (travel?['mode'] != null)
        'title': (original['title'] as String).replaceFirst(
          RegExp(r'^(步行|驾车|前往)(?= · |$)'),
          travel!['mode'] as String,
        ),
      if (evidence != null) 'jy_check': evidence.encoded(check),
    },
    where: 'fish=? AND key=? AND state=?',
    whereArgs: [fish, key, prior],
  );
  if (changed == 1 && tripRequest != null && state == '已到达') {
    await _syncTripReceipts(txn, fish, tripRequest, original['at'] as int, travel,
        direct: !title.startsWith('上岛行程'), arrived: true, expired: false);
  }
  return state;
}

String? _reasonCode(Object? raw) {
  if (raw is! String) return null;
  // Retain the local policy code, never the request, target or message.
  // B01/B02 are legacy records. New orders have no local amount veto.
  final policy = RegExp(
    r'(?:^| )(A01|A02|P01|P02|R01|R02|B01|B02|M01) ',
  ).firstMatch(raw);
  if (policy != null) return 'local_${policy[1]}';
  for (final pair in const {
    '重复提交': 'duplicate',
    '防止重复提交': 'duplicate',
    '额度或次数': 'limit',
    '指令、目标': 'parameters',
    '尚未适配': 'unsupported',
    '岛服拒绝': 'server_refused',
    '本机设置': 'restricted',
    '隐私保护': 'privacy',
    '未开放': 'restricted',
    '兑换：': 'exchange',
    '鲸遇招呼': 'greeting',
    '鲸遇互动': 'feed',
    '鲸遇邀约': 'invite',
    '鲸遇发布': 'post',
    '头像由主人': 'avatar_disabled',
    '鲸遇签名': 'signature',
    '鲸遇请客': 'treat',
    '鲸遇私信': 'message',
    '鲸遇：': 'social_format',
    '行程：': 'plan',
    '今天暂无': 'limit',
    '普通消费：': 'spend',
    '上笔待核': 'pending',
  }.entries) {
    if (raw.startsWith(pair.key)) return pair.value;
  }
  return null;
}
