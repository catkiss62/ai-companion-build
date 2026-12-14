import 'dart:convert';

import '../island_vehicle.dart';

part 'limits.dart';
part 'boundaries.dart';

/// Pure projection over DSH input, model output or a decoded request. The
/// caller owns consent, identity resolution, dispatch and durable reservations.
/// A partial refusal retains the original indexes in [IslandVerdict.reasons].
final class IslandVerdict {
  const IslandVerdict({
    required this.payload,
    required this.write,
    this.blocked = false,
    this.reasons = const [],
    this.charge,
    this.media = const [],
    this.plateKey,
  });

  final Map<String, dynamic> payload;
  final bool blocked;
  final List<String> reasons;
  final bool write;
  final Map<String, Object?>? charge;
  final List<String> media;

  /// Normalized by the policy from the actual private-car operation only.
  final String? plateKey;
}

typedef _Fields = Map<String, dynamic>;

String _word(Object? value) =>
    value is String ? value.trim().toLowerCase() : '';

_Fields _map(Object? value) =>
    value is Map ? Map<String, dynamic>.from(value) : const {};

Object? _decode(Object? value) {
  if (value is! String) return value;
  final text = value.trimLeft();
  if (!text.startsWith('{') && !text.startsWith('[')) return value;
  try {
    return jsonDecode(text);
  } on FormatException {
    return value;
  }
}

abstract final class IslandPolicy {
  static IslandVerdict evaluate(
    String source,
    String op,
    Map<String, dynamic> data, {
    String? kind,
    IslandVehicleStep? vehicle,
    List<String> authorized = const [],
    List<String> privateLines = const [],
    Map<String, dynamic> profile = const {},
    Map<String, dynamic> context = const {},
  }) {
    final path = op
        .split('?')
        .first
        .replaceFirst(RegExp(r'^/?(?:town/api/outside/)?'), '');
    if (_read(source, path, data, context)) {
      return IslandVerdict(payload: data, write: false);
    }
    final packet = _map(context['packet']);
    final turn = kind ?? (source == 'turn' ? op : '');
    final review = _Review(
      _Boundary(context, authorized, privateLines),
      _Limits(
        profile,
        _Prices(
          packet.containsKey('packet') ? _map(packet['packet']) : packet,
          context,
        ),
      ),
      turn,
    );
    final slot = switch (source) {
      'turn' => 'turn',
      'wire' when path.startsWith('turns/') => 'turn',
      'wire' => switch (path) {
        'isle/act' => 'isle',
        'isle/shop/poll' || 'isle/shop/reply' => 'shop',
        'isle/gallery/upload' => 'owner_upload',
        'isle/gallery/confirm' => 'gallery_confirm',
        'isle/build' || 'isle/build/confirm' || 'isle/builds' => 'build',
        'social' => 'social',
        'jingyu' => 'jingyu',
        'look' => 'appearance',
        _ => path,
      },
      'tool' => switch (op) {
        'fishbowl_isle_act' => 'isle',
        'fishbowl_town_friends' => 'social',
        'app_island_cancel_meet' => 'phone',
        'fishbowl_town_go' => 'agency',
        'fishbowl_town_owner' => 'owner',
        'fishbowl_town_build' => 'build',
        'fishbowl_town_rules' => 'settings',
        _ => op,
      },
      _ => op,
    };
    // Match worldOf in official isle-tools.js. Only on the flat tool form
    // are these fields stripped by DSH before dispatch. Leave them available
    // to the plugin itself. A nested world or actual wire payload is checked
    // verbatim, including any owner words that would really leave the phone.
    final flatTool =
        source == 'tool' &&
        path == 'fishbowl_isle_act' &&
        data['do'] != null &&
        _decode(data['world']) is! Map &&
        (data.containsKey('owner_words') || data.containsKey('world'));
    final inspected = flatTool
        ? ({...data}
            ..remove('owner_words')
            ..remove('world'))
        : data;
    final result = review.walk(
      inspected,
      slot,
      '',
      grant: slot == 'isle' ? vehicle : null,
    );
    return IslandVerdict(
      payload: identical(result, inspected)
          ? data
          : flatTool && result is Map
          ? {
              ..._map(result),
              for (final key in ['world', 'owner_words'])
                if (data.containsKey(key)) key: data[key],
            }
          : _map(result),
      write: true,
      blocked: result == null,
      reasons: List.unmodifiable(review.reasons),
      charge: review.limits.charge,
      plateKey: review.plateKey,
      media: List.unmodifiable(review.limits.media),
    );
  }

