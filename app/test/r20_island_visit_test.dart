import 'dart:convert';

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
  final now = DateTime.utc(2026, 12, 26, 8);
  final ts = now.millisecondsSinceEpoch ~/ 1000;
  const visit = {
    'state': 'done', 'visit_id': 'v_1', 'summary': '在书铺挑到一张花瓣书签。',
    'with': {'fish_id': 'peer', 'name': '栗子'},
  };
  const own = {'fish_id': 'self', 'text': '喜欢这片红叶。'};
  const other = {'fish_id': 'peer', 'text': '这片红叶怎么样？'};
  late Database db;
  late IslandService service;
  late List<Map> events;
  late List<String> requests;
  late int page;

  Map event(int n, [Map fields = const {}]) => {
    'id': n, 'kind': 'visit', 'ts': ts - 60 + n, 'data': {...visit, ...fields},
  };
  Future<void> sync(List<Map> items) async {
    events = items;
    await service.syncEventsOnce(alsoReceipts: false);
  }
  Future<Map> only(String table) async => (await db.query(table)).single;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false, version: 13,
            onCreate: (db, _) => IslandStore.create(db)));
    addTearDown(db.close);
    final store = IslandStore(open: () async => db);
    await store.save('self', {'id': 'self'}, now);
    await store.setEnabled('self', true);
    requests = [];
    page = 0;
    service = IslandService(
      store: store, clock: () => now,
      readCredential: () async =>
          jsonEncode({'id': 'self', 'token': 'fbo_demo', 'nonce': 'bound'}),
      writeCredential: (_) async {}, eraseCredential: () async {},
      client: IslandClient(open: () => MockClient((request) async {
        expect(request.method, 'GET');
        final path = request.url.pathSegments.last;
        requests.add(path);
        if (path != 'events') return http.Response('{"error":"TOWN_NOT_FOUND"}', 404);
        return http.Response.bytes(utf8.encode(jsonEncode({
          'items': events, 'next': 'after_${++page}',
        })), 200);
      })),
    );
  });

  test('a draft, rejection or unrelated transcript never proves speech or silence', () {
    for (final flag in [
      {'sent': false}, {'delivered': false}, {'pending': true}, {'recalled': true},
      {'state': 'queued'}, {'state': 'sending'}, {'state': 'cancelled'},
      {'state': 'draft'}, {'status': 'failed'}, {'visit_id': 'v_2'},
    ]) {
      expect(IslandVisitSpeech.fromDialogue('self', visit, [
        other, {...own, ...flag},
      ], full: true), IslandVisitSpeech.unknown, reason: '$flag');
    }
    expect(IslandVisitSpeech.fromDialogue('self', visit, [
      {...own, 'state': 'draft'}, {...own, 'state': 'sent'},
    ]), IslandVisitSpeech.spoke);
  });

  test('a later inline transcript corrects the same visit without copying the text', () async {
    await sync([event(1, {'dialogue': [{...own, 'sent': false}]})]);
    final original = await only('island_stories');
    expect(original['detail'], startsWith(IslandVisitSpeech.unknown.label));
    await sync([event(2, {'summary': '替换摘要', 'dialogue': [other, own]})]);
    final after = await only('island_stories');
    expect(after['detail'], IslandVisitSpeech.spoke.describe(visit['summary'] as String));
    expect(after['at'], original['at']);
    expect((await only('receipts'))['detail'], after['detail']);
    await sync([event(3, {'lines': 1, 'dialogue': [other]})]);
    expect(await only('island_stories'), after);
    expect(requests, ['events', 'v_1', 'events', 'events']);
  });

  test('a complete peer-only replay in the same batch needs no extra request', () async {
    await sync([event(1), event(2, {'lines': 1, 'dialogue': [other]})]);
    expect(requests, ['events']);
    expect((await only('island_stories'))['detail'], startsWith(IslandVisitSpeech.silent.label));
  });

  for (final marker in ['shared', 'memory']) {
    test('a resolved receipt never reopens a story marked $marker', () async {
      await sync([event(1)]);
      await db.update('island_stories', {marker: 1});
      final before = await only('island_stories');
      await sync([event(2, {'dialogue': [own]})]);
      expect((await only('receipts'))['detail'], startsWith(IslandVisitSpeech.spoke.label));
      expect(await only('island_stories'), before);
    });
  }
}
