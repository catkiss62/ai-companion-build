import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late IslandService service;
  late Database db;
  final start = DateTime.utc(2026, 12, 13, 7);
  late DateTime now;
  final ts = start.millisecondsSinceEpoch ~/ 1000;
  const peer = {'name': '栗子', 'fish_id': 'other'};
  const third = {'name': '阿山', 'fish_id': 'third'};
  const summary = '在新开的书铺见了面，话题是红色花瓣书签。';
  const visit = {
    'state': 'done',
    'visit_id': 'v_1',
    'with': peer,
    'summary': summary,
  };
  const dialogue = [
    {...peer, 'text': '一起折纸吧。', 'seq': 0},
    {
      'kind': 'outcome',
      'outcome': {'fish_id': 'self', 'text': '订单内容'},
    },
    {...third, 'text': '我会折千纸鹤。', 'seq': 2},
  ];
  late List<Map> events;
  late Map<String, Map> replies;
  late List<String> requests;
  late String binding;
  late Future<void> Function(String)? before;
  Map event(Map data, [int id = 1]) => {
    'id': id,
    'kind': 'visit',
    'ts': ts,
    'data': data,
  };
  Future<void> sync() => service.syncEventsOnce(alsoReceipts: false);
  Future<String> story() async =>
      (await db.query('island_stories')).single['detail'] as String;
  Future<List<Map>> resolve(String target) =>
      service.islandVisitContacts('self', 'fbo_demo', target);
  setUp(() async {
    now = start;
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 13,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    final store = IslandStore(open: () async => db);
    await store.save('self', {'id': 'self'}, now);
    await store.setEnabled('self', true);
    binding = 'bound';
    before = null;
    requests = [];
    events = [event(visit)];
    replies = {
      'visits': {
        'visits': [visit],
      },
      'v_1': {
        'visit': {...visit, 'lines': 2},
        'dialogue': dialogue,
      },
      'record': {'fish_id': 'self', 'recent': []},
    };
    service = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'id': 'self', 'token': 'fbo_demo', 'nonce': binding}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        open: () => MockClient((request) async {
          expect(request.method, 'GET');
          final path = request.url.pathSegments.last;
          requests.add(path);
          await before?.call(path);
          final page = path == 'events'
              ? {'items': events, 'next': 'after_1'}
              : replies[path];
          return page == null
              ? http.Response('{"error":"TOWN_NOT_FOUND"}', 404)
              : http.Response.bytes(utf8.encode(jsonEncode(page)), 200);
        }),
      ),
    );
  });

  test(
    'speaker IDs distinguish introductions, even with missing and duplicate names',
    () async {
      before = (path) async {
        if (path == 'v_1') {
          expect((await db.query('island_stream')).single['cursor'], 'after_1');
          expect(await story(), startsWith(IslandVisitSpeech.unknown.label));
        }
      };
      await sync();
      expect(requests, ['events', 'v_1']);
      final detail = await story();
      expect(detail, startsWith(IslandVisitSpeech.silent.label));
      expect(detail, contains('花瓣书签'));
      expect(detail, isNot(contains('折纸')));
      final item = (await db.query('island_stories')).single;
      final fact = IslandStory('self', binding, item, 1, 1, '');
      expect(fact.acceptsWording('我跟阿山打了个招呼。'), isFalse);
      expect(fact.acceptsWording('阿山跟我打了个招呼。'), isTrue);
      expect(fact.acceptsWording('我回了家，翻出一本书。'), isTrue);
      expect((await db.query('receipts')).single['detail'], detail);
      now = now.add(const Duration(minutes: 2));
      await sync();
      expect(requests, ['events', 'v_1', 'events']);
      final app = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(app.closeForTesting);
      await IslandStories(app, service: service).remember();
      final m = (await (await app.database).query(
        'memory_items',
        where: "source LIKE 'fishbowl:%'",
      )).single;
      expect(m['content'], contains(IslandVisitSpeech.silent.label));
      expect(m['content'], isNot(contains('订单内容')));
    },
  );
  test(
    'a real inline utterance needs no network and a quote is not archived',
    () async {
      events = [
        event({
          ...visit,
          'dialogue': [
            ...dialogue,
            {'fish_id': 'self', 'name': '栗子', 'line': '实测短句'},
          ],
        }),
      ];
      await sync();
      expect(requests, ['events']);
      expect(await story(), startsWith(IslandVisitSpeech.spoke.label));
      expect(await story(), isNot(contains('实测短句')));
    },
  );
  test(
    'unidentified inline lines are checked by visit id and opaque speaker id',
    () async {
      events = [
        event({
          ...visit,
          'dialogue': [
            {'name': '栗子', 'line': '来访'},
          ],
        }),
      ];
      replies['v_1'] = {
        'visit': visit,
        'dialogue': [
          {'name': '栗子', 'text': '来访', 'fish_id': 'self'},
        ],
      };
      await sync();
      expect(await story(), startsWith(IslandVisitSpeech.spoke.label));
    },
  );
  for (final mode in [
    'names',
    'incomplete',
    'truncated',
    'other peer',
    'other account',
    'changed binding',
    'wrong visit',
    'failed',
    'missing',
    'stale',
  ]) {
    test('no inference from $mode', () async {
      final page = replies['v_1']!;
      switch (mode) {
        case 'names':
          page['dialogue'] = [
            {'name': '我', 'role': 'guest', 'text': '你好'},
          ];
        case 'truncated':
          page['more'] = true;
        case 'other peer':
          page['visit'] = {...visit, 'with': third};
        case 'incomplete':
          page['dialogue'] = [dialogue.first];
        case 'other account':
          page['fish_id'] = 'foreign';
        case 'changed binding':
          before = (path) async {
            if (path == 'v_1') binding = 'new';
          };
        case 'wrong visit':
          page['visit'] = {...visit, 'visit_id': 'wrong'};
        case 'failed':
          page['visit'] = {...visit, 'state': 'refused'};
        case 'missing':
          replies.remove('v_1');
        case 'stale':
          page['stale'] = true;
      }
      await sync();
      expect(await story(), startsWith(IslandVisitSpeech.unknown.label));
      expect((await db.query('island_stream')).single['cursor'], 'after_1');
    });
  }
  test('no visit reads for a pending or declined invitation', () async {
    events = [
      event({...visit, 'state': 'not_home'}),
      event({...visit, 'state': 'knocking', 'visit_id': 'v_2'}, 2),
    ];
    await sync();
    expect(requests, ['events']);
    expect(await db.query('island_stories'), isEmpty);
  });

  test(
    'real partners can be located without parsing free text or a made-up ID',
    () async {
      expect(await resolve('栗子'), [peer]);
      expect(requests, ['visits']);
      expect(await resolve('third'), [third]);
      expect(requests, ['visits', 'visits', 'v_1']);
      expect(await resolve('红色花瓣书签'), isEmpty);
      expect(await resolve('self'), isEmpty);
      expect(await resolve('订单内容'), isEmpty);
    },
  );
  test(
    'same names keep their ambiguity, declined visits never imply friendship',
    () async {
      replies['visits'] = {
        'visits': [
          visit,
          {
            ...visit,
            'visit_id': 'v_2',
            'with': {...peer, 'fish_id': 'other2'},
          },
          {
            ...visit,
            'state': 'not_home',
            'visit_id': 'v_3',
            'with': {'fish_id': 'stranger', 'name': '栗子'},
          },
        ],
      };
      expect((await resolve('栗子')).map((p) => p['fish_id']), [
        'other',
        'other2',
      ]);
    },
  );
  test(
    'prefer a completed game with real players over names found in summaries',
    () async {
      replies['visits'] = {'visits': []};
      replies['record'] = {
        'fish_id': 'self',
        'recent': [
          {
            'game_id': 'g_2',
            'players': [peer],
          },
          {
            'game_id': 'g_1',
            'ended': ts,
            'players': [third],
            'summary': '栗子帮忙了',
          },
        ],
      };
      expect(await resolve('阿山'), [third]);
      expect(await resolve('栗子'), isEmpty);
    },
  );
  test(
    'contacts are not reused after a binding change or when from a different account',
    () async {
      replies['visits']!['fish_id'] = 'foreign';
      expect(await resolve('栗子'), isEmpty);
      replies['visits']!.remove('fish_id');
      before = (path) async {
        if (path == 'visits') binding = 'new';
      };
      expect(await resolve('栗子'), isEmpty);
    },
  );

  test('a batch respects the transcript budget and keeps each visit', () async {
    events = [
      for (var i = 1; i <= 6; i++) event({...visit, 'visit_id': 'v_$i'}, i),
    ];
    await sync();
    expect(requests, ['events', 'v_6', 'v_5', 'v_4']);
    expect(await db.query('island_stories'), hasLength(6));
  });
  test(
    'partial attendance and quoted names cannot authorize sending',
    () async {
      replies['visits'] = {
        'visits': [
          {
            ...visit,
            'participants': [
              {...third, 'attended': false},
            ],
          },
        ],
      };
      replies['v_1'] = {
        'visit': visit,
        'dialogue': [
          {...third, 'kind': 'outcome', 'text': '旁观'},
          {...peer, 'text': '给阿山也带个好'},
        ],
      };
      expect(await resolve('阿山'), isEmpty);
    },
  );
}