  /// Identify upstream read operations even when the transport uses POST.
  /// All other operations proceed to the same review, including future tools.
  static bool _read(String source, String op, _Fields data, _Fields context) {
    if (source == 'wire') {
      return const {'get', 'head'}.contains(_word(context['method'])) ||
          const {
            'isle/look',
            'isle/read',
            'paint_file',
            'paint_look',
            'paint_gallery',
          }.contains(op);
    }
    if (source != 'tool') return false;
    return switch (op) {
      'fishbowl_isle_look' ||
      'fishbowl_my_log' ||
      'fishbowl_town_recent' ||
      'fishbowl_town_phone' ||
      'fishbowl_town_jingyu' ||
      'fishbowl_town_album' ||
      'fishbowl_town_chats' => true,
      'fishbowl_town_build' => data['do'] == 'status',
      'fishbowl_town_rules' => data.isEmpty,
      _ => false,
    };
  }
}

class _Review {
  _Review(this.boundary, this.limits, this.turn);
  String? plateKey;
  final _Boundary boundary;
  final _Limits limits;
  final String turn;
  final reasons = <String>[];

  Null refuse(String path, String reason) {
    reasons.add('${path.isEmpty ? '动作' : path} $reason');
    return null;
  }

  /// Only descend into executable containers. Receipts, addresses, titles,
  /// excerpts, opaque extra fields and arbitrary user strings are data.
  Object? walk(
    Object? original,
    String slot,
    String path, {
    IslandVehicleStep? grant,
  }) {
    if (original == null) return null;
    if (slot == 'avatar') return refuse(path, _avatar);
    if (slot.startsWith('heart')) return refuse(path, _relationship);
    final value = slot == 'speech' ? original : _decode(original);
    if (!identical(original, value)) {
      final clean = walk(value, slot, path, grant: grant);
      if (clean == null) return null;
      return identical(clean, value) ? original : jsonEncode(clean);
    }
    if (value is List) {
      final clean = <dynamic>[];
      var changed = false;
      for (var i = 0; i < value.length; i++) {
        final child = walk(value[i], slot, '$path[$i]');
        if (!identical(child, value[i])) changed = true;
        if (child != null || value[i] == null) clean.add(child);
      }
      return !changed
          ? value
          : clean.isEmpty
          ? null
          : clean;
    }
    if (value is! Map) {
      if (value is String && boundary.leaks(value)) {
        return refuse(path, _private);
      }
      return original;
    }
    final row = _map(value);
    final action = _word(row['do'] ?? row['action']);
    if (slot == 'turn' && turn == 'build') return refuse(path, _asset);
    if (slot == 'isle' && _decode(row['world']) is Map) {
      // DSH prefers the nested world, even when a flat do is also present.
      final world = walk(row['world'], 'world', 'world', grant: grant);
      if (world == null) return null;
      return identical(world, row['world']) ? value : {...row, 'world': world};
    }
    if (slot == 'world' && row['world'] is Map) {
      final inner = walk(row['world'], 'world', '$path.world', grant: grant);
      if (inner == null) return null;
      return identical(inner, row['world']) ? value : {...row, 'world': inner};
    }

    // Only the requested world can consume the named-car grant. Envelope
    // decoding preserves it; auxiliary actions are reviewed independently.
    final purchase = grant?.matches(row) == true;
    if (grant != null && !purchase) {
      return refuse(path, grant.error ?? '本次指定车型或动作不符。');
    }
    final children = _children(slot, row, action, purchase: purchase);
    final verb = _verb(slot, row, action, children);
    final event = limits.prices.event(row);
    // In DSH a named-car build can be the world, a standalone command,
    // or one stop of a plan. Its shape does not imply purchase authority.
    final registration = verb == 'build' && slot != 'build'
        ? islandPlateKey(row)
        : null;
    final denial = boundary.check(
      verb,
      row,
      event,
      children.keys,
      approvedPurchase: purchase,
      registration: registration != null,
    );
    if (denial != null) return refuse(path, denial);
    if (registration != null) {
      // A marker for separate settlement, never a per-turn count limit.
      // Continue through independent siblings (speech, plans, purchases).
      plateKey ??= registration;
    } else if (!purchase) {
      final error = limits.accept(
        verb,
        row,
        slot: slot,
        turn: turn,
        event: event,
      );
      if (error != null) return refuse(path, error);
    }
    if (children.isEmpty) return value;

    // Keep the exact upstream shape on the common path. A dependent order
    // and its photo are assessed together in _Limits, never split here.
    _Fields? edited;
    var hasSibling = verb.isNotEmpty && verb != 'none';
    for (final entry in children.entries) {
      final key = entry.key;
      final child = walk(
        row[key],
        entry.value,
        path.isEmpty ? key : '$path.$key',
      );
      if (child != null) hasSibling = true;
      if (identical(child, row[key])) continue;
      final next = edited ??= {...row};
      if (child == null) {
        next.remove(key);
        if (row['action'] == key) next['action'] = 'none';
      } else {
        next[key] = child;
      }
    }
    if (edited == null) return value;
    if (!hasSibling) return null;
    return edited;
  }

