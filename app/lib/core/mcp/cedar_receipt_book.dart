import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'cedar_arcade_receipt.dart';
import 'cedar_game_protocol.dart';

/// One bounded snapshot per save. Never reconstruct from chat, event history,
/// or model output. Only recordPlay supplies observations.
class CedarReceiptNote {
  const CedarReceiptNote._(this.scope, this.version, this._facts);
  final String scope, version;
  final List<Map<String, Object>> _facts;
  static const _hour = 3600000;
  static const _week = 7 * 24 * _hour;
  static final _id = RegExp(r'^[a-z][a-z0-9_]{0,47}$');
  static final _name = RegExp(r'^[a-zA-Z0-9\u3400-\u9fff·]{1,32}$');
  static final _hash = RegExp(r'^[a-f0-9]{64}$');
  static String _digest(Object data) => sha256.convert(utf8.encode(jsonEncode(data))).toString();
  static String account(String token) =>
      token.trim().isEmpty ? '' : _digest(['cedar-receipts-v1', token.trim()]);
  static String identity(Map<String, String> fence) => _digest([
    for (final key in const ['state_lineage_id', 'state_generation', 'runtime_state_epoch_v1'])
      fence[key] ?? '',
  ]);
  static String owner(String account, String identity, String game, String session) =>
      account.isEmpty ? '' : _digest([account, identity, game, session]);
  static String key(String owner, String slot, String? epoch) =>
      owner.isEmpty || slot.isEmpty ? '' : _digest([owner, slot, epoch ?? '']);
  static String slotFor(String guide, Map<String, Object?> params) {
    if (!CedarSaveSlotPolicy.supportsFiveSlots(guide)) return 'session';
    final value = params.containsKey('slot') ? params['slot'] : 1;
    return value is num && value >= 1 && value <= 5 && value == value.toInt()
        ? value.toInt().toString() : '';
  }

  Map<String, Object> toJson() => {'scope': scope, 'version': version, 'facts': _facts};

  // Rebuild only whitelisted fields, including on import of malformed saves.
  static Map<String, CedarReceiptNote> decode(Object? data) {
    final notes = <String, CedarReceiptNote>{};
    if (data is! Map) return notes;
    for (final slot in const ['session', '1', '2', '3', '4', '5']) {
      final row = data[slot];
      if (row is! Map) continue;
      final key = row['scope'], version = row['version'], facts = row['facts'];
      if (key is! String || !_hash.hasMatch(key) || version is! String ||
          !_hash.hasMatch(version) || facts is! List || facts.length > 68) continue;
      final valid = <Map<String, Object>>[];
      for (final fact in facts) {
        if (fact is! Map) continue;
        final at = fact['at'], kind = fact['kind'], id = fact['id'], name = fact['name'];
        final amount = fact['amount'];
        if (at is! int || at <= 0 || kind is! String) continue;
        final item = <String, Object>{'at': at, 'kind': kind};
        if (kind == 'owned' || kind == 'short') {
          if (name is! String || !_name.hasMatch(name) ||
              id is! String || !(id.isEmpty && kind == 'owned' || _id.hasMatch(id))) continue;
          item.addAll({'name': name, 'id': id});
        } else if (kind != 'balance' && kind != 'parameter' && kind != 'chips') {
          continue;
        }
        if (kind == 'balance' || kind == 'short') {
          if (amount is! int || amount < 0 || amount > 999999999) continue;
          item['amount'] = amount;
        }
        valid.add(item);
      }
      if (valid.isNotEmpty) notes[slot] = CedarReceiptNote._(key, version, valid);
    }
    return notes;
  }

  List<Map<String, Object>> _live(int now) => _facts.where((fact) {
    final age = now - (fact['at'] as int);
    final ttl = fact['kind'] == 'owned' || fact['kind'] == 'chips' ? _week : _hour;
    return age >= 0 && age < ttl;
  }).toList();

