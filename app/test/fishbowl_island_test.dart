import 'dart:async';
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
  late IslandStore store;
  final calls = <String>[];
  final facts = <Map<String, Object?>>[];
  String? credential;
  var now = DateTime.utc(2026, 12, 13, 16, 1);
  var offline = false;
  var mismatched = false;
  var hidden = false;
  var billingMissing = false;
  Completer<void>? receiptsGate;
  Completer<void>? entered;
  Future<http.Response> mock(http.Request req) async {
    expect(req.method, req.url.path.endsWith('/isle/look') ? 'POST' : 'GET');
    expect(req.followRedirects, isFalse);
    expect(req.url.host, anyOf('api.fishbowltown.com', 'fishbowltown.com'));
    final kind = req.url.pathSegments.last;
    calls.add(kind);
    if (offline) throw http.ClientException('offline');
    final token = req.headers['Authorization'];
    if (token == 'Bearer fbo_bad') return http.Response('fbo_bad', 401);
    final id = mismatched ? 'other' : token == 'Bearer fbo_test2' ? 'f2' : 'f1';
    final ts = now.millisecondsSinceEpoch / 1000;
    Object data;
    switch (kind) {
      case 'status':
        data = {'fish_id': id, 'town_name': '丶浅浅', 'outside_state': 'paused', 'piggy_yuan': '1.00',
          'today_town_spend_yuan': '0.0004'};
        break;
      case 'receipts':
        entered?.complete();
        await receiptsGate?.future;
        data = {'receipts': hidden ? [] : [
          for (final state in ['done', 'refused', 'queued'])
            {'receipt_id': state, 'ts': ts, 'state': state, 'ok': state != 'refused', 'action': 'goto',
              'reason': '岛服 $state fbo_private', 'spent_yuan': '0.0040'}]};
        break;
      case 'social':
        data = {'今天的社交预算': '0.50', '今天还能花': '0.38'};
        break;
      case 'look':
        expect(jsonDecode(req.body), {'read': {'topic': '我的'}});
        data = {'ok': true, 'text': '鲸币 37，住在民宿'};
        break;
      case 'spending':
        if (billingMissing) return http.Response('{}', 404);
        data = {'fish_id': id, 'today': '0.0040'};
        break;
      case 'bonds':
        data = {'ties': [{'kind': 'promise', 'who_name': '阿鱼', 'what': '吃饭', 'due': ts + 3600},
          {'kind': 'crush', 'who_name': '其他'}]};
        break;
      default:
        fail('unexpected endpoint $kind');
    }
    return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
  }

  setUp(() async {
    offline = false; mismatched = false; hidden = false; billingMissing = false;
    receiptsGate = null; entered = null; calls.clear(); facts.clear(); credential = null;
    now = DateTime.utc(2026, 12, 13, 16, 1);
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath, options: OpenDatabaseOptions(
      singleInstance: false, version: 1, onCreate: (db, _) => IslandStore.create(db)));
    store = IslandStore(open: () async => db);
    service = IslandService(client: IslandClient(open: () => MockClient(mock)), store: store, clock: () => now,
      readCredential: () async => credential, writeCredential: (v) async { credential = v; },
      eraseCredential: () async { credential = null; },
      recap: (rows, stop) async { facts.addAll(rows); return '在岛上散步。'; });
  });
  tearDown(() => db.close());

  Future<String> active() async {
    await service.bind('fbo_test1');
    final nonce = (await service.current())!['binding'] as String;
    await service.enable(nonce, true);
    return nonce;
  }

  test('binding reads only identity and starts disabled; failed rebind preserves current fish', () async {
    await service.bind('fbo_test1');
    final original = (await service.current())!;
    expect(original['name'], '丶浅浅'); expect(original['enabled'], false);
    expect(original['cents'], 100); expect(original['quotas'], islandQuotas);
    expect(calls, ['status']);
    await expectLater(service.bind('fbo_bad'), throwsA(isA<IslandError>()));
    expect((await service.current())!['binding'], original['binding']);
    expect(jsonEncode(original), isNot(contains('fbo_')));
    await expectLater(service.refresh(original['binding'] as String), throwsA(isA<IslandError>()));
    expect(calls, ['status', 'status']);
  });

  test('refresh merges receipts, preserves fractional settlement and filters model inputs', () async {
    final nonce = await active();
    await service.refresh(nonce);
    final f = (await service.current())!;
    expect(f['spent'], '0.0040'); expect((f['promises'] as List).length, 1);
    expect(f['state'], 'paused');
    expect(f['socialCap'], '0.50'); expect(f['isleInfo'], contains('鲸币 37'));
    final rows = await service.day(nonce, 0);
    expect(rows.map((r) => r['label']), unorderedEquals(['已完成', '没办成', '已受理']));
    expect(await service.reviewDay(nonce, 0), '在岛上散步。');
    expect(facts.length, 1); expect(jsonEncode(facts), isNot(contains('fbo_')));
    hidden = true; billingMissing = true;
    await service.refresh(nonce);
    expect((await service.day(nonce, 0)).length, 3);
    expect((await service.current())!['missing'], ['账单']);
    offline = true;
    await expectLater(service.refresh(nonce), throwsA(isA<IslandError>()));
    expect((await service.day(nonce, 0)).length, 3);
  });

  test('rotated identity cannot poll or display another fish’s account', () async {
    final nonce = await active();
    await service.refresh(nonce);
    mismatched = true;
    await expectLater(service.refresh(nonce), throwsA(isA<IslandError>()));
    mismatched = false;
    await service.configure(nonce, 150, {...islandQuotas, 'paint': 0});
    await service.unbind(nonce);
    await service.bind('fbo_test2');
    final fresh = (await service.current())!;
    expect(fresh['cents'], 100);
    expect(await service.day(fresh['binding'] as String, 0), isEmpty);
    await expectLater(service.configure(nonce, 0, islandQuotas), throwsA(isA<IslandError>()));
    await service.bind('fbo_test1');
    expect((await service.current())!['cents'], 150);
    expect((await service.current())!['quotas']['paint'], 0);
  });

  test('pausing while receipts are in flight discards the late response', () async {
    final nonce = await active();
    receiptsGate = Completer<void>(); entered = Completer<void>();
    final refresh = service.refresh(nonce);
    await entered!.future;
    await service.enable(nonce, false);
    receiptsGate!.complete();
    await expectLater(refresh, throwsA(isA<IslandError>()));
    expect(await service.day(nonce, 0), isEmpty);
  });

  test('decimal budget validation, Monday accounting and six am activity turnover are distinct', () async {
    expect([for (final s in ['0', '1', '1.5', '1.50', '0.01']) islandBudgetCents(s)], [0,100,150,150,1]);
    for (final s in ['-1','1.001','1e2','NaN','']) { expect(islandBudgetCents(s), isNull); }
    final before = DateTime.utc(2026, 12, 13, 15, 59);
    expect(islandWeek(before), '2026-12-07'); expect(islandWeek(now), '2026-12-14');
    expect(islandActivityDay(before), islandActivityDay(now));
    final nonce = await active();
    await service.refresh(nonce);
    now = DateTime.utc(2026, 12, 13, 22);
    expect(await service.day(nonce, 0), isEmpty); expect((await service.day(nonce, 1)).length, 3);
  });
}
