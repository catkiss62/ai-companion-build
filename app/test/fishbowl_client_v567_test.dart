import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Database db;
  late IslandService service;
  late IslandClient client;
  late IslandStore store;
  late Future<http.Response> Function(http.Request) handle;
  final sent = <http.Request>[];
  const album = 'al_0123456789abcdef';
  const token = 'fbo_fixture';
  const nonce = 'bound';
  final source = jsonEncode({'nonce': nonce, 'id': 'self', 'token': token});
  http.Response response(
    Object data, {
    int status = 200,
    Map<String, String>? headers,
  }) => http.Response.bytes(
    utf8.encode(jsonEncode(data)),
    status,
    headers: headers ?? const {},
  );
  setUp(() async {
    sent.clear();
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 6,
        onCreate: (db, v) => IslandStore.create(db),
      ),
    );
    await db.insert('fish', {
      'id': 'self',
      'status': '{}',
      'synced': 0,
      'enabled': 1,
      'autonomous': 1,
    });
    handle = (r) async {
      switch (r.url.pathSegments.last) {
        case 'status':
          return response({'fish_id': 'self', 'outside_state': 'in_town'});
        case 'settings':
          return response({
            'settings': {'paused': false},
          });
        case 'bonds':
          return response({
            'friends': [
              {'name': '浅浅', 'fish_id': 'one'},
              {'name': '丶浅浅', 'fish_id': 'two'},
            ],
          });
        case 'phone':
          return response({'ok': true, 'outcome': 'sent'});
        case 'jingyu':
          return r.method == 'GET'
              ? response({'text': '动态号: j_abc\n可以认识：小圆子、老莫。'})
              : response({
                  'ok': true,
                  'receipts': [
                    {'ok': true, 'do': 'like'},
                  ],
                });
        default:
          return response({'ok': true});
      }
    };
    client = IslandClient(
      open: () => MockClient((req) async {
        sent.add(req);
        return handle(req);
      }),
    );
    store = IslandStore(open: () async => db);
    service = IslandService(
      client: client,
      store: store,
      readCredential: () async => source,
      writeCredential: (s) async {},
      eraseCredential: () async {},
    );
  });
  tearDown(() async {
    await db.close();
  });

  test('agency asks once and exact walk posts to fixed ref', () async {
    await client.requestAgency(token);
    expect(sent.single.url.path, '/town/api/outside/agency');
    expect(sent.single.body, '{}');
    await client.walk(token, '镜湖', 'walk_1');
    expect(sent.last.url.path, '/town/api/outside/isle/act');
    expect(jsonDecode(sent.last.body), {
      'ref': 'walk_1',
      'world': {'do': 'walk', 'to': '镜湖'},
    });
    expect(
      () => client.walk(token, '湖', '../../share'),
      throwsA(isA<IslandError>()),
    );
  });

  test('check active island separately from old status prose', () {
    final detail = islandStatus({
      'fish_id': 'self',
      'outside_state': 'in_town',
      'now_line': '在家歇着，没在镇上哪个地方',
      'isle': {'open': true, 'here': true, 'hint': '在岛上'},
    });
    expect(detail['now'], '在鱼缸岛上');
    expect(detail['isleHere'], true);
    expect(detail['isleOpen'], true);
    expect(islandStatus({'fish_id': 'self'})['isleHere'], isNull);
    expect(
      islandStatus({
        'fish_id': 'self',
        'isle': {'here': false},
      })['isleHere'],
      false,
    );
    expect(
      islandReceipt({
        'receipt_id': 1,
        'ts': 1794012345.2,
        'facts': '到达镜湖',
        'ok': true,
        'state': 'done',
      }, 'self')?['detail'],
      '到达镜湖',
    );
  });

  test('agency cooldown honors server duration even for HTTP 200', () async {
    for (final status in [429, 200]) {
      handle = (r) async => response(
        {'ok': false, 'code': 'rate_limited', 'retry_after': 13.2},
        status: status,
        headers: {'Retry-After': '90'},
      );
      await expectLater(
        client.requestAgency(token),
        throwsA(
          isA<IslandError>()
              .having((e) => e.retryAfter, 'retry', const Duration(seconds: 90))
              .having((e) => e.code, 'code', 'rate_limited'),
        ),
      );
    }
    handle = (r) async =>
        http.Response('gateway', 503, headers: {'Retry-After': '4'});
    await expectLater(
      client.requestAgency(token),
      throwsA(
        isA<IslandError>().having(
          (e) => e.retryAfter,
          'retry',
          const Duration(seconds: 4),
        ),
      ),
    );
    handle = (r) async =>
        response({'error': 'TOWN_OUTSIDE_TURN_CLOSED'}, status: 409);
    expect(
      await client.answer(token, 'id_1', {
        'hello': 'world',
      }, const Duration(seconds: 1)),
      {'closed': true},
    );
  });
  test(
    'map page retains official filters, captions, and pagination while ignoring write keys',
    () async {
      handle = (r) async => response({
        'text': '星海',
        'pics': [
          {'alt': '鲸尾形剧院', 'url': 'https://private.test/picture'},
        ],
        'next': 3,
      });
      final text = await service.queryIsland(
        nonce,
        '地图',
        near: '镜湖',
        filters: {
          'page': 2,
          'more': {'max_coin': 100},
          'do': 'shop',
          'order': {},
          'token': 'abc',
        },
      );
      expect(jsonDecode(sent.single.body)['read'], {
        'topic': '地图',
        'near': '镜湖',
        'page': 2,
        'max_coin': 100,
      });
      expect(text, contains('鲸尾形剧院'));
      expect(text, contains('3'));
      expect(text, isNot(contains('https')));
      await client.turnLook(
        token,
        'ot_1',
        '店',
        filters: {
          'kind': '书店',
          'page': 2,
          'do': 'borrow',
          'world': {'foo': 1},
        },
      );
      expect(jsonDecode(sent.last.body), {
        'turn': 'ot_1',
        'read': {'do': 'look', 'topic': '店', 'kind': '书店', 'page': 2},
      });
    },
  );
  test('private histories are scoped to account and fixed endpoints', () async {
    handle = (r) async => response({
      'fish_id': 'self',
      'visit': {'visit_id': 'visit_34'},
      'dialogue': [
        {
          'text': '今天在书店',
          'url': 'https://example.invalid',
          'api_key': 'hidden',
        },
      ],
    });
    final history = await service.queryIsland(
      nonce,
      '串门',
      filters: {'visit_id': 'visit_34'},
    );
    expect(sent.last.url.path, endsWith('/visits/visit_34'));
    expect(history, contains('今天在书店'));
    expect(history, isNot(contains('hidden')));
    expect(history, isNot(contains('example.invalid')));
    await expectLater(
      service.queryIsland(nonce, '串门', filters: {'visit_id': '../other'}),
      throwsA(isA<IslandError>()),
    );
    handle = (r) async => response({'fish_id': 'other', 'text': 'other'});
    await expectLater(
      service.queryIsland(nonce, '鲸遇'),
      throwsA(isA<IslandError>()),
    );
    await store.setEnabled('self', false);
    await expectLater(
      service.queryIsland(nonce, '私信'),
      throwsA(isA<IslandError>()),
    );
    expect(sent, hasLength(2));
  });
  test(
    'album fetch never uses owner credentials, redirects, arbitrary hosts or non-images',
    () async {
      handle = (r) async => http.Response.bytes(
        [1, 2],
        200,
        headers: {'Content-Type': 'image/png'},
      );
      expect(await client.albumFile(album), [1, 2]);
      final req = sent.single;
      expect(
        req.url.toString(),
        'https://fishbowltown.com/town/api/album/$album/file',
      );
      expect(req.headers['authorization'], isNull);
      expect(req.followRedirects, false);
      await expectLater(
        client.albumFile('../$album'),
        throwsA(isA<IslandError>()),
      );
      handle = (r) async => http.Response('wrong type', 200);
      await expectLater(client.albumFile(album), throwsA(isA<IslandError>()));
      handle = (r) async => http.Response(
        '',
        302,
        headers: {'location': 'https://example.invalid'},
      );
      await expectLater(client.albumFile(album), throwsA(isA<IslandError>()));
      expect(sent, hasLength(3));
    },
  );
  test('negative media response is not a transport retry', () async {
    handle = (r) async =>
        response({'ok': false, 'code': 'no_funds'}, status: 422);
    final result = await client.orderMedia(token, 'photo', {'ref': 'x'});
    expect(result['code'], 'no_funds');
    expect(
      () => client.orderMedia(token, '../phone', {}),
      throwsA(isA<IslandError>()),
    );
    handle = (r) async =>
        response({'ok': false, 'code': 'failure'}, status: 502);
    await expectLater(
      client.orderMedia(token, 'song', {}),
      throwsA(isA<IslandError>()),
    );
    expect(sent, hasLength(2));
  });
  Future<String> social(
    String kind,
    String user,
    Map args, {
    String mid = 'message',
  }) => service.islandSocial(
    nonce,
    kind,
    args,
    mid,
    userText: user,
    cancelled: () async => false,
  );
  test(
    'concurrent like uses only live post and one submission per message',
    () async {
      final results = await Future.wait([
        for (var i = 0; i < 2; i++)
          social('like', '帮我给这条鲸遇点赞', {'post': 'j_abc'}),
      ]);
      expect(results.join(), contains('已提交'));
      expect(
        sent.where((r) => r.method == 'POST' && r.url.path.endsWith('/jingyu')),
        hasLength(1),
      );
      expect(
        (await db.query('island_social_sends')).single['result'],
        contains('已提交'),
      );
      expect(
        await social('like', '给这条鲸遇点赞', {'post': 'not_here'}, mid: 'other'),
        contains('没在'),
      );
      expect(
        await social('like', '别给这条动态点赞', {'post': 'j_abc'}, mid: 'no'),
        contains('没有确认'),
      );
      expect(
        await social('post', '鲸遇发个动态', {
          'text': '新朋友',
          'photo': 'new',
        }, mid: 'public'),
        isNot(contains('已提交')),
      );
      expect(
        sent.where((r) => r.method == 'POST' && r.url.path.endsWith('/jingyu')),
        hasLength(1),
      );
    },
  );
  test('exact private friend IDs and no resending after timeout', () async {
    final original = handle;
    handle = (r) async {
      if (r.method == 'POST' && r.url.path.endsWith('/phone')) {
        throw http.ClientException('uncertain');
      }
      return original(r);
    };
    for (var i = 0; i < 2; i++) {
      final outcome = await social('phone', '发私信给丶浅浅', {
        'to': '丶浅浅',
        'text': '有空一起去看日落吧',
      });
      expect(outcome, contains('不重复发送'));
    }
    final phone = sent.where((r) => r.url.path.endsWith('/phone')).single;
    expect(jsonDecode(phone.body), {'to': 'two', 'text': '有空一起去看日落吧'});
    final logs = await db.query('island_social_sends');
    expect(jsonEncode(logs), isNot(contains('日落')));
  });
  test('an invitation refusal is distinct from a successful text', () async {
    final original = handle;
    handle = (r) async => r.url.path.endsWith('/phone')
        ? response({'ok': true, 'outcome': 'sent:old_quiet'})
        : original(r);
    final result = await social('meet', '约浅浅去镜湖一起散步', {
      'to': '浅浅',
      'text': '一起去散步吧',
      'place': '镜湖',
      'in_hours': 2,
    });
    expect(result, contains('没有约成'));
    expect(jsonDecode(sent.last.body)['to'], 'one');
    expect(jsonDecode(sent.last.body)['meet']['in_hours'], 2);
  });

  test(
    'official feed text preserves distinct IDs and names for targeted likes',
    () async {
      final original = handle;
      handle = (r) async => r.method == 'GET' && r.url.path.endsWith('/jingyu')
          ? response({'text': '动态：丶小栗 今天的栗子热饭铺（m123）\n动态：小栗 晚安（m321）'})
          : original(r);
      expect(
        await social('like', '给小栗最新的鲸遇动态点个赞', {'to': '小栗'}),
        contains('已提交'),
      );
      expect(jsonDecode(sent.last.body)['jy'].single['post'], 'm321');
      final before = sent.length;
      expect(
        await social('like', '我想看看谁点赞了这条动态', {'post': 'm123'}, mid: '2'),
        contains('没有确认'),
      );
      expect(sent.length, before);
    },
  );

  test(
    'disabling autonomy during target lookup cancels the outgoing social send',
    () async {
      final original = handle;
      handle = (r) async {
        if (r.method == 'GET' && r.url.path.endsWith('/jingyu')) {
          await store.autonomy('self', false);
        }
        return original(r);
      };
      expect(
        await social('like', '帮我给这个鲸遇动态点个赞', {'post': 'j_abc'}),
        contains('未发送'),
      );
      expect(
        sent.where((r) => r.method == 'POST' && r.url.path.endsWith('/jingyu')),
        isEmpty,
      );
    },
  );
}