  static CedarReceiptNote? update({
    required CedarReceiptNote? previous,
    required String scope,
    required String event,
    required DateTime now,
    required String game,
    required String action,
    required Map<String, Object?> params,
    required String text,
    required bool failed,
    required bool settled,
  }) {
    if (scope.isEmpty) return null;
    final stamp = now.millisecondsSinceEpoch;
    final old = previous?.scope == scope ? previous : null;
    final facts = old?._live(stamp) ?? <Map<String, Object>>[];
    final query = CedarPlatformActionPolicy.isGameQuery(game, action, params);
    if (settled && !query) facts.removeWhere((f) => f['kind'] == 'parameter');
    if (CedarActionFeedback.parameterError(text)) {
      facts.removeWhere((f) => f['kind'] == 'parameter');
      facts.add({'kind': 'parameter', 'at': stamp});
    }
    if (game == 'arcade') {
      final raw = params['command'];
      final command = action == 'cmd' && raw is String &&
          params.keys.every((k) => k == 'slot' || k == 'command') ? raw : '';
      final result = CedarArcadeReceipt.parse(
          command: command, text: text, failed: failed);
      // Keep the verified lookup route independently of the observed amount.
      if (command.trim().toLowerCase() == 'chips') {
        if (result.winnings != null || CedarActionFeedback.unknownCommand(text)) {
          facts.removeWhere((f) => f['kind'] == 'chips');
        }
        if (result.winnings != null) {
          facts.add({'kind': 'chips', 'at': stamp});
          facts.removeWhere((f) => f['kind'] == 'parameter');
        }
      }
      // A wager may change the available amount. Never compute it from chips.
      if (result.winnings != null || !query && settled && result.ownedNames.isEmpty) {
        facts.removeWhere((f) => f['kind'] == 'balance');
      }
      if (result.winnings != null) {
        facts.add({'kind': 'balance', 'at': stamp, 'amount': result.winnings!});
      }
      if (result.complete) {
        facts.removeWhere((f) => f['kind'] == 'owned' &&
            (result.prices.containsKey(f['id']) ||
             f['id'] == '' && result.names.containsValue(f['name'])));
      }
      // Inventory pages may only provide names. Never guess an ID from a label.
      for (final id in result.owned) {
        final name = result.names[id];
        if (name == null) continue;
        facts.removeWhere((f) => f['kind'] == 'owned' &&
            (f['id'] == id || f['id'] == '' && f['name'] == name));
        facts.add({'kind': 'owned', 'at': stamp, 'id': id, 'name': name});
      }
      for (final name in result.ownedNames) {
        if (!facts.any((f) => f['kind'] == 'owned' && f['name'] == name)) {
          facts.add({'kind': 'owned', 'at': stamp, 'id': '', 'name': name});
        }
      }
      while (facts.where((f) => f['kind'] == 'owned').length > 64) {
        facts.removeAt(facts.indexWhere((f) => f['kind'] == 'owned'));
      }
      final short = result.insufficient;
      final prior = facts.where((f) => f['kind'] == 'short').firstOrNull;
      if (short != null && result.names[short] != null && result.prices[short] != null) {
        facts.removeWhere((f) => f['kind'] == 'short');
        facts.add({'kind': 'short', 'at': stamp, 'id': short,
          'name': result.names[short]!, 'amount': result.prices[short]!});
      } else if (prior != null && (result.owned.contains(prior['id']) ||
          result.ownedNames.contains(prior['name']) ||
          (result.complete || result.prices.containsKey(prior['id'])) &&
              result.prices[prior['id']] != prior['amount'] ||
          result.winnings != null && result.winnings! >= (prior['amount'] as int))) {
        facts.remove(prior);
      }
    }
    if (facts.isEmpty) return null;
    if (old != null && jsonEncode(old._facts) == jsonEncode(facts)) return old;
    return CedarReceiptNote._(scope, _digest([scope, event, facts]), facts);
  }

  int get latest => _facts.map((f) => f['at'] as int).reduce((a,b) => a > b ? a : b);

  String describe(DateTime now, {bool compact = false}) {
    final facts = _live(now.millisecondsSinceEpoch);
    final held = facts.reversed.where((f) => f['kind'] == 'owned').toList();
    final balance = facts.where((f) => f['kind'] == 'balance').firstOrNull;
    final short = facts.where((f) => f['kind'] == 'short').firstOrNull;
    final limit = compact ? 16 : 64;
    String item(Map<String, Object> f) =>
        f['id'] == '' ? '${f['name']}' : '${f['name']}(${f['id']})';
    return [
      if (held.isNotEmpty)
        '近七天已确认持有${held.length}件，避免重复兑换。${held.take(limit).map(item).join('、')}${held.length > limit ? '等' : ''}',
      if (balance == null && facts.any((f) => f['kind'] == 'chips'))
        '本局用 chips 查到过 winnings，需要兑换且额度未知时可核实。',
      if (balance != null) '上次可兑换额度 winnings ${balance['amount']}，筹码不能抵用。',
      if (short != null) '上次兑换${item(short)}额度不足，确认 winnings 达到${short['amount']}再考虑。',
      if (facts.any((f) => f['kind'] == 'parameter')) '近期有参数被拒，先核对当前指南或帮助再试。',
    ].join('\n');
  }

  // Only advise the existing autonomous planner on a precise, recent match.
  // Never grant permissions, synthesize a purchase or block a user tool call.
  String issue(String command, DateTime now) {
    final match = RegExp(r'^prizes?[ \t]+buy[ \t]+([a-z][a-z0-9_]{0,47})$')
        .firstMatch(command.trim().toLowerCase());
    if (match == null) return '';
    final stamp = now.millisecondsSinceEpoch;
    final facts = _live(stamp);
    for (final f in facts.where((f) => f['id'] == match[1])) {
      if (f['kind'] == 'owned' && stamp - (f['at'] as int) < _hour) {
        return '本存档刚确认已持有这件奖品，避免重复兑换。若状态有变先核实持有清单。';
      }
      if (f['kind'] == 'short' && facts.any((b) => b['kind'] == 'balance' &&
          (b['amount'] as int) < (f['amount'] as int))) {
        return '本存档最新 winnings 不足，额度变化后再考虑这件奖品。';
      }
    }
    return '';
  }
}
