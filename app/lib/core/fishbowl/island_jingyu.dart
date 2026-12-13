import 'dart:convert';

import 'island_turn_policy.dart';

/// Interpret unambiguous variations before applying the same island policy.
/// We never pass raw actions, raw text or an unrecognised verb to the server.
abstract final class IslandJingyu {
  static const verbs = IslandTurnPolicy.jingyuVerbs;
  static const _aliases = {
    'comment': 'say',
    'greet': 'hi',
    'signature': 'sign',
    '点赞': 'like',
    '评论': 'say',
    '打招呼': 'hi',
    '发动态': 'post',
    '不想认识': 'no',
    '改签名': 'sign',
    '约见': 'meet',
    '换头像': 'avatar',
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
  static const _required = {
    'like': ['post'],
    'say': ['post', 'text'],
    'hi': ['to', 'text'],
    'no': ['to'],
    'post': ['text'],
    'avatar': ['photo'],
    'sign': ['text'],
    'meet': ['to', 'why'],
    'treat': ['post', 'item'],
  };
  static String? _verb(Object? value) {
    if (value is! String) return null;
    final key = value.trim().toLowerCase();
    return verbs.contains(key) ? key : _aliases[key];
  }

  static Object? _action(Object? raw) {
    if (raw is! Map) return raw;
    Map<String, Object?> invalid() => {
      for (final field in raw.keys.whereType<String>().where(fields.contains))
        field: null,
    };
    final keys = ['do', 'action', 'kind', 'type'].where(raw.containsKey);
    final tags = keys.map((k) => _verb(raw[k])).toSet();
    if (tags.length != 1 || tags.single == null) {
      // Preserve an unambiguous verb only until the turn policy checks
      // the island's live social offers. Never send this map verbatim.
      if (keys.length == 1 &&
          keys.single == 'do' &&
          raw['do'] is String &&
          RegExp(r'^[a-z][a-z0-9_]{1,47}$').hasMatch(raw['do'] as String)) {
        return raw;
      }
      return invalid();
    }
    final op = tags.single!;
    // A renamed field must never authorize an extra payment.
    if (op == 'treat' && (keys.length != 1 || raw['do'] != op))
      return invalid();
    final cmd = Map<String, dynamic>.from(raw);
    for (final k in keys) {
      cmd.remove(k);
    }
    cmd['do'] = op;
    if (op == 'treat') return cmd;
    for (final entry in const {
      'post_id': 'post',
      'content': 'text',
      'target': 'to',
      'fish_id': 'to',
    }.entries) {
      if (!cmd.containsKey(entry.key) || !_required[op]!.contains(entry.value))
        continue;
      final alias = cmd.remove(entry.key);
      if (cmd.containsKey(entry.value) && cmd[entry.value] != alias)
        return invalid();
      cmd[entry.value] = alias;
    }
    return cmd;
  }

  static Map<String, dynamic> normalize(Map<String, dynamic> input) {
    final wrapped = input['answer'];
    final source =
        input.length == 1 &&
            wrapped is Map &&
            (wrapped.containsKey('jy') ||
                wrapped.containsKey('phone') ||
                wrapped.containsKey('note'))
        ? Map<String, dynamic>.from(wrapped)
        : input;
    Object? raw = source['jy'];
    if (raw == null &&
        source.containsKey('do') &&
        source.keys.every(fields.contains)) {
      raw = source;
    }
    // A literal empty answer is an allowed choice. A malformed action is
    // kept as a failed candidate, so it cannot silently count as an opt-out.
    final list = raw is List ? raw : [if (raw != null) raw];
    if (list.isEmpty &&
        source['phone'] == null &&
        source.keys.any((k) => !const {'jy', 'phone', 'note'}.contains(k))) {
      if (source['action'] == 'none' &&
          source.keys.every(
            (k) => const {'action', 'note', 'jy', 'phone'}.contains(k),
          ))
        return {if (source['note'] != null) 'note': source['note']};
      return {
        'jy': [
          const {'do': 'unknown'},
        ],
      };
    }
    return {
      if (source['note'] != null) 'note': source['note'],
      if (list.isNotEmpty) 'jy': list.take(3).map(_action).toList(),
      if (source['phone'] != null)
        'phone': source['phone'] is Map || source['phone'] is List
            ? source['phone']
            : [source['phone']],
    };
  }

  static JingyuIssue diagnose(
    Map turn,
    Map draft, {
    required bool canSpend,
    required bool echoed,
  }) {
    final list = draft['jy'];
    if (echoed) return const JingyuIssue('unknown', 'privacy', []);
    if (list is List) {
      for (final cmd in list) {
        if (cmd is! Map) return const JingyuIssue('unknown', 'not_object', []);
        final op = _verb(cmd['do']);
        final keys = cmd.keys
            .whereType<String>()
            .where(fields.contains)
            .take(10)
            .toList();
        final single = IslandTurnPolicy.bounded(turn, {
          'jy': [cmd],
        }, allowOrdinarySpend: canSpend);
        if (single?['jy'] != null) continue;
        if (op == null) return JingyuIssue('unknown', 'verb', keys);
        final missing = _required[op]!.where(
          (k) => cmd[k] == null || cmd[k].toString().trim().isEmpty,
        );
        final reason = missing.isNotEmpty
            ? 'missing'
            : switch (op) {
                'avatar' => 'owner_only',
                'treat' when !canSpend => 'budget',
                'post' when cmd['photo'] == 'new' && !canSpend => 'budget',
                'post' when cmd['photo'] != null => 'photo',
                'say' || 'hi' || 'post' || 'sign'
                    when cmd['text'] is String &&
                        (cmd['text'] as String).runes.length >
                            (op == 'post'
                                ? 80
                                : op == 'sign'
                                ? 20
                                : 40) =>
                  'length',
                'meet' when !const {'逛店', '吃饭', '拍照'}.contains(cmd['why']) =>
                  'activity',
                'like' || 'say' => 'feed',
                'treat' => 'offer',
                _ => 'target_or_content',
              };
        return JingyuIssue(op, reason, keys);
      }
    }
    final phone = draft['phone'];
    if (phone != null) {
      final first = phone is List ? phone.firstOrNull : phone;
      return JingyuIssue(
        'phone',
        'phone',
        first is Map
            ? first.keys
                  .whereType<String>()
                  .where(fields.contains)
                  .take(10)
                  .toList()
            : [],
      );
    }
    return const JingyuIssue('unknown', 'combination', []);
  }

  /// Only known field *names* survive. Never echo player-provided strings,
  /// dynamic keys, account identifiers, message bodies or contact names.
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
          !keys.every(fields.contains))
        return null;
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
    'budget': '暂时没有可用的消费额度',
    'photo': '可用本轮可见的已有相片，现拍配图需有拍摄次数和消费额度',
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
  String get label => switch (op) {
    'like' || 'say' => '鲸遇互动',
    'hi' || 'no' => '鲸遇招呼',
    'meet' => '鲸遇邀约',
    'post' => '鲸遇发布',
    'sign' => '鲸遇签名',
    'treat' => '鲸遇请客',
    'phone' => '鲸遇私信',
    _ => '鲸遇',
  };
  String get detail => '$label：${reasons[why]}。';
  String get hint {
    final required = IslandJingyu._required[op];
    return '${detail}上次未提交。'
        '${keys.isEmpty ? "" : "上次可识别字段有 ${keys.join("、")}。"}'
        '${required == null ? "" : "动作 $op 要有 do 和 ${required.join("、")}。"}'
        '按本轮材料重新选一次。顶层 jy 最多3项，每项用 do，支持 like、say、hi、no、post、sign、meet、treat。'
        '例如点赞用 {"jy":[{"do":"like","post":"本轮真实动态号"}]}。'
        '私信另放顶层 phone，收件人用 to。不要重复已选动作，不想互动可以直接返回 {}。只给 JSON。';
  }
}
