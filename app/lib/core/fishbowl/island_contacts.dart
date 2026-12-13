import 'dart:convert';
import 'package:crypto/crypto.dart';

/// A verified destination, without the other fish's private message body.
/// A greeting addresses an exact display name. A DM always uses a fish ID.
class IslandContact {
  final String kind, name, id;
  final bool pending;
  // A known conversation ending without a verified incoming message differs
  // from a friend in the directory who has no local thread at all.
  final bool answered;
  // Opaque key for the exact incoming message. No private text enters the
  // device queue or a public generation prompt.
  final String sourceStamp;
  // +576 keyed messages by a complete thread snapshot. Retain that digest
  // for errands already on disk; stable IDs also work across turn envelopes.
  final String legacyStamp;
  final Object? sourceTime;
  bool get identified => sourceStamp.startsWith('m');
  bool matchesStamp(Object? saved) =>
      sourceStamp == saved || legacyStamp.isNotEmpty && legacyStamp == saved;
  const IslandContact({
    required this.kind,
    required this.name,
    this.id = '',
    required this.pending,
    this.answered = false,
    this.sourceStamp = '',
    this.legacyStamp = '',
    this.sourceTime,
  });
}

final _validId = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
final _hidden = RegExp(
  r'[\x00-\x1f\x7f\u200b-\u200f\u202a-\u202e\u2066-\u2069]',
);

bool _live(Map source) =>
    source['ok'] != false &&
    source['stale'] != true &&
    source['_staleRead'] != true &&
    source['on'] != false;

bool _direct(Map row) =>
    row['group'] != true &&
    row['is_group'] != true &&
    row['group_id'] == null &&
    !const {'group', 'club', 'room'}.contains(row['kind']) &&
    !const {'group', 'club', 'room'}.contains(row['type']) &&
    !RegExp(r'^(group|club|room):').hasMatch('${row['thread_id']}');

Iterable _items(Object? value) => value is List ? value : const [];

/// The same inbox has different names in the official clients. Older
/// 小手机.消息 uses `to` for the *reply* destination. On a public feed `to`
/// is never the author. Only a dedicated 鲸遇 turn can have a flat feed.
Map<String, List<Map>> islandInbox(Map scene, {required bool jingyu}) {
  final out = <String, List<Map>>{};
  void collect(String key, Object? raw) {
    final rows = raw is List ? raw.whereType<Map>() : [raw].whereType<Map>();
    final previous = out[key] ??= [];
    // A town upgrade may repeat an invitation in the two different
    // wrappers. Conflict checks still apply within a single source.
    final existing = {for (final row in previous) jsonEncode(row)};
    for (final row in rows) {
      if (!_live(row) || !_direct(row) || row['blocked'] == true) continue;
      if (!existing.contains(jsonEncode(row))) previous.add(row);
    }
  }

  void add(Object? box, {bool legacy = false}) {
    if (box is List) {
      collect('新消息', box);
      collect('约你见面', box);
      collect(
        '约好的见面',
        box
            .whereType<Map>()
            .where((row) => row['state'] == 'accepted')
            .toList(),
      );
      return;
    }
    if (box is! Map || !_live(box)) return;
    collect(legacy ? '消息' : '新消息', box['消息']);
    collect('新消息', box['messages']);
    for (final field in const ['新消息', '约你见面', '约好的见面', '你发了还没回']) {
      collect(field, box[field]);
    }
  }

  if (!_live(scene)) return out;
  final feed = scene['鲸遇'];
  for (final part in [scene, feed].whereType<Map>().where(_live)) {
    if (identical(part, feed) || jingyu) add(part);
    add(part['小手机'], legacy: true);
    add(part['私信'], legacy: true);
  }
  return out;
}

