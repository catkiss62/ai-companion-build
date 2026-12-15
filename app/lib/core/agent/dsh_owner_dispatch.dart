part of 'dsh_owner.dart';

/// Owner speech controls apply only to the current private turn. This is
/// intentionally outside IslandPolicy, which also handles autonomous turns.
class _Dispatch {
  _Dispatch(
    this.waitingFor,
    this.paused,
    this.photograph,
    this.pausedGreetings,
  );
  final Set<String> waitingFor;
  final Set<String> paused;
  final bool photograph;
  final Set<String> pausedGreetings;

  bool held(String action) => paused.contains('*') || paused.contains(action);

  static final _stop = RegExp(
    r'(?:(?<!分)别|不(?:要|用|必|许)?|暂停|暂缓)(?:真的|再|马上|直接|立刻)?'
    r'(?:发|登|投稿|回|评论|给|向|跟|私信|转发|打个?招呼|操作|提交|执行)',
  );
  static final _to = RegExp(
    r'(?:(?<!分)别|不(?:要|用|必|许)?|暂停|暂缓)(?:再|马上|直接|立刻)?'
    r'(?:(?:发送?|回复?|私信|转发|发私信|发消息)?给|回复|私信)'
    r'([^，,。；;！？!?：:\n]{1,64}?)(?:(?:发|回)(?:送|复)?(?:消息|私信|信息|信)?|的(?:消息|私信))?(?:了|吧)?$',
  );
  static final _channels = <String, RegExp>{
    'post': RegExp('动态|帖子|发帖'),
    'note': RegExp('日报|登报|投稿'),
    'say': RegExp('评论|留言|跟帖'),
    'hi': RegExp('打个?招呼'),
    'phone': RegExp('私信|回信|回话|带话'),
  };
  static final _greet = RegExp(r'(?:给|向|跟|和)([^，,。；;！？!?：:\n]{1,64}?)打个?招呼');

  factory _Dispatch.parse(
    String masked,
    List<String> literals,
    Set<String> waiting,
  ) {
    final paused = <String>{};
    final greetings = <String>{};
    for (final item in masked.split(RegExp(r'[，,。；;！？!?\n]|然后|接着|但是|不过|但'))) {
      final part = item.replaceFirst(DshOwner._placePrefix, '').trim();
      if (part.isEmpty) continue;
      final scoped = _stop.hasMatch(part);
      if (!scoped && !DshOwner._pause.hasMatch(part)) continue;
      final matched = _channels.entries
          .where((entry) => entry.value.hasMatch(part))
          .map((e) => e.key)
          .toSet();
      if (matched.contains('hi')) {
        final who = _greet.firstMatch(part)?[1];
        final peer = who == null ? null : DshOwner._name(who, literals);
        if (peer != null) {
          greetings.add(peer);
          matched.remove('hi');
          if (matched.isEmpty) continue;
        }
      }
      // A named addressee takes precedence over a generic DM pause.
      final name = _to.firstMatch(part)?[1];
      if (scoped &&
          name != null &&
          (matched.isEmpty ||
              (matched.length == 1 && matched.contains('phone'))) &&
          !RegExp(
            r'^(?:给|回复|消息|信息|私信|信|回信|了|这条|那条|给我|给你|对方|个消息|出去|到|草稿|稿|送|送给|给对方)$',
          ).hasMatch(name) &&
          !RegExp(r'^(?:消息|私信|信息|任务|操作|送|出去)').hasMatch(name)) {
        final to = DshOwner._name(name, literals);
        if (to != null &&
            to.isNotEmpty &&
            !RegExp('(?:执行|操作|提交)').hasMatch(part)) {
          waiting.add(to);
          continue;
        }
      }
      if (matched.isNotEmpty) {
        paused.addAll(matched);
      } else if (DshOwner._pause.hasMatch(part) ||
          RegExp(
            r'(?:不要|暂缓|暂停|先别|不许)(?:再|继续)?发送?(?:了|吧|出去)?$',
          ).hasMatch(part)) {
        paused.add('*');
      }
    }
    return _Dispatch(
      waiting,
      paused,
      RegExp(r'拍(?:一|个|张|照|下|合|摄)|合照|合影').hasMatch(masked),
      greetings,
    );
  }

  Map<String, dynamic>? filter(Map<String, dynamic> args) {
    if (paused.isEmpty && pausedGreetings.isEmpty) return args;
    switch (args['do']) {
      case 'note':
        return held('note') ? null : args;
      case 'photo':
        if (!held('post') || args['post'] is! String) return args;
        // Never create a paid stand-alone order out of a deferred post.
        if (!photograph) return null;
        return {...args}
          ..remove('post')
          ..remove('post_to');
      case 'jy':
        final raw = args['jy'];
        bool skip(Object? item) =>
            item is Map &&
            const {'post', 'say', 'hi'}.contains(item['do']) &&
            (held(item['do'] as String) ||
                item['do'] == 'hi' &&
                    item['to'] is String &&
                    pausedGreetings.contains(
                      DshOwner.nickname(item['to'] as String),
                    ));
        if (raw is! List) return skip(raw) ? null : args;
        final kept = raw.where((item) => !skip(item)).toList();
        if (kept.length == raw.length) return args;
        return kept.isEmpty ? null : {...args, 'jy': kept};
      default:
        return args;
    }
  }
}

