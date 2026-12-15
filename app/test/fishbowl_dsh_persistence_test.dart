import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/dsh_events.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const api = 'https://api.fishbowltown.com/town/api/outside/';
  const n = 'offline-binding';
  final requests = <http.Request>[];
  late Database db;
  late DshCallback host;
  late String key;
  late IslandStore store;
  late Map<String, dynamic> response;
  late IslandService service;
  Future<bool> live() async => false;
  Future<Map> emit(String method, Map<String, dynamic> fields) async =>
      (await host(method, {'__key': key, ...fields}, live)) as Map;
  Future<Map> fetch(
    String path, {
    Map? body,
    String? base,
    bool auth = true,
    String? turn,
  }) => emit('fetch', {
    'url': '${base ?? api}$path',
    'credential': auth,
    'method': body == null ? 'GET' : 'POST',
    'headers': {'content-type': 'application/json'},
    if (body != null) 'body': base64Encode(utf8.encode(jsonEncode(body))),
    if (turn != null) 'context': {'turnId': turn},
  });
  Future<Map> expand(Map result) async {
    final blob = <int>[];
    while (true) {
      blob.addAll(base64Decode(result['body']));
      if (result['stream'] == null) break;
      result = await emit('fetchChunk', {'stream': result['stream']});
    }
    return jsonDecode(utf8.decode(blob));
  }

  IslandService create() => IslandService(
    client: IslandClient(
      open: () => MockClient((r) async {
        requests.add(r);
        return http.Response.bytes(utf8.encode(jsonEncode(response)), 200);
      }),
    ),
    store: store,
    readCredential: () async =>
        jsonEncode({'nonce': n, 'id': 'self', 'token': 'fbo_synthetic'}),
    writeCredential: (_) async {},
    eraseCredential: () async {},
    dshTransport: DshTestTransport(
      dispatch: (k, method, data, callback) async {
        if (method == 'setMode' || method == 'invoke') {
          key = k;
          host = callback;
        }
        if (method == 'invoke') {
          final result = await fetch(
            'phone',
            body: {'to': 'f9', 'text': 'unauthorized'},
          );
          expect(result['status'], 409);
          return {'text': 'rejected'};
        }
        return {};
      },
    ),
  );
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    store = IslandStore(open: () async => db);
    requests.clear();
    response = {};
    await store.save('self', {'id': 'self'}, DateTime.now());
    await store.setEnabled('self', true);
    await store.autonomy('self', true);
    service = create();
    await service.dshBackground(n, 'active', cancelled: live);
  });
  test(
    'a large page crosses heartbeats; crash before JS acknowledgement replays locally, only once',
    () async {
      response = {
        'items': [
          {
            'id': 123,
            'kind': 'new_event',
            'data': {'field': '鲸' * 90000},
          },
        ],
        'next': 123,
      };
      final head = await fetch('events');
      expect(head['stream'], isNotNull);
      await service.dshBackground(n, 'active', cancelled: live);
      expect(await expand(head), response);
      expect((await db.query('island_stream')).single['cursor'], '123');
      expect(await db.query('island_dsh_pages'), hasLength(1));
      service = create();
      await service.dshBackground(n, 'sync', cancelled: live);
      expect(await expand(await fetch('events')), response);
      expect(requests, hasLength(1));
      await emit('eventsCommitted', {'cursor': 123});
      expect(await db.query('island_dsh_pages'), isEmpty);
      response = {'items': [], 'next': 124};
      await fetch('events');
      expect(requests, hasLength(2));
      expect(requests.last.url.queryParameters['after'], '123');
    },
  );
  test(
    'API credentials never reach album or arbitrary URLs and redirects remain disabled',
    () async {
      await fetch(
        'al_0123456789abcdef/thumb',
        base: 'https://fishbowltown.com/town/api/album/',
      );
      expect(requests.single.headers['authorization'], isNull);
      expect(requests.single.followRedirects, isFalse);
      for (final url in [
        'http://fishbowltown.com/town/api/outside/',
        'https://user@api.fishbowltown.com/town/api/outside/',
        'https://example.invalid/town/api/outside/',
        'https://fishbowltown.com:4555/town/api/outside/',
      ]) {
        await expectLater(
          fetch('status', base: url),
          throwsA(isA<IslandError>()),
        );
      }
      expect(requests, hasLength(1));
    },
  );
  test(
    'a read tool cannot issue a write even when other tools were granted writes',
    () async {
      final verdict = await service.dshInvoke(
        n,
        'fishbowl_isle_look',
        {'topic': '我的'},
        messageId: 'm',
        effectId: 'read1',
        cancelled: live,
      );
      expect(verdict['submitted'], isFalse);
      expect(verdict['status'], 'blocked');
      expect(requests, isEmpty);
    },
  );
  test('the official runner can present long district replies', () async {
    response = {
      'turns': [
        {
          'turn_id': 't',
          'kind': 'agency',
          'packet': {
            'messages': [
              {'role': 'user', 'content': '查看本区和各区。'},
            ],
          },
        },
      ],
    };
    await expand(await fetch('turns'));
    for (final topic in ['本区', '各区']) {
      for (final size in [1500, 1501, 1757]) {
        final source = '区域资料${"海" * (size - 4)}';
        response = {'ok': true, 'text': source};
        final result = await expand(
          await fetch(
            'isle/read',
            turn: 't',
            body: {
              'turn': 't',
              'read': {'do': 'look', 'topic': topic, 'division': size},
            },
          ),
        );
        expect(result['text'], source, reason: '$topic/$size');
      }
    }
    expect(
      requests.where((r) => r.url.path.endsWith('isle/read')),
      hasLength(6),
    );
  });
  test(
    'literary chapters resume locally and preserve the nonliterary packet',
    () async {
      final full = '海' * 1500 + '星' * 1550;
      final original = {
        '小说': {'正文': full},
        '价格': 3,
        '消息': '再见',
      };
      response = {
        'turns': [
          {
            'turn_id': 't',
            'kind': 'agency',
            'packet': {
              'messages': [
                {'role': 'user', 'content': '【情况】${jsonEncode(original)}'},
              ],
            },
          },
        ],
      };
      final page = await expand(await fetch('turns'));
      final content =
          page['turns'][0]['packet']['messages'][0]['content'] as String;
      expect('海'.allMatches(content), hasLength(1500));
      expect(content, contains('再见'));
      expect(content, contains('续读'));
      final next = await expand(
        await fetch(
          'isle/read',
          turn: 't',
          body: {
            'turn': 't',
            'read': {'topic': '续读', 'part': 1},
          },
        ),
      );
      expect('星'.allMatches(next['text']), hasLength(1500));
      expect(requests, hasLength(1));
      expect(
        (await db.query('island_receiver_state')).single['stats'],
        contains('reading'),
      );
    },
  );
}