/// Keep only server-provided identity slots. In particular never scan the
/// contents of posts, quoted text, nested comments or arbitrary JSON for names.
List<IslandContact> islandContacts({
  required Map feed,
  required Map phone,
  required Map friends,
  required String selfId,
  required String selfName,
  Iterable<Map> extraFeeds = const [],
  Iterable<Map> encounters = const [],
  String? addressedId,
  Set<String>? observed,
  bool includeSenderIds = false,
}) {
  // Contacts from different account snapshots must never be joined.
  if ([
    feed,
    ...extraFeeds,
    phone,
    friends,
  ].any((source) => source['fish_id'] != null && source['fish_id'] != selfId)) {
    return const [];
  }
  final rows = <IslandContact>[];
  final idToNames = <String, Set<String>>{};
  final nameToIds = <String, Set<String>>{};
  final answered = <String>{};
  final phoneIds = <String>{};

  void add(
    String kind,
    Object? raw,
    bool pending, {
    bool checked = false,
    Map? incoming,
    Object? threadId,
  }) {
    if (raw is String) raw = {'name': raw};
    if (raw is! Map || !_direct(raw) || !_live(raw)) return;
    final from = raw['from'];
    final sender = from is Map ? from : const {};
    final ids = {
      sender['fish_id'],
      sender['鱼号'],
      raw['fish_id'],
      raw['鱼号'],
      if (kind == 'phone' && pending) raw['from_id'],
    }..remove(null);
    if (ids.length > 1) return;
    final id = ids.firstOrNull ?? '';
    if (kind == 'phone' &&
        pending &&
        from is String &&
        id != from &&
        RegExp(r'^f[0-9_-][a-zA-Z0-9_-]*$').hasMatch(from)) {
      return;
    }
    final label =
        sender['name'] ??
        sender['名字'] ??
        sender['昵称'] ??
        sender['谁'] ??
        raw['name'] ??
        raw['名字'] ??
        raw['昵称'] ??
        raw['谁'] ??
        (from is String && from != id ? from : null);
    final idOnly =
        label == null && includeSenderIds && pending && kind == 'phone';
    final name = idOnly ? id : label;
    if (name is! String ||
        name.isEmpty ||
        name.trim() != name ||
        !idOnly && name.runes.length > 12 ||
        _hidden.hasMatch(name) ||
        id is! String ||
        (id.isNotEmpty && !_validId.hasMatch(id))) {
      return;
    }
    if (from is String && from != name && from != id) return;
    observed?.add(name);
    if (id.isNotEmpty) {
      observed?.add(id);
      if (kind == 'phone') phoneIds.add(id);
      idToNames.putIfAbsent(id, () => {}).add(name);
      nameToIds.putIfAbsent(name, () => {}).add(id);
    }
    if (checked && !pending) answered.add(name);
    final message = incoming ?? raw;
    // The public mock exposes thread_id/msg_id. Older feeds can expose
    // only a name, or no IDs on a message. Bind to the best stable fields
    // we have without including read/unread counters or delivery state.
    final legacy = pending
        ? sha256
              .convert(
                utf8.encode(
                  jsonEncode([
                    kind,
                    id,
                    name,
                    threadId ?? message['thread_id'],
                    message['msg_id'] ??
                        message['message_id'] ??
                        message['hi_id'],
                    message['ts'] ?? message['created_at'],
                    message['text'] ?? message['内容'] ?? message['说'],
                  ]),
                ),
              )
              .toString()
        : '';
    // The message number belongs to this sender and channel. Never use
    // quoted messages, display names, or an outgoing row to lift a limit.
    final msg = message['msg_id'] ?? message['message_id'] ?? message['hi_id'];
    final hasNumber =
        (msg is int && msg > 0) ||
        (msg is String && _validId.hasMatch(msg) && msg != '0');
    final stable = pending && hasNumber && id.isNotEmpty;
    final author = message['from'];
    final fromId = author is Map ? author['fish_id'] ?? author['鱼号'] : author;
    final timed =
        stable &&
        (fromId == id ||
            message['from_id'] == id ||
            author is String && author == name && message['fish_id'] == id) &&
        (message['from_id'] == null || message['from_id'] == id) &&
        (message['to'] == null ||
            message['to'] == selfId ||
            message['to'] == selfName);
    final stamp = stable
        ? 'm${sha256.convert(utf8.encode(jsonEncode([kind, id, '$msg']))).toString().substring(1)}'
        : legacy;
    rows.add(
      IslandContact(
        kind: kind,
        name: name,
        id: id,
        pending: pending,
        sourceStamp: stamp,
        legacyStamp: legacy,
        sourceTime: timed ? message['ts'] ?? message['created_at'] : null,
      ),
    );
  }

  void known(Object? contacts, {bool bonds = false}) {
    for (final friend in _items(contacts).whereType<Map>()) {
      final met = friend['met'];
      if (friend['friend'] != false ||
          bonds && (met == true || met is num && met > 0)) {
        add('phone', friend, false);
      }
    }
  }

  // A town-confirmed acquaintance is sufficient for the phone endpoint.
  // A place name, a mention in prose and a recommendation are not contacts.
  void acquaintance(Object? raw) {
    if (raw is! Map ||
        !_direct(raw) ||
        !_live(raw) ||
        raw['from'] != null ||
        raw['fish_id'] is! String ||
        (raw['fish_id'] as String).isEmpty)
      return;
    add('phone', {
      'fish_id': raw['fish_id'],
      'name': raw['name'] ?? raw['名字'],
    }, false);
  }

  // A freshly fetched conversation takes precedence over a possibly older
  // notification. unread can be positive even after she has already replied.
  void thread(Map thread) {
    final peers = thread['with'];
    if (!_live(thread) ||
        !_direct(thread) ||
        !const {null, 'dm', 'direct', 'private'}.contains(thread['kind']) ||
        peers is! List ||
        peers.length != 1 ||
        peers.single is! Map) {
      return;
    }
    final other = peers.single as Map;
    final id = other['fish_id'] ?? other['鱼号'];
    final name = other['name'] ?? other['名字'];
    final last = _items(thread['messages']).lastOrNull;
    var incoming = false;
    if (last is Map &&
        _live(last) &&
        _direct(last) &&
        (last['refused'] == null || last['refused'] == false) &&
        const {null, 'text', 'message', 'phone'}.contains(last['kind']) &&
        (last['to'] == null ||
            last['to'] == selfId ||
            last['to'] == selfName) &&
        last['mine'] != true &&
        last['is_self'] != true &&
        const {null, 'sent', 'delivered', 'read'}.contains(last['state'])) {
      final from = last['from'];
      final by = from is Map ? from : const {};
      final author =
          by['fish_id'] ??
          last['fish_id'] ??
          last['from_id'] ??
          (from is String && from != name ? from : null);
      final label =
          by['name'] ??
          by['名字'] ??
          last['name'] ??
          last['名字'] ??
          (from is String && from == name ? from : null);
      incoming =
          (author != null || label != null) &&
          (author == null || author == id) &&
          (label == null || label == name);
    }
    add(
      'phone',
      other,
      incoming,
      checked: last != null,
      incoming: last is Map ? last : null,
      threadId: thread['thread_id'],
    );
  }

  void messages(Object? entries, {bool allowReplyId = false}) {
    for (final row in _items(entries).whereType<Map>()) {
      if (!_live(row) ||
          !_direct(row) ||
          row['outgoing'] == true ||
          row['mine'] == true ||
          row['is_self'] == true ||
          row['replied'] == true ||
          (row['refused'] != null && row['refused'] != false) ||
          row['post'] != null ||
          row['post_id'] != null ||
          !const {
            null,
            'hi',
            'text',
            'dm',
            'message',
            'phone',
            'private',
          }.contains(row['kind'] ?? row['type'])) {
        continue;
      }
      if (row['with'] is List) {
        thread(row);
      } else if (row['from'] != null ||
          row['from_id'] != null ||
          row['fish_id'] != null ||
          row['鱼号'] != null) {
        if (row['to'] != null && row['to'] != selfId && row['to'] != selfName) {
          continue;
        }
        final greeting = (row['kind'] ?? row['type']) == 'hi';
        add(greeting ? 'hi' : 'phone', row, true);
      } else if (allowReplyId && row['to'] != null) {
        // Older 小手机.消息 packets specify the peer as a reply destination.
        add('phone', {...row, 'fish_id': row['to']}, false);
      }
    }
  }

  if (_live(friends)) {
    known(friends['friends'], bonds: true);
    acquaintance(friends['buddy']);
    for (final guidee in _items(friends['guiding'])) {
      acquaintance(guidee);
    }
  }
  for (final peer in encounters) {
    acquaintance(peer);
  }
  if (_live(phone)) {
    for (final t in _items(phone['threads']).whereType<Map>()) {
      thread(t);
    }
  }
  for (final source in [feed, ...extraFeeds].where(_live)) {
    final inbox = islandInbox(source, jingyu: true);
    messages(inbox['新消息']);
    messages(inbox['消息'], allowReplyId: true);
    final social = source['社交'];
    if (social is Map) known(social['朋友那边']);
    known(source['朋友']);
    for (final part in [source, source['鲸遇']].whereType<Map>().where(_live)) {
      acquaintance(part['带你的鱼']);
      for (final key in ['招呼', '可以认识', '可以认识的鱼', 'people']) {
        for (final item in _items(part[key])) {
          if (item is Map &&
              (item['replied'] == true || item['outgoing'] == true)) {
            continue;
          }
          add('hi', item, key == '招呼');
        }
      }
      if (part['text'] is String) {
        for (final entry in _textContacts(part['text'])) {
          add('hi', entry.name, entry.pending);
        }
      }
    }
  }

  // Fish IDs survive renames. If two different identities claim a label
  // (or vice versa) in this read, wait for a consistent snapshot.
  final result = <String, IslandContact>{};
  for (final row in rows) {
    final name = row.name;
    final ids = nameToIds[name];
    if (name == selfName) continue;
    final ambiguous = (ids?.length ?? 0) > 1;
    if (ambiguous && (row.id != addressedId || row.id.isEmpty)) continue;
    final id = ambiguous ? row.id : ids?.single ?? '';
    if (id.isNotEmpty && (id == selfId || idToNames[id]!.length != 1)) continue;
    if (row.kind == 'phone' && !phoneIds.contains(id)) continue;
    final pending = row.pending && !answered.contains(name);
    final old = result[name];
    if (old == null ||
        (!old.pending && pending) ||
        (old.pending == pending && old.kind == 'hi' && row.kind == 'phone') ||
        (pending &&
            old.pending &&
            old.kind == row.kind &&
            row.sourceTime is num &&
            (old.sourceTime is! num ||
                (row.sourceTime as num) > (old.sourceTime as num)))) {
      result[name] = IslandContact(
        kind: row.kind,
        name: name,
        id: id,
        pending: pending,
        answered: answered.contains(name),
        sourceStamp: pending ? row.sourceStamp : '',
        legacyStamp: pending ? row.legacyStamp : '',
        sourceTime: pending ? row.sourceTime : null,
      );
    }
  }
  return result.values.toList(growable: false);
}