  /// Distinct envelopes in DSH have different dispatch fields. An operation
  /// without a dedicated handler keeps its original verb and full arguments.
  String _verb(
    String slot,
    _Fields row,
    String action,
    Map<String, String> children,
  ) {
    switch (slot) {
      case 'turn':
        if (action == 'none' || children.containsKey(action)) return '';
        if (action.isEmpty ||
            (turn.isNotEmpty &&
                !const {'agency', 'jingyu', 'visit'}.contains(turn))) {
          return '';
        }
        return action;
      case 'wake':
      case 'plan':
      case 'jingyu':
        return '';
      case 'social':
      case 'owner':
      case 'world':
      case 'isle':
      case 'jy':
      case 'actions':
      case 'stops':
      case 'steps':
      case 'media':
      case 'act':
      case 'arcade':
      case 'make':
      case 'pier':
        if (children.containsKey('replies')) return '';
        if (children.isNotEmpty &&
            (action.isEmpty || children.containsKey(action))) {
          return '';
        }
        return action.isNotEmpty
            ? action
            : _word(row['kind'] ?? row['type']).isNotEmpty
            ? _word(row['kind'] ?? row['type'])
            : slot;
      default:
        if (slot.startsWith('fishbowl_') && action.isNotEmpty) return action;
        return slot;
    }
  }

  Map<String, String> _children(
    String slot,
    _Fields row,
    String action, {
    required bool purchase,
  }) {
    final out = <String, String>{};
    void include(String key, [String? as]) {
      final v = row[key];
      if (v != null && v != false && v != '') out[key] = as ?? key;
    }

    if (slot == 'turn') {
      if (row['answer'] is String ||
          row['answer'] is Map ||
          row['answer'] is List) {
        include('answer', 'turn');
      }
      if (row['action'] is Map || row['action'] is List) {
        include('action', 'actions');
      }
      for (final k in const {
        'act',
        'world',
        'plan',
        'wake',
        'phone',
        'jy',
        'media',
        'actions',
        'gift',
        'paper_note',
        'trip',
        'party',
        'pier',
        'arcade',
        'make',
        'treat_self',
        'picture_gift',
        'avatar',
        'heart_reply',
        'heart_end',
        'heart',
        'consent',
        'club_say',
        'review',
        'gossip',
        'photo',
        'song',
        'paint',
      }) {
        if (row[k] is Map ||
            row[k] is List ||
            k == 'world' ||
            k == 'avatar' ||
            k.startsWith('heart')) {
          include(k);
        }
      }
      // A spoken answer is independent of a visit suggestion or attachment.
      for (final key in const [
        'say',
        'text',
        'speech',
        'words',
        'line',
        'reply',
        'message',
      ]) {
        if (row[key] is String) include(key, 'speech');
      }
    }
    if ((slot == 'isle' || slot == 'world') &&
        (purchase || row['car'] != null)) {
      // Unknown confirmation options and invoices are opaque. Review only
      // actual embedded operations, without refusing the car operation.
      for (final key in const ['actions', 'steps', 'plan']) {
        if (row[key] is Map || row[key] is List) include(key);
      }
    }
    if (slot == 'wake') {
      include('answer', 'event_answer');
      include('plan');
      include('say', 'speech');
    }
    if (slot == 'plan') {
      include('stops');
      include('steps');
    }
    if (slot == 'jingyu' || action == 'jy') include('jy');
    if (action == 'replies' || action == 'reply') include('replies', 'reply');
    if ((slot == 'steps' || slot == 'stops' || slot == 'actions') &&
        _decode(row['world']) is Map) {
      include('world');
    }
    if (action == 'phone' && row['phone'] != null) include('phone');
    return out;
  }
}
