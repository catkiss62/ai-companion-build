import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../ai/deepseek_client.dart';
import 'agent_tool.dart';

/// A catalog belongs to one owner session. It never enters the global
/// work-mode or autonomous tool registry. Only the App's private executor
/// understands the envelope, and checks membership again at dispatch.
class FishbowlTools {
  FishbowlTools(Iterable<Map<String, dynamic>> registered) {
    for (final tool in registered) {
      final name = tool['name'];
      if (name is! String ||
          !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(name) ||
          tool['parameters'] is! Map ||
          tool['description'] is! String ||
          !_names.add(name)) {
        throw const FormatException('invalid_dsh_registration');
      }
      schemas.add({'type': 'function', 'function': tool});
    }
  }

  static const _prefix = 'fishbowl.dsh.';
  final _names = <String>{};
  final schemas = <Map<String, Object?>>[];

  static bool owns(String id) => id.startsWith(_prefix);
  static String native(String id) => id.substring(_prefix.length);

  static AgentToolDefinition envelope(String id) => AgentToolDefinition(
    id: id,
    title: '使用鱼缸岛工具',
    description: '本次私聊的鱼缸岛工具',
    risk: AgentToolRisk.privileged,
    executable: true,
    userTurnAvailable: true,
    autonomousAvailable: false,
  );

  /// Keep the exact JSON. The generic planner flattens maps, removes unknown
  /// fields, and coalesces calls by name, none of which apply to DSH.
  AgentToolCall bind(DeepSeekToolCall call) => AgentToolCall(
    toolId: _names.contains(call.name) ? '$_prefix${call.name}' : _prefix,
    arguments: {'json': call.arguments},
    reasonTag: 'explicit_request',
    nativeCallId: call.id,
  );

  Map<String, dynamic> arguments(AgentToolCall call) {
    if (!owns(call.toolId) || !_names.contains(native(call.toolId))) {
      throw const FormatException('unknown_dsh_tool');
    }
    final data = jsonDecode(call.arguments['json'] ?? '');
    if (data is! Map<String, dynamic>) {
      throw const FormatException('invalid_dsh_arguments');
    }
    return data;
  }

  // One full-set consent belongs to this owner message. For ordinary
  // purchases compare the actual DSH world, never the price or car alone.
  // Flattened calls omit the two envelope fields just like DSH worldOf.
  static Map<String, dynamic>? orderIdentity(
    Map<String, dynamic> args,
    Map? world,
  ) {
    if (world == null) return null;
    final verb = world['do']?.toString().trim();
    if (verb == 'sprite_set') return {'do': verb};
    if (!const {
          'fx_buy',
          'buy',
          'purchase',
          'gallery_confirm',
        }.contains(verb) &&
        !(verb == 'build' && world['car'] != null))
      return null;
    final effective = Map<String, dynamic>.from(world);
    if (identical(args, world)) {
      effective.remove('world');
      effective.remove('owner_words');
    }
    effective['do'] = verb;
    return {'world': effective};
  }

  // Repeated game moves and other independent tasks keep their native id.
  static String effect(
    String messageId,
    String name,
    Map<String, dynamic> args, {
    String? invocationId,
  }) {
    Object? canonical(Object? value) {
      if (value is List) return value.map(canonical).toList();
      if (value is Map<String, dynamic>) {
        return {
          for (final key in value.keys.toList()..sort())
            key: canonical(value[key]),
        };
      }
      return value;
    }

    final bytes = utf8.encode(
      jsonEncode([
        messageId,
        name,
        if (invocationId != null && invocationId.isNotEmpty) invocationId,
        canonical(args),
      ]),
    );
    return 'dsh_${sha256.convert(bytes)}';
  }
}