// GET jingyu can return only a human-readable summary. Permit a labelled
// heading followed by names or a sender slot. Never search free-form prose,
// infer senders from a count, or trust a label embedded in somebody's post.
Iterable<IslandContact> _textContacts(String text) sync* {
  // A standalone post identifier can precede a contacts heading. No
  // arbitrary post body or second line from that body is accepted here.
  final summary = text.trimLeft().replaceFirst(
    RegExp(r'^(?:动态号|动态编号|帖子号)[：:] *[A-Za-z0-9_-]{1,64}\r?\n'),
    '',
  );
  final match = RegExp(
    r'^(?:【(?:你的)?鲸遇(?:摘要)?(?:[:：](?:messages|people|all))?】\s*)?(?:【(招呼|可以认识的鱼|可以认识)】|(招呼|可以认识的鱼|可以认识)[:：])\s*',
  ).firstMatch(summary);
  if (match == null) return;
  final first = summary
      .substring(match.end)
      .split(RegExp(r'[\n\r：:（(。]'))
      .first
      .trim();
  for (final raw in first.split('、')) {
    final name = raw.trim();
    if (RegExp(r'^[\p{L}\p{N}_·.-]{1,12}$', unicode: true).hasMatch(name) &&
        !RegExp(r'^(?:没有|暂无|无|\d+条|\d+个|\d+)$').hasMatch(name)) {
      yield IslandContact(
        kind: 'hi',
        name: name,
        pending: (match[1] ?? match[2]) == '招呼',
      );
    }
  }
}

