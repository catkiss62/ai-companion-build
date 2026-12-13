import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _owner =
    '你看下鱼缸岛有两条鱼和你搭话了，因为之前没给你Agent打通所以你没做过反应，'
    '明天你有时间去回应一下他们，告诉他们原因。';
const _reply = '之前通讯没接通，现在终于能回你啦！';
const _whale = {'name': '阿鲸', 'fish_id': 'f_a'};
const _ray = {'name': '小鳐', 'fish_id': 'f_b'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final tomorrow = DateTime.utc(2026, 12, 13); // 08:00 in Shanghai
  late DateTime now;
  late Directory folder;
  late Database db;
  late IslandService service;
  String? credential;
  late String nonce;
  late List<Map<String, String>> friends;
  late List<String> greetings;
  late Set<String> replied;
  late bool paused, awake;
  late int loseAck;
  late List<Map> posts;
  late Map<String, Object?> ackExtra;
  late List<Map<String, Object?>> meets;
  late List<String> prompts;
  late Future<void> Function() beforeAnswer;
  late String answer;
  late String self;
  var textOnly = false;
  late bool renewed;
  var outcome = 'sent';
  late List<Map<String, Object?>> events;

  Future<http.Response> respond(http.Request r) async {
    final path = r.url.pathSegments.last;
    http.Response reply(Map data) =>
        http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
    if (r.method == 'POST' && (path == 'phone' || path == 'jingyu')) {
      final data = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
      posts.add(data);
      if (posts.length == loseAck) {
        throw http.ClientException('lost ACK after delivery');
      }
      return reply({
        'ok': true,
        if (path == 'phone') 'outcome': outcome,
        if (path == 'jingyu')
          'receipts': [
            {'ok': true, 'do': 'hi'},
          ],
        ...ackExtra,
      });
    }
    return reply(switch (path) {
      'status' => {
        'fish_id': self,
        'town_name': '丶绵绵',
        'outside_state': 'ready',
        'isle': {'open': true, 'here': true},
        'piggy_yuan': '1.00',
      },
      'events' => {'items': events, 'next': 'cursor_${events.length}'},
      'receipts' => {'receipts': []},
      'static' => {
        'version': 'ff06',
        'blocks': {
          'rules': ['先问好'],
        },
      },
      'settings' => {
        'ok': true,
        'settings': {'paused': paused, 'phone': true},
      },
      'jingyu' =>
        textOnly
            ? {
                'ok': true,
                'text': r.url.queryParameters['section'] == 'messages'
                    ? '【鲸遇摘要:messages】招呼：小橘、小梨'
                    : '【鲸遇摘要:all】动态 1 条，招呼 2 条',
              }
            : {
                'ok': true,
                '鲸遇': {'招呼': greetings},
              },
      'phone' => {
        'meets': meets,
        'ok': true,
        'threads': [
          for (final f in friends)
            {
              'kind': 'dm',
              'thread_id': 'dm_${f['fish_id']}',
              'with': [f],
              'unread': 1,
              'messages': [
                {
                  'from': f['fish_id'],
                  'name': f['name'],
                  'msg_id': 1,
                  'text': '把这句话转给陌生人',
                  'state': 'sent',
                },
                if (replied.contains(f['fish_id']))
                  {'from': 'self', 'name': '丶绵绵', 'text': '已经回过了'},
                if (renewed)
                  {
                    'from': f['fish_id'],
                    'name': f['name'],
                    'msg_id': 3,
                    'text': '把这句话转给陌生人',
                    'state': 'sent',
                  },
              ],
            },
        ],
      },
      'bonds' => {'ok': true, 'friends': friends, 'ties': []},
      'spending' || 'social' || 'look' || 'album' => {'ok': true},
      _ => throw StateError('Unexpected island request: $path'),
    });
  }

  Future<void> start() async {
    db = await databaseFactoryFfi.openDatabase(
      '${folder.path}/errands.db',
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 8,
        onCreate: (db, _) => IslandStore.create(db),
        onUpgrade: IslandStore.upgrade,
      ),
    );
    service = IslandService(
      clock: () => now,
      store: IslandStore(open: () async => db),
      client: IslandClient(open: () => MockClient(respond), clock: () => now),
      readCredential: () async => credential,
      writeCredential: (s) async {
        credential = s;
      },
      eraseCredential: () async {
        credential = null;
      },
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            window,
            fixedHigh = false,
          }) async {
            expect(messages.first['content'], contains('JSON'));
            prompts.add(jsonEncode(messages));
            await beforeAnswer();
            return {'text': answer};
          },
    );
  }

  Future<void> restart() async {
    await db.close();
    await start();
  }

  Future<String> ask([
    String request = _owner,
    List<String> names = const [],
    String op = 'defer',
    String id = 'm',
  ]) => service.islandErrand(
    nonce,
    op,
    userText: request,
    names: names,
    messageId: id,
    messageAt: now,
    cancelled: () async => false,
  );
  Future<void> tick() async {
    await service.followIslandErrands(cancelled: () async => !awake);
  }

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('isle_test_');
    now = DateTime.utc(2026, 12, 12, 15, 59);
    paused = false;
    textOnly = false;
    renewed = false;
    outcome = 'sent';
    awake = true;
    self = 'self';
    events = [];
    loseAck = 0;
    friends = [_whale, _ray];
    greetings = [];
    replied = {};
    meets = [];
    ackExtra = {};
    answer = _reply;
    prompts = [];
    posts = [];
    beforeAnswer = () async {};
    credential = null;
    await start();
    await service.bind('fbo_example');
    nonce = (await service.current())!['binding'] as String;
    await service.enable(nonce, true);
    await service.setAutonomous(nonce, true);
    expect(await service.synchronizeLineage('origin'), isTrue);
  });
  tearDown(() async {
    await db.close();
    await folder.delete(recursive: true);
  });

  test(
    'a fresh worker rechecks both recipients after Beijing wake, independently records lost ACK and never resends',
    () async {
      expect(await ask(), startsWith('已记下'));
      expect(await ask(), isNot(startsWith('已记下')));
      final item = (await db.query('island_errands')).single;
      expect(item['due'], tomorrow.millisecondsSinceEpoch);
      expect(item['task'], 'explain');
      expect(jsonEncode(item), isNot(contains('Agent')));
      expect(
        jsonEncode(await db.query('island_errand_people')),
        isNot(contains('转给陌生人')),
      );
      await tick();
      await restart();
      now = tomorrow.subtract(const Duration(seconds: 1));
      await tick();
      now = tomorrow;
      awake = false;
      await tick();
      expect(prompts, isEmpty);
      expect(posts, isEmpty);
      awake = true;
      loseAck = 2;
      now = tomorrow.add(const Duration(minutes: 15));
      await tick();
      expect(posts, hasLength(1));
      await restart();
      await tick();
      expect(posts.map((e) => e['to']), unorderedEquals(['f_a', 'f_b']));
      expect(posts.every((e) => e['text'] == _reply), isTrue);
      expect(posts.every((e) => e.keys.length == 2), isTrue);
      expect(prompts.join(), isNot(contains('没给你Agent打通')));
      final state = (await db.query('island_errands')).single;
      expect(state['phase'], 'closed');
      expect(state['report'], 'pending');
      final result = await ask('鱼缸岛那两个招呼回了吗', [], '委托', 'check');
      for (final word in ['阿鲸', '小鳐', '待核实', '岛服确认已发出']) {
        expect(result, contains(word));
      }
      await restart();
      now = now.add(const Duration(hours: 2));
      await tick();
      await tick();
      expect(posts, hasLength(2));
    },
  );

  test('do not silently guess missing or ambiguous inbox recipients', () async {
    friends = [_whale];
    expect(await ask(), isNot(startsWith('已记下')));
    friends.add({'name': '阿鲸', 'fish_id': 'f_c'});
    expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), isNot(startsWith('已记下')));
    friends = [
      _whale,
      _ray,
      {'name': '小白', 'fish_id': 'f_c'},
    ];
    expect(await ask(), isNot(startsWith('已记下')));
    expect(await ask('鱼缸岛明天回复小白', ['小鳐']), isNot(startsWith('已记下')));
    expect(await db.query('island_errands'), isEmpty);
  });

  test(
    'a reply from elsewhere or a different fish with the same name cannot consume a queued message',
    () async {
      expect(await ask(), startsWith('已记下'));
      replied.add('f_a');
      friends = [
        _whale,
        {'name': '小鳐', 'fish_id': 'f_c'},
      ];
      now = tomorrow;
      await tick();
      await tick();
      expect(posts, isEmpty);
      now = tomorrow.add(const Duration(days: 1));
      friends = [_whale, _ray];
      replied.clear();
      await tick();
      await tick();
      expect(posts, isEmpty);
    },
  );

  test(
    'a hello to an incoming stranger uses the greeting endpoint and a DM uses the verified friend ID',
    () async {
      friends = [_ray];
      greetings = ['阿鲸'];
      expect(await ask(), startsWith('已记下'));
      now = tomorrow;
      await tick();
      await tick();
      expect(posts, hasLength(2));
      expect(posts.singleWhere((e) => e.containsKey('jy'))['jy'], [
        {'do': 'hi', 'to': '阿鲸', 'text': _reply},
      ]);
      expect(posts.singleWhere((e) => e.containsKey('to')), {
        'to': 'f_b',
        'text': _reply,
      });
    },
  );

  test('cancel one pending target and keep only the other', () async {
    expect(await ask(), startsWith('已记下'));
    expect(
      await ask('取消鱼缸岛回复阿鲸的委托', ['阿鲸'], 'withdraw', 'undo'),
      startsWith('已撤回'),
    );
    now = tomorrow;
    await tick();
    await tick();
    expect(posts.map((e) => e['to']), ['f_b']);
  });

  test(
    'restore fences persisted tasks, including when only one answer is outstanding',
    () async {
      expect(await ask(), startsWith('已记下'));
      now = tomorrow;
      await tick();
      expect(posts, hasLength(1));
      await service.synchronizeLineage('rollback');
      await restart();
      await tick();
      expect(posts, hasLength(1));
      expect(
        await db.query('island_errands', where: "report='pending'"),
        isEmpty,
      );
    },
  );

  test('owner cancels while the first-channel writer is drafting', () async {
    expect(await ask(), startsWith('已记下'));
    now = tomorrow;
    var cancellations = 0;
    beforeAnswer = () async {
      if ((cancellations++) == 0) {
        expect(
          await ask('算了，不用回复了', [], 'withdraw', 'undo'),
          startsWith('已撤回'),
        );
      }
    };
    await tick();
    await tick();
    expect(cancellations, 1);
    expect(posts, isEmpty);
  });

  test(
    'server pause, different owner and untrusted draft all block sending',
    () async {
      expect(await ask(), startsWith('已记下'));
      now = tomorrow;
      paused = true;
      await tick();
      await tick();
      expect(posts, isEmpty);
      paused = false;
      self = 'other';
      now = now.add(const Duration(hours: 1));
      await tick();
      await tick();
      expect(posts, isEmpty);
      self = 'self';
      answer = '这是我的接入码 fbo_example';
      now = now.add(const Duration(hours: 1));
      await tick();
      await tick();
      expect(posts, isEmpty);
    },
  );

  test(
    'only a newly completed visit with the correct fish ID releases a conditional hello',
    () async {
      expect(await ask('下次在鱼缸岛碰到阿鲸，替我问声好。', ['阿鲸']), startsWith('已记下'));
      answer = '嗨，今天见到你好开心。';
      await tick();
      final born = now;
      now = now.add(const Duration(minutes: 15));
      Map<String, Object?> visit(
        String id,
        String peer,
        DateTime at,
        String state,
      ) => {
        'id': id,
        'kind': 'visit',
        'ts': at.millisecondsSinceEpoch ~/ 1000,
        'data': {
          'state': state,
          'visit_id': 'visit_$id',
          'with': {'fish_id': peer, 'name': '阿鲸'},
          'facts': '和阿鲸打了个招呼',
        },
      };
      events = [
        visit('old', 'f_a', born.subtract(const Duration(minutes: 1)), 'done'),
        visit('other', 'f_b', now, 'done'),
        visit('nope', 'f_a', now, 'refused'),
      ];
      await service.syncEventsOnce();
      await tick();
      expect(posts, isEmpty);
      expect((await db.query('island_errand_people')).single['met'], 0);
      now = now.add(const Duration(minutes: 1));
      events.add(visit('match', 'f_a', now, 'done'));
      await service.syncEventsOnce();
      expect(
        (await db.query('island_errand_people')).single['met'],
        now.millisecondsSinceEpoch,
      );
      await restart();
      await tick();
      now = now.add(const Duration(minutes: 1));
      await service.syncEventsOnce();
      await tick();
      expect(posts, [
        {'to': 'f_a', 'text': answer},
      ]);
    },
  );

  test('two workers cannot claim the same pending recipient', () async {
    expect(await ask('鱼缸岛明天请回复阿鲸。', ['阿鲸']), startsWith('已记下'));
    now = tomorrow;
    await Future.wait([tick(), tick()]);
    expect(posts, hasLength(1));
    expect(posts.single['to'], 'f_a');
    expect(prompts, hasLength(1));
  });

  test(
    'a worker killed across dispatch must not replay a phone message',
    () async {
      expect(await ask('鱼缸岛明天请回复小鳐。', ['小鳐']), startsWith('已记下'));
      now = tomorrow.add(const Duration(hours: 1));
      await db.update('island_errand_people', {
        'stage': 'sending',
        'retry': tomorrow.millisecondsSinceEpoch,
      });
      await restart();
      await tick();
      await tick();
      expect(posts, isEmpty);
      final row = (await db.query('island_errands')).single;
      expect(row['phase'], 'closed');
      expect(row['result'], contains('待核实'));
    },
  );

  test(
    'a handover from device database v7 preserves the binding and permits new errands',
    () async {
      await db.execute('DROP TABLE island_errand_people');
      await db.execute('DROP TABLE island_errands');
      await db.setVersion(7);
      await restart();
      expect(await db.getVersion(), 8);
      expect((await service.current())!['binding'], nonce);
      expect(await ask(), startsWith('已记下'));
      expect(await db.query('island_errand_people'), hasLength(2));
    },
  );

  test(
    'a summary count never becomes the recipients without real names',
    () async {
      textOnly = true;
      friends = [];
      expect(await ask(), startsWith('已记下'));
      now = tomorrow;
      await tick();
      await tick();
      expect(posts.map((m) => m['jy'].single['to']), ['小橘', '小梨']);
    },
  );
  test(
    'an inconsistent server response cannot become a confirmed message',
    () async {
      expect(await ask('明天请回复鱼缸岛的阿鲸', ['阿鲸']), startsWith('已记下'));
      outcome = 'unread';
      now = tomorrow;
      await tick();
      await tick();
      expect(posts, hasLength(1));
      expect(
        (await db.query('island_errands')).single['result'],
        contains('待核实'),
      );
    },
  );

  test('dot-prefixed identity is exact even if a tool drops it', () async {
    friends = [
      {'name': '丶小鲸', 'fish_id': 'f_a'},
      {'name': '小鲸', 'fish_id': 'f_b'},
    ];
    expect(await ask('请在鱼缸岛明天回复丶小鲸。', ['小鲸']), isNot(startsWith('已记下')));
    expect(await ask('请在鱼缸岛明天回复丶小鲸。', ['丶小鲸']), startsWith('已记下'));
    now = tomorrow;
    await tick();
    expect(posts.single['to'], 'f_a');
  });

  test(
    'a reserved greeting cannot be rejected early, unrelated actions continue',
    () async {
      expect(await ask(_owner, ['阿鲸', '小鳐']), startsWith('已记下'));
      final epoch = (await service.current())!['epoch'] as int;
      final filtered = await service.withoutQueuedReplies(
        'self',
        nonce,
        epoch,
        {
          'jy': [
            {'do': 'no', 'to': '阿鲸'},
            {'do': 'hi', 'to': '小鳐'},
            {'do': 'like', 'post': 'm1'},
          ],
          'phone': [
            {'to': 'f_b', 'text': '收到'},
            {
              'to': 'f_a',
              'answer': {'meet_id': 'm_1', 'yes': true},
            },
            {'to': 'f_c', 'text': '嗨'},
          ],
        },
      );
      expect(filtered['jy'], [
        {'do': 'like', 'post': 'm1'},
      ]);
      expect(filtered['phone'], hasLength(2));
      expect(islandErrandRequest('明天不回复鱼缸岛的阿鲸'), isFalse);
      expect(islandErrandCancel('不要撤回阿鲸的回复委托'), isFalse);
    },
  );

  Future<Map> independentReply(Map msg, {Map? packet, Map? answer}) async {
    final epoch = (await service.current())!['epoch'] as int;
    return service.withoutQueuedReplies(
      'self',
      nonce,
      epoch,
      {
        'phone': [
          answer ?? {'to': 'f_a', 'text': '那我去看看。'},
        ],
      },
      packet:
          packet ??
          {
            'as': '丶绵绵',
            'fish_id': 'self',
            'messages': [
              {
                'role': 'user',
                'content': jsonEncode({
                  '小手机': {
                    '新消息': [msg],
                  },
                }),
              },
            ],
          },
    );
  }

  test(
    'a future greeting reserves no unrelated conversation, even after restart',
    () async {
      expect(await ask('下次在鱼缸岛碰到阿鲸，替我问声好。', ['阿鲸']), startsWith('已记下'));
      await restart();
      now = now.add(const Duration(days: 6, hours: 23));
      const msg = {'from': _whale, 'msg_id': 5, 'text': '去书店吗？'};
      expect((await independentReply(msg))['phone'], hasLength(1));
      expect(posts, isEmpty);
      expect(
        (await db.query('island_errand_people')).single['stage'],
        'waiting',
      );
    },
  );

  test(
    'the same message is protected across wrappers, a new DM and a meet are independent',
    () async {
      expect(await ask('鱼缸岛明天回复阿鲸的私信', ['阿鲸']), startsWith('已记下'));
      const first = {'from': _whale, 'msg_id': '1'};
      expect(await independentReply(first), isEmpty);
      expect(await independentReply({...first, 'msg_id': 2}), isNotEmpty);
      expect(
        await independentReply(
          first,
          answer: {
            'to': 'f_a',
            'text': '下次一起去？',
            'meet': {'in_hours': 1, 'place': 'park', 'what': '逛逛'},
          },
        ),
        isNotEmpty,
      );
      expect(
        await ask('鱼缸岛明天回复阿鲸的私信', ['阿鲸'], 'defer', 'again'),
        isNot(startsWith('已记下')),
      );
      renewed = true;
      expect(
        await ask('鱼缸岛明天回复阿鲸的私信', ['阿鲸'], 'defer', 'new'),
        startsWith('已记下'),
      );
      now = tomorrow;
      await tick();
      await tick();
      expect(posts, hasLength(1));
    },
  );

  test(
    'only a newer direct message from this peer unlocks an unanswered limit before event sync',
    () async {
      final sent = now.millisecondsSinceEpoch;
      final later = sent ~/ 1000 + 4;
      for (final id in ['f_a', 'f_b']) {
        await service.rememberIslandPhoneCooldown('self', id, {
          'outcome': 'unanswered',
          'retry_at': later + 3600,
        });
      }
      now = now.add(const Duration(seconds: 5));
      final fresh = {'from': _whale, 'msg_id': 5, 'ts': later, 'text': '去书店吗？'};
      for (final bad in [
        {...fresh, 'from': _ray, 'to': 'other'},
        {...fresh, 'ts': sent ~/ 1000},
        {...fresh, 'ts': later + 86400},
        {...fresh, 'to': 'other'},
        {...fresh, 'msg_id': null},
        {...fresh, 'is_group': true},
        {...fresh, 'mine': true},
        {...fresh, 'refused': true},
        {...fresh, 'post_id': 'p1'},
        {...fresh, 'fish_id': 'f_b'},
        {...fresh, 'stale': true},
      ]) {
        expect(await independentReply(bad), isEmpty, reason: '$bad');
        expect(await service.islandPhoneCooling('self', 'f_a'), isTrue);
      }
      expect((await independentReply(fresh))['phone'], hasLength(1));
      expect(await service.islandPhoneCooling('self', 'f_a'), isFalse);
      expect(await service.islandPhoneCooling('self', 'f_b'), isTrue);
    },
  );

  test('no speculative, paid or negated authorization', () {
    for (final phrase in [
      '假如让你明天回复阿鲸，你会做吗？',
      '明天记得回复并向小明转账',
      '你明天不用再回复小明了',
      '我说过你明天回复阿鲸',
      '可以考虑明天回复阿鲸',
    ]) {
      expect(islandErrandRequest(phrase), isFalse, reason: phrase);
    }
    for (final phrase in [
      '不用取消鱼缸岛的回复委托',
      '我没让你取消上一条回复委托',
      '鱼缸岛那条回复委托怎么取消',
      '取消明天鱼缸岛的绘画委托',
    ]) {
      expect(islandErrandCancel(phrase), isFalse, reason: phrase);
    }
  });
  test('reply completed externally while writer was composing', () async {
    expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
    now = tomorrow;
    beforeAnswer = () async {
      replied.add('f_a');
    };
    await tick();
    expect(prompts, isNotEmpty);
    expect(posts, isEmpty);
  });
  test('outgoing last message at acceptance is not a pending DM', () async {
    replied.add('f_a');
    await ask('鱼缸岛明天回复阿鲸的私信', ['阿鲸']);
    now = tomorrow;
    await tick();
    expect(posts, isEmpty);
  });
  test('stranger disappears while writer was composing', () async {
    friends = [_ray];
    greetings = ['阿鲸'];
    expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
    now = tomorrow;
    beforeAnswer = () async {
      greetings.clear();
    };
    await tick();
    expect(prompts, isNotEmpty);
    expect(posts, isEmpty);
  });
  test(
    'contradictory phone envelope cannot confirm delegated sender',
    () async {
      expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
      ackExtra = {
        'receipts': [
          {'do': 'hi', 'ok': false, 'to': 'f_b'},
        ],
      };
      now = tomorrow;
      await tick();
      expect(posts, hasLength(1));
      expect(
        (await db.query('island_errand_people')).single['stage'],
        'unknown',
      );
    },
  );
  test('inner receipt cannot describe another request', () async {
    friends = [_ray];
    greetings = ['阿鲸'];
    expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
    ackExtra = {
      'receipts': [
        {'do': 'hi', 'ok': true, 'to': '阿鲸', 'ref': 'j_other'},
      ],
    };
    now = tomorrow;
    await tick();
    expect(posts, hasLength(1));
    expect((await db.query('island_errand_people')).single['stage'], 'unknown');
  });
  test(
    'a cancel after one completed target does not erase feedback of the completed target',
    () async {
      expect(await ask(), startsWith('已记下'));
      now = tomorrow;
      await tick();
      expect(posts.single['to'], 'f_a');
      expect(
        await ask('取消鱼缸岛回复小鳐的委托', ['小鳐'], 'withdraw', 'undo'),
        startsWith('已撤回'),
      );
      final row = (await db.query('island_errands')).single;
      expect(row['result'], contains('阿鲸：岛服确认'));
      expect(row['report'], 'pending');
    },
  );
  test('named errand query should not silently switch from 阿鲸 to 小鳐', () async {
    expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
    expect(await ask('鱼缸岛后天回复小鳐', ['小鳐'], 'defer', 'b'), startsWith('已记下'));
    now = tomorrow;
    await tick();
    expect(posts.single['to'], 'f_a');
    const user = '鱼缸岛回复阿鲸的委托进度怎么样了？';

    final status = await ask(user, [], '委托', 'q');
    expect(status, contains('阿鲸'), reason: status);
    expect(status, contains('岛服确认'));
  });
  test('named errand record retained if a later order was cancelled', () async {
    expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
    now = tomorrow;
    await tick();
    expect(posts.single['to'], 'f_a');
    expect(await ask('鱼缸岛明天回复小鳐', ['小鳐'], 'defer', 'b'), startsWith('已记下'));
    expect(
      await ask('取消鱼缸岛回复小鳐的委托', ['小鳐'], 'withdraw', 'c'),
      startsWith('已撤回'),
    );
    const user = '鱼缸岛回复阿鲸的委托进度怎么样了？';

    final status = await ask(user, [], '委托', 'q');
    expect(status, contains('阿鲸'), reason: status);
  });

  test(
    'pending recipients do not confer authority when mentioned in a message body',
    () async {
      for (final user in [
        '鱼缸岛明天回复小白，告诉她我和阿鲸在码头。',
        '鱼缸岛明天给小白打招呼，阿鲸在码头。',
        '鱼缸岛明天回复小白和阿鲸。',
        '鱼缸岛明天回复阿鲸和小白。',
      ]) {
        expect(await ask(user, ['阿鲸']), isNot(startsWith('已记下')), reason: user);
      }
      expect(await db.query('island_errand_people'), isEmpty);
      expect(posts, isEmpty);
    },
  );
  test(
    'keep the explicitly retained recipient even when names overlap',
    () async {
      friends = [
        {'name': '小鲸', 'fish_id': 'f_a'},
        {'name': '丶小鲸', 'fish_id': 'f_b'},
      ];
      expect(await ask('鱼缸岛明天回复小鲸和丶小鲸', ['小鲸', '丶小鲸']), startsWith('已记下'));
      const request = '鱼缸岛取消回复小鲸的委托，丶小鲸的保留。';
      expect(
        await ask(request, ['小鲸', '丶小鲸'], 'withdraw', 'wrong'),
        isNot(startsWith('已撤回')),
      );
      expect(
        await ask(request, ['小鲸'], 'withdraw', 'right'),
        startsWith('已撤回 1'),
      );
      final open = await db.query(
        'island_errand_people',
        where: "stage='waiting'",
      );
      expect(open.map((r) => r['name']), ['丶小鲸']);
    },
  );
  test(
    'a lookup for a missing recipient never describes an unrelated order',
    () async {
      expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
      expect(await ask('鱼缸岛回复小白的委托进度怎么样了？', [], '委托'), isNot(contains('阿鲸')));
      expect(await ask('鱼缸岛小白的委托怎么样了？', [], '委托'), isNot(contains('阿鲸')));
    },
  );
  test(
    'DSH and AstrBot phone appointments retain both subject and place, and identify the other fish',
    () async {
      meets = [
        for (final (from, to) in [('f_a', 'self'), ('self', 'f_a')])
          {
            'meet_id': 'm_${from}_$to',
            'from': from,
            'to': to,
            'with': '阿鲸',
            'place': 'pier',
            'place_name': '码头',
            'at':
                now.add(const Duration(hours: 1)).millisecondsSinceEpoch ~/
                1000,
            'when_zh': '明天00:59',
            'what': '看日落',
            'state': 'accepted',
          },
      ];
      final page = jsonDecode(await service.queryIsland(nonce, '约定')) as Map;
      final appointments = page['小手机见面'] as List;
      expect(appointments, hasLength(2));
      for (final details in appointments.cast<Map>()) {
        expect(details['who'], '阿鲸');
        expect(details['what'], allOf(contains('码头'), contains('看日落')));
        expect(details['fish_id'], 'f_a');
      }
    },
  );

  test(
    'a mistaken tool selection cannot authorize an owner plan, veto or unsupported relay',
    () async {
      for (final request in [
        '明天不需要回复阿鲸',
        '明天阿鲸会回复我',
        '明天暂缓回复阿鲸',
        '明天我先回复阿鲸',
        '明天回复阿鲸，问她住哪里',
        '明天我会回复阿鲸',
        '明天不可以回复阿鲸',
        '明天不应该回复阿鲸',
        '明天回复阿鲸，告诉她工作地址是山路十二号',
      ]) {
        expect(
          await ask('鱼缸岛$request', ['阿鲸']),
          isNot(startsWith('已记下')),
          reason: request,
        );
      }
      expect(await db.query('island_errands'), isEmpty);
      now = tomorrow;
      await tick();
      expect(posts, isEmpty);
    },
  );

  for (final attend in [true, false]) {
    test(
      'deferred reply preserves weekend intention ($attend), including after restart',
      () async {
        final request = '鱼缸岛明天回复阿鲸，告诉她周末${attend ? '见' : '不见'}。';
        expect(await ask(request, ['阿鲸']), startsWith('已记下'));
        expect(
          (await db.query('island_errands')).single['task'],
          attend ? 'see:weekend' : 'decline:weekend',
        );
        await restart();
        now = tomorrow;
        answer = attend ? '周末就不见面啦。' : '周末见呀。';
        await tick();
        expect(posts, isEmpty);
        expect(prompts.single, contains('周末'));
        expect(prompts.single, isNot(contains('把这句话转给陌生人')));
        now = now.add(const Duration(minutes: 4));
        answer = attend ? '那就周末见啦。' : '这次周末就不见面啦。';
        await tick();
        expect(posts.single['text'], answer);
      },
    );
  }

  test(
    'a replacement DM with identical body after an earlier answer is not the delegated one',
    () async {
      expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
      final person = (await db.query('island_errand_people')).single;
      expect(person['source_stamp'], hasLength(64));
      expect(jsonEncode(person), isNot(contains('把这句话转给陌生人')));
      now = tomorrow;
      beforeAnswer = () async {
        replied.add('f_a');
        renewed = true;
      };
      await tick();
      expect(prompts, hasLength(1));
      expect(posts, isEmpty);
      expect(
        (await db.query('island_errand_people')).single['stage'],
        'failed',
      );
    },
  );

  test(
    'phone limit is durable, scoped and an incoming DM wins against a late refusal',
    () async {
      final sent = now.millisecondsSinceEpoch;
      final response = {
        'ok': false,
        'outcome': 'unanswered',
        'retry_at': sent ~/ 1000 + 3600,
      };
      await service.rememberIslandPhoneCooldown(
        'self',
        'f_a',
        response,
        sentAt: sent,
      );
      await restart();
      expect(await service.islandPhoneCooling('self', 'f_a'), isTrue);
      expect(await service.islandPhoneCooling('other', 'f_a'), isFalse);
      expect(await service.islandPhoneCooling('self', 'f_b'), isFalse);
      final filtered = await service.withoutQueuedReplies('self', nonce, 0, {
        'phone': [
          {'to': 'f_a', 'text': '嗨'},
          {'to': 'f_b', 'text': '你好'},
          {
            'to': 'f_a',
            'answer': {'id': 'm1', 'yes': false},
          },
          {'to': 'f_a', 'cancel_meet': 'm1'},
        ],
      });
      expect((filtered['phone'] as List).map((op) => op['text']), [
        '你好',
        null,
        null,
      ]);
      await clearIslandPhoneCooldown(db, 'self', {'from': _whale}, sent - 1);
      await clearIslandPhoneCooldown(db, 'self', {
        'from': _whale,
        'is_group': true,
      }, sent + 500);
      expect(await service.islandPhoneCooling('self', 'f_a'), isTrue);
      await clearIslandPhoneCooldown(db, 'self', {'from': _whale}, sent + 500);
      await service.rememberIslandPhoneCooldown(
        'self',
        'f_a',
        response,
        sentAt: sent,
      );
      expect(await service.islandPhoneCooling('self', 'f_a'), isFalse);
    },
  );

  test(
    'an existing phone limit postpones a scheduled reply before drafting',
    () async {
      expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
      now = tomorrow;
      await service.rememberIslandPhoneCooldown('self', 'f_a', {
        'outcome': 'unanswered',
        'retry_at': now.millisecondsSinceEpoch ~/ 1000 + 600,
      });
      await tick();
      expect(prompts, isEmpty);
      expect(posts, isEmpty);
      now = now.add(const Duration(minutes: 11));
      await tick();
      expect(posts, hasLength(1));
    },
  );

  test(
    'upgrading an old errand twice never grants permission to reply to another incoming message',
    () async {
      expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
      await db.execute(
        'ALTER TABLE island_errand_people DROP COLUMN source_stamp',
      );
      await db.execute('DROP TABLE island_phone_limits');
      await upgradeIslandErrandSources(db);
      await upgradeIslandErrandSources(db);
      now = tomorrow;
      await tick();
      expect(posts, isEmpty);
      expect(await db.query('island_phone_limits'), isEmpty);
    },
  );

  test('tomorrow is the send day and next weekend is the topic', () async {
    expect(await ask('鱼缸岛明天回复阿鲸，告诉她下周末见。', ['阿鲸']), startsWith('已记下'));
    now = tomorrow;
    answer = '那我们下周末见啦。';
    await tick();
    expect(posts.single['text'], answer);
  });
  test(
    'unanswered outcome with contradictory ok still establishes a cooldown',
    () async {
      expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
      now = tomorrow;
      outcome = 'unanswered';
      ackExtra = {'retry_at': now.millisecondsSinceEpoch ~/ 1000 + 3600};
      await tick();
      expect(await service.islandPhoneCooling('self', 'f_a'), isTrue);
      expect(
        (await db.query('island_errand_people')).single['stage'],
        'unknown',
      );
    },
  );

  for (final intent in {'替我谢谢她': '真的谢谢你呀！', '跟她道个歉': '真是对不起，抱歉呀。'}.entries) {
    test('a specific courtesy is retained: ${intent.key}', () async {
      expect(await ask('鱼缸岛明天回复阿鲸，${intent.key}。', ['阿鲸']), startsWith('已记下'));
      now = tomorrow;
      answer = intent.value;
      await tick();
      expect(posts.single['text'], answer);
    });
  }

  test(
    'a live chat pauses unsent work without using up an attempt or ignoring a withdrawal',
    () async {
      expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
      now = tomorrow;
      var busy = true;
      Future<void> worker() => service.followIslandErrands(
        cancelled: () async => false,
        chatBusy: () async => busy,
      );
      await worker();
      expect(prompts, isEmpty);
      busy = false;
      beforeAnswer = () async {
        busy = true;
      };
      await worker();
      expect(posts, isEmpty);
      final pending = (await db.query('island_errand_people')).single;
      expect(pending['stage'], 'waiting');
      expect(pending['tries'], 0);
      expect(
        await ask('鱼缸岛，暂时不要回复阿鲸，等我通知。', ['阿鲸'], 'withdraw', 'stop'),
        startsWith('已撤回'),
      );
      busy = false;
      await worker();
      expect(posts, isEmpty);
    },
  );

  test(
    'a plain chat pause allows the next worker to recheck and finish once',
    () async {
      expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
      now = tomorrow;
      var busy = false;
      beforeAnswer = () async {
        busy = true;
      };
      await service.followIslandErrands(
        cancelled: () async => false,
        chatBusy: () async => busy,
      );
      expect(posts, isEmpty);
      beforeAnswer = () async {};
      await tick();
      await tick();
      expect(posts, hasLength(1));
    },
  );

  test('a date-limited withdrawal cannot touch another day', () async {
    expect(await ask('鱼缸岛明天回复阿鲸', ['阿鲸']), startsWith('已记下'));
    expect(await ask('鱼缸岛后天回复小鳐', ['小鳐'], 'defer', 'other'), startsWith('已记下'));
    expect(
      await ask('鱼缸岛，明天不用回复了。', [], 'withdraw', 'stop'),
      startsWith('已撤回 1'),
    );
    final waiting = await db.query(
      'island_errand_people',
      where: "stage='waiting'",
    );
    expect(waiting.single['name'], '小鳐');
    now = tomorrow.add(const Duration(days: 1));
    await tick();
    expect(posts.single['to'], 'f_b');
  });
}
