import 'dart:async';

import 'island_client.dart';

// Outside §3m distinguishes town residents from fish. In particular a fish
// hosted by the town (including a mentor) is still a fish. Names, pictures,
// jobs, shop ownership and familiarity are never evidence of either kind.
const islandSocialPreference =
    '主动交朋友、邀约、请客、送礼和付费合照时优先找玩家养的鱼。'
    '奶蛙是镇民，照常打招呼、接待、逛店、观察工作、参加混合活动和履约。'
    '有明确指定对象时尊重指定。最近刚和同一组镇民合过影时也可以换个伴，有新想法照样能再拍。身份不明照常相处，不凭名字或带新身份猜测。';

final _indexed = Expando<IslandResidents>();
final _valid = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
String? _key(Object? raw) {
  if (raw is! String) return null;
  final id = raw.startsWith('r:') || raw.startsWith('f:')
      ? raw.substring(2)
      : raw;
  if (!_valid.hasMatch(id) || RegExp(r'^(?:fbo_|isk_|sk-)').hasMatch(id)) {
    return null;
  }
  return id;
}

enum IslandPeerKind { resident, fish, unknown }

/// One in-flight directory read per binding. Only opaque ids are retained.
/// No endpoint call is needed for a game, walk, visit, shop or wake-up.
class IslandResidents {
  IslandResidents._(this._client, this._fish, this._binding);
  static IslandResidents of(IslandClient client, String fish, String binding) {
    final old = _indexed[client];
    if (old != null && old._fish == fish && old._binding == binding) return old;
    final directory = IslandResidents._(client, fish, binding);
    _indexed[client] = directory;
    return directory;
  }

  final IslandClient _client;
  final String _fish;
  final String _binding;
  Set<String> _ids = {};
  DateTime? _until, _next;
  Future<void>? _pending;

  Future<void> refresh(String token) async {
    if (_pending != null) return _pending;
    final now = _client.clock();
    if (_next?.isAfter(now) == true) return;
    _pending = _load(token);
    try {
      await _pending;
    } finally {
      _pending = null;
    }
  }

  Future<void> _load(String token) async {
    _next = _client.clock().add(const Duration(minutes: 15));
    try {
      final data = await _client.residentDirectory(token);
      final rows = data['residents'];
      if (data['ok'] != true ||
          data['_staleRead'] == true ||
          data['fish_id'] != null && data['fish_id'] != _fish ||
          rows is! List) {
        return;
      }
      final registered = <String>{};
      for (final r in rows.whereType<Map>()) {
        final raw = r['id'];
        final id = _key(raw);
        if (id != null &&
            !(raw as String).startsWith('f:') &&
            r['kind'] != 'fish') {
          registered.add(id);
        }
      }
      if (registered.isEmpty && rows.isNotEmpty) return;
      _ids = registered;
      _next = _until = _client.clock().add(const Duration(days: 1));
    } on IslandError catch (e) {
      final delay = e.retryAfter;
      if (delay != null && delay > const Duration(minutes: 15)) {
        _next = _client.clock().add(delay);
      }
    } catch (_) {
      // Directory availability never gates chat, decisions or media.
    }
  }

  IslandPeerKind classify(Map row) {
    final raw = row['fish_id'] ?? row['鱼号'] ?? row['id'];
    final id = _key(raw);
    if (id == null || id == _fish) return IslandPeerKind.unknown;
    final kind = row['kind'];
    final resident =
        kind == 'resident' ||
        (raw as String).startsWith('r:') ||
        (_until?.isAfter(_client.clock()) == true && _ids.contains(id));
    final fish = kind == 'fish' || (raw as String).startsWith('f:');
    if (resident == fish) return IslandPeerKind.unknown;
    return resident ? IslandPeerKind.resident : IslandPeerKind.fish;
  }

  // Only inspect social object slots, never arbitrary text, links or media
  // metadata. The hint is a subset of this turn's data, never a friend list.
  Iterable<Map> _people(Map scene) sync* {
    final social = scene['社交'];
    final feed = scene['鲸遇'] is Map ? scene['鲸遇'] as Map : scene;
    for (final items in [
      if (social is Map) social['朋友那边'],
      feed['可以认识'],
      feed['可以认识的鱼'],
      feed['可以约'],
      feed['可以请'],
      feed['招呼'],
    ]) {
      if (items is! List) continue;
      for (final row in items.whereType<Map>()) {
        yield row['from'] is Map ? row['from'] as Map : row;
      }
    }
  }

  // Run alongside mandatory reads. Never wait for this on a timed turn.
  void prime(Map scene, String token) {
    for (final row in _people(scene).take(80)) {
      final id = _key(row['fish_id'] ?? row['鱼号'] ?? row['id']);
      if (id != null &&
          id != _fish &&
          classify(row) == IslandPeerKind.unknown) {
        unawaited(refresh(token));
        return;
      }
    }
  }

  String hints(Map scene) {
    final residents = <String>{}, fish = <String>{};
    for (final row in _people(scene).take(80)) {
      final raw = row['fish_id'] ?? row['鱼号'] ?? row['id'];
      if (_key(raw) == null) continue;
      switch (classify(row)) {
        case IslandPeerKind.resident:
          residents.add(raw as String);
        case IslandPeerKind.fish:
          fish.add(raw as String);
        case IslandPeerKind.unknown:
          break;
      }
    }
    return [
      if (residents.isNotEmpty) '本轮镇民编号：${residents.take(8).join('、')}。',
      if (fish.isNotEmpty) '本轮小鱼编号：${fish.take(8).join('、')}。',
    ].join();
  }

  /// The paid order has already resolved each friend to an exact fish_id.
  /// Only consider repeating the *same* resident-only group. Don't infer
  /// participants from album captions, display names, or attendance at work.
  bool repeatsPhoto(
    List people,
    Map scene,
    Map bonds,
    Map album,
    DateTime now,
  ) {
    final ids = people.map(_key).toSet();
    if (ids.isEmpty || ids.contains(null)) return false;
    final friends = bonds['friends'];
    final candidates = [
      if (friends is List) ...friends.whereType<Map>(),
      ..._people(scene),
    ];
    for (final id in ids) {
      final peers = candidates.where(
        (r) => _key(r['fish_id'] ?? r['鱼号'] ?? r['id']) == id,
      );
      if (peers.isEmpty ||
          !peers.any((r) => classify(r) == IslandPeerKind.resident) ||
          peers.any(
            (r) =>
                r['kind'] == 'fish' ||
                (r['fish_id'] ?? r['鱼号'] ?? r['id']).toString().startsWith(
                  'f:',
                ),
          )) {
        return false;
      }
    }
    final items = album['items'];
    if (items is! List) return false;
    Map? latest;
    var latestAt = now.subtract(const Duration(days: 1)).millisecondsSinceEpoch;
    for (final row in items.whereType<Map>()) {
      final payer = row['paid_by'];
      if (row['kind'] != 'photo' ||
          row['state'] != 'done' ||
          payer is! Map ||
          payer['fish_id'] != _fish) {
        continue;
      }
      final at = islandEpoch(row['created'] ?? row['ts']);
      if (at == null || at > now.millisecondsSinceEpoch || at <= latestAt) {
        continue;
      }
      latestAt = at;
      latest = row;
    }
    final previous = latest?['with'];
    if (previous is! List) return false;
    final companions =
        previous
            .map((r) => r is Map ? _key(r['fish_id'] ?? r['id']) : null)
            .toSet()
          ..remove(_fish);
    return ids.length == companions.length && ids.containsAll(companions);
  }
}