extension _PublicDelivery on DshOwner {
  // A quote may be delegated to a single comment or a named greeting.
  // Match the exact original in this invocation; never grant the entire
  // batch an exemption for the same string.
  static final _say = RegExp(r'(?:评论|留言|跟帖)(?:一句|一下|一条)?');

  Iterable<String> _jyGrants(List items) sync* {
    for (final row in items.whereType<Map>()) {
      final verb = row['do'], text = row['text'];
      if ((verb != 'hi' && verb != 'say') || text is! String || text.isEmpty)
        continue;
      final target = row[verb == 'say' ? 'post' : 'to'];
      if (target is! String || target.trim().isEmpty) continue;
      final quotes = (verb == 'say' ? _say : _Dispatch._greet).allMatches(
        _masked,
      );
      for (final hit in quotes) {
        final index = DshOwner._body.firstMatch(_masked.substring(hit.end))?[1];
        if (index == null || literals[int.parse(index)] != text) continue;
        if (verb == 'hi') {
          if (DshOwner._name(hit[1]!, literals) != DshOwner.nickname(target))
            continue;
        } else {
          final posts = items.whereType<Map>().where(
            (e) => e['do'] == 'say' && e['text'] == text,
          );
          if (posts.length != 1) continue;
        }
        yield IslandPublicText.addressed(verb as String, target, text);
        break;
      }
    }
  }

  // Matching a gift dedication must not authorize that string as a post,
  // a message, or a description on another order.
  static final _gift = RegExp(
    r'(?:给|送给)([^，,。；;！？!?：:\n]{1,64}?)(?:送|赠|一份|一个|一朵|一张)',
  );
  static final _giftWords = RegExp(r'赠言|寄语|祝福语|附言|贺词|卡片上|贺卡上');
  static final _scene = RegExp(
    r'(?:拍(?:一?[张幅个]|一下)?(?:照片|照)?(?:场景|背景)?|(?:场景|背景)(?:写|填|用|是|为|选)?)'
    r'[\s：:]*(.{1,100}?)(?:的)?(?:照片|合照|合影|相片|照)?(?:吧|哦|呀)?(?=[，,。；;！!?\n]|$)',
  );
  String? _quotedAfter(RegExp field) {
    final hit = field.allMatches(_masked).singleOrNull;
    if (hit == null) return null;
    final slot = DshOwner._body.firstMatch(_masked.substring(hit.end))?[1];
    return slot == null ? null : literals[int.parse(slot)];
  }

  String? _sceneText() {
    final raw = _scene.allMatches(_masked).singleOrNull?[1]?.trim();
    if (raw == null) return null;
    final mark = DshOwner._mark.firstMatch(raw);
    if (mark != null) {
      return mark[0] == raw ? literals[int.parse(mark[1]!)] : null;
    }
    return raw;
  }

  ({Map<String, dynamic> args, List<String> authorized})? _publicDelivery(
    Map<String, dynamic> args,
  ) {
    final grants = <String>[];
    void authorize(String verb, String field, String? text) {
      if (text == null || text.trim().isEmpty) return;
      grants.add(IslandPublicText.grant(verb, field, text));
    }

    final caption = _caption;
    switch (args['do']) {
      case 'jy':
        final raw = args['jy'];
        final items = raw is List ? raw : [raw];
        grants.addAll(_jyGrants(items));
        final post = items
            .whereType<Map>()
            .where((e) => e['do'] == 'post')
            .singleOrNull;
        if (caption != null && caption.isNotEmpty && post != null) {
          final next = {...Map<String, dynamic>.from(post), 'text': caption};
          args = {
            ...args,
            'jy': raw is List
                ? [
                    for (final row in items)
                      if (identical(row, post)) next else row,
                  ]
                : next,
          };
          authorize('post', 'text', caption);
        }
      case 'photo':
        if (caption != null && caption.isNotEmpty && args['post'] is String) {
          args = {...args, 'post': caption};
          authorize('photo', 'post', caption);
          // DSH flattens whitespace and truncates to 40 Unicode code points.
          authorize(
            'photo',
            'post',
            String.fromCharCodes(
              caption.replaceAll(RegExp(r'\s+'), ' ').trim().runes.take(40),
            ),
          );
        }
        final scene = _sceneText();
        if (scene != null && args['scene'] == scene && _masked.contains('拍')) {
          authorize('photo', 'scene', scene);
        }
      case 'note':
        final note = _quotedAfter(
          RegExp(
            r'(?:在)?(?:小镇)?日报(?:上)?(?:发|写|登|发布)?(?:一?[行句条份])?(?:心意|祝福|消息)?|登报',
          ),
        );
        if (note != null && note.isNotEmpty) {
          args = {...args, 'text': note};
          authorize('note', 'text', note);
        }
      case 'gift':
        final words = _quotedAfter(_giftWords);
        final recipient = _gift.allMatches(_masked).singleOrNull?[1];
        if (words != null && words.isNotEmpty && recipient != null) {
          if (DshOwner._name(recipient, literals) != args['to']) return null;
          args = {...args, 'words': words};
          authorize('gift', 'words', words);
        }
    }
    return (args: args, authorized: grants);
  }
}
