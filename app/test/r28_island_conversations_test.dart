import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime.utc(2026, 12, 28, 4);
  final ts = now.millisecondsSinceEpoch ~/ 1000 - 600;
  const peer = {'fish_id': 'other', 'name': '栗子'};
  const binding = 'current';
  final throwsIsland = throwsA(isA<IslandError>());
  late IslandService service;
  late String nonce;
  late bool stale;
  late Map<String, Map> replies;
  late List<Uri> calls;
  late Future<void> Function()? duringRead;

  Map<String, Object> visit(int n) => {
    'visit_id': 'v_$n', 'state': 'done', 'role': 'guest', 'with': peer,
    'started': ts - 60 * n, 'ended': ts - 60 * n + 30, 'lines': 2,
    'place_name': '栗子的家', 'summary': '一起叠纸船', 'ending': '约好下次再见',
  };
  const mine = {'fish_id': 'self', 'name': '小鲸鱼', 'text': '我来啦'};
  const message = {'from': 'other', 'name': '栗子', 'kind': 'text'};
  const hidden = '不应显示这条原文';
  const rejected = [
    {...message, 'text': hidden, 'refused': '没有送达'},
    {...message, 'text': hidden, 'state': 'draft'},
    {...message, 'text': hidden, 'recalled': true},
    {...message, 'text': hidden, 'role': 'system'},
  ];

  setUp(() async {
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false, version: 13, onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    final store = IslandStore(open: () async => db);
    await store.save('self', {'id': 'self'}, now);
    await store.setEnabled('self', true);
    nonce = binding;
    stale = false;
    duringRead = null;
    calls = [];
    replies = {
      'phone': {
        'on': true,
        'threads': [
          {
            'thread_id': 'dm:a:b', 'kind': 'dm', 'with': [peer], 'unread': 1,
            'messages': [
              {...message, 'msg_id': 1, 'text': '来叠纸船吗？', 'ts': ts, 'state': 'sent'},
              ...rejected,
              {...message, 'thread_id': 'dm:a:c', 'text': hidden},
              {'kind': 'outcome', 'outcome': {'text': hidden}},
              {'from': 'self', 'name': '小鲸鱼', 'text': '好呀', 'ts': (ts + 10) * 1000},
            ],
          },
        ],
        'not_sent': [{'text': hidden}],
      },
      'visits': {'visits': [visit(0)], 'more': false},
      'visits/v_0': {
        'visit': visit(0),
        'dialogue': [
          {...mine, 'seq': 0, 'ts': ts},
          {...peer, 'seq': 1, 'text': '快进来'},
          {'seq': 2, 'kind': 'outcome', 'outcome': {'kind': 'gift', 'from': '栗子', 'text': '小花'}},
        ],
      },
    };
    var modelCalls = 0;
    service = IslandService(
      store: store, clock: () => now,
      readCredential: () async => jsonEncode({'id': 'self', 'token': 'fbo_demo', 'nonce': nonce}),
      writeCredential: (_) async => fail('viewer changed credentials'),
      eraseCredential: () async => fail('viewer erased credentials'),
      decide: ({required lane, required messages, required cancelled, window, fixedHigh = false}) async {
        modelCalls++;
        return <String, dynamic>{};
      },
      recap: (_, _) async {
        modelCalls++;
        return '';
      },
      client: IslandClient(open: () => MockClient((request) async {
        calls.add(request.url);
        expect(request.method, 'GET');
        expect(request.bodyBytes, isEmpty);
        final path = request.url.path.replaceFirst('/town/api/outside/', '');
        expect(replies.containsKey(path), isTrue, reason: path);
        await duringRead?.call();
        return http.Response.bytes(utf8.encode(jsonEncode(replies[path])), 200,
            headers: {if (stale) 'x-town-stale': '1'});
      })),
    );
    addTearDown(() async {
      expect(modelCalls, 0);
      expect(await db.query('island_stories'), isEmpty);
      expect(await db.query('island_turns'), isEmpty);
      expect(await db.query('island_stream'), isEmpty);
    });
  });

  test('phone opens the fetched thread without acknowledging or fetching events', () async {
    final list = await service.browseIslandPhone(binding);
    final item = list.items.single;
    expect(item.title, contains('栗子'));
    expect(item.unread, 1);
    expect(item.subtitle, isNot(contains(hidden)));
    final chat = await item.open();
    expect(chat.partial, isTrue);
    expect(chat.lines.map((m) => m.text), ['来叠纸船吗？', '好呀']);
    expect(chat.lines.map((m) => m.mine), [false, true]);
    expect(chat.lines.first.speaker, '栗子');
    expect(chat.lines.map((m) => m.at), [ts * 1000, (ts + 10) * 1000]);
    expect(chat.lines.any((m) => m.outcome), isFalse);
    expect(calls.single.path, '/town/api/outside/phone');
    expect(calls.single.query, isEmpty);
  });

  test('only opening a visit fetches its dialogue and distinguishes an outcome', () async {
    final list = await service.browseIslandVisits(binding);
    expect(calls.single.path, '/town/api/outside/visits');
    expect(calls.single.queryParameters, {'limit': '10'});
    final chat = await list.items.single.open();
    expect(calls.last.path, '/town/api/outside/visits/v_0');
    expect(calls, hasLength(2));
    expect(chat.summary, '一起叠纸船');
    expect(chat.ending, '约好下次再见');
    expect(chat.partial, isFalse);
    expect(chat.lines.map((m) => m.outcome), [false, false, true]);
    expect(chat.lines.first.mine, isTrue);
    expect(chat.lines.last.text, contains('小花'));
  });

  test('a partial visit does not attribute refused or unrelated speech', () async {
    replies['visits/v_0']!['dialogue'] = [
      mine, ...rejected, {...peer, 'text': hidden, 'visit_id': 'v_1'},
    ];
    final list = await service.browseIslandVisits(binding);
    final chat = await list.items.single.open();
    expect(chat.partial, isTrue);
    expect(chat.lines.single.text, '我来啦');
  });

  test('visit pages carry seconds, merge once and stop on a repeated window', () async {
    replies['visits'] = {'visits': List.generate(10, visit)};
    final first = await service.browseIslandVisits(binding);
    expect(first.hasMore, isTrue);
    replies['visits'] = {'visits': [visit(9), visit(10)], 'more': true};
    final second = await first.earlier();
    expect(calls.last.queryParameters['before'], '${ts - 9 * 60}');
    expect(second.items, hasLength(11));
    expect(second.hasMore, isTrue);
    final repeated = await second.earlier();
    expect(repeated.items, hasLength(11));
    expect(repeated.hasMore, isFalse);
    expect(calls, hasLength(3));
  });

  test('stale or foreign responses and mismatched visit IDs cannot supply a chat', () async {
    stale = true;
    await expectLater(service.browseIslandPhone(binding), throwsIsland);
    stale = false;
    replies['phone']!['fish_id'] = 'another';
    await expectLater(service.browseIslandPhone(binding), throwsIsland);
    final page = await service.browseIslandVisits(binding);
    replies['visits/v_0']!['visit'] = visit(1);
    await expectLater(page.items.single.open(), throwsIsland);
  });

  test('re-enabling a fish invalidates already fetched private messages', () async {
    final page = await service.browseIslandPhone(binding);
    await service.store.setEnabled('self', false);
    await service.store.setEnabled('self', true);
    expect(await page.isCurrent(), isFalse);
    await expectLater(page.items.single.open(), throwsIsland);
    expect(calls, hasLength(1));
  });

  test('rebinding while a visit is loading discards its response', () async {
    final page = await service.browseIslandVisits(binding);
    duringRead = () async { nonce = 'different'; };
    await expectLater(page.items.single.open(), throwsIsland);
    expect(await page.isCurrent(), isFalse);
  });
}