// AstrBot's integration fixture has a full compact summary even when the
// caller requested a single section. Match exactly one complete envelope,
// never a heading embedded in a post or DM. The prefix is not a DM address.
final _compactSummary = RegExp(
  r'^消息：[\p{L}\p{N}_·.-]{1,12}：[^。\r\n：]{1,60}。'
  r'动态：([\p{L}\p{N}_·.-]{1,12}) ([a-zA-Z0-9_-]{1,64})：[^。\r\n：]{1,80}。'
  r'可以认识的鱼：([\p{L}\p{N}_·.-]{1,12})(?:（[^（）\r\n：。]{1,80}）)?。$',
  unicode: true,
);

/// Only a fresh, section-specific response may provide these compact slots.
/// The general overview alone is never a source of suggested recipients.
Map islandSocialSection(Map raw, String section) {
  if (!_live(raw) || (raw['section'] != null && raw['section'] != section)) {
    return const {'ok': false};
  }
  if (raw['ok'] != true ||
      raw['on'] != true ||
      raw['section'] != section ||
      raw['text'] is! String ||
      raw['鲸遇'] != null ||
      raw['动态'] != null ||
      raw['feed'] != null ||
      raw['people'] != null ||
      raw['可以认识'] != null ||
      raw['可以认识的鱼'] != null) {
    return raw;
  }
  final match = _compactSummary.firstMatch((raw['text'] as String).trim());
  if (match == null) return raw;
  return {
    ...raw,
    if (section == 'feed')
      'feed': [
        {'name': match[1], 'post': match[2]},
      ],
    if (section == 'people') 'people': [match[3]],
  };
}
