import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_reports.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_stories.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Store extends IslandStore {
  _Store(Database db) : super(open: () async => db);
  int budgets = 0;
  @override
  Future<Map<String, dynamic>> profile(
    String id, {DateTime? at, bool withBudget = true}
  ) {
    if (withBudget) budgets++;
    return super.profile(id, at: at, withBudget: withBudget);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('r20/island/fixture');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Database local;
  late _Store store;
  late IslandService service;
  late ChannelDshTransport host;
  late DateTime now;
  late String? nonce;
  late String key;
  late bool reject;
  late int reads;
  final calls = <String>[];

  Future<void> receive(String method, String value) async {
    await messenger.handlePlatformMessage(channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, value)), null);
  }

  setUp(() async {
    now = DateTime.utc(2026, 12, 26, 10);
    nonce = 'first';
    reads = 0;
    reject = false;
    calls.clear();
    host = ChannelDshTransport(channel);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'reset') return;
      final frame = jsonDecode(call.arguments as String) as Map;
      if (frame['type'] != 'request') return;
      final data = frame['data'] as Map;
      key = data['__key'] as String;
      final mode = frame['method'] == 'setMode';
      calls.add(mode ? 'mode:${data['mode']}' : frame['method'] as String);
      await receive('message', jsonEncode({
        'type': 'response', 'id': frame['id'], 'ok': !(mode && reject), 'data': {},
      }));
    });
    local = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false, version: 13,
            onCreate: (db, _) => IslandStore.create(db)));
    store = _Store(local);
    service = IslandService(
      store: store, clock: () => now, dshTransport: host,
      client: IslandClient(open: () => throw StateError('no network')),
      readCredential: () async {
        reads++;
        return nonce == null ? null : jsonEncode({
          'id': 'fish', 'nonce': nonce, 'token': 'fbo_fixture',
        });
      },
      eraseCredential: () async {}, writeCredential: (_) async {},
    );
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    channel.setMethodCallHandler(null);
    await local.close();
  });
  Future<void> enable() async {
    await store.save('fish', {'id':'fish', 'state':'ready'}, now);
    await store.setEnabled('fish', true);
    await store.autonomy('fish', true);
  }
  Future<void> tick({String lineage = 'initial', bool resting = false, String? ref}) async {
    final profile = (await service.backgroundProfile(lineage: lineage))!;
    final epoch = profile['epoch'] as int;
    final mode = IslandReceiver.selectMode(profile, resting: resting, timed: ref != null)!;
    final guard = (await service.acquireDshLease(nonce!, epoch, mode))!;
    await service.dshBackground(nonce!, mode, cancelled: guard,
        heartbeat: (epoch: epoch, resting: resting, session: ref));
  }

  test('idle accounts skip credentials and report polling never computes the budget', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final reports = IslandReports(db, service: service);
    final stories = IslandStories(db, service: service);
    for (var i = 0; i < 3; i++) {
      expect(await service.backgroundProfile(lineage: 'first'), isNull);
      expect(await reports.deliverOne(), isNull);
      expect(await stories.offer(now), isNull);
      await store.save('fish', {'id':'fish'}, now, resetSwitch: true);
    }
    expect(reads, 0);
    await enable();
    expect((await service.backgroundProfile(lineage: 'first'))!['binding'], nonce);
    expect(await reports.deliverOne(), isNull);
    expect(await stories.offer(now), isNull);
    expect(store.budgets, 0);
    expect((await service.current())!['mediaLeft'], isA<Map>());
    expect(store.budgets, 1);
  });

  test('a stale enabled account cannot authorize work or delay a new activation', () async {
    await store.save('old', {'id':'old'}, now);
    await store.setEnabled('old', true);
    nonce = null;
    for (var i = 0; i < 4; i++) {
      expect(await service.backgroundProfile(), isNull);
    }
    expect(reads, 1);
    nonce = 'next';
    await enable();
    expect((await service.backgroundProfile())!['binding'], 'next');
    expect(reads, 2);
    expect(calls, isEmpty);
  });

  test('stable host renews lease without resending, disconnect and lost lease reconnect', () async {
    await enable();
    await tick();
    for (var i = 0; i < 11; i++) {
      now = now.add(const Duration(seconds: 5));
      await tick();
    }
    expect(calls, ['start','mode:active']);
    expect(service.receiver.held, true);
    now = now.add(const Duration(seconds: 5));
    await tick();
    expect(calls, ['start','mode:active','start','mode:active']);
    calls.clear();
    await receive('disconnected', key);
    expect(host.hasRunner(key, 'active'), false);
    await tick();
    expect(calls, ['start','mode:active']);
    now = now.add(const Duration(seconds: 48));
    await tick();
    expect(calls, ['start','mode:active','start','mode:active']);
    expect(store.budgets, 0);
  });

  test('mode, timed takeover, restore and replacement binding invalidate confirmation', () async {
    await enable();
    await tick(resting: true);
    await tick(resting: true, ref: 'temporary');
    await tick(resting: true, ref: 'next');
    await tick(resting: true);
    expect(calls.where((c) => c.startsWith('mode:')),
        ['mode:sync', 'mode:active', 'mode:active', 'mode:sync']);
    final first = key;
    await tick(lineage: 'restored', resting: true);
    expect(key, isNot(first));
    final restored = key;
    nonce = 'second';
    await tick(lineage: 'restored', resting: true);
    expect(key, isNot(restored));
    expect(calls.where((c) => c == 'start'), hasLength(6));
  });

  test('unacknowledged mode retries; explicit host requests are never coalesced', () async {
    await enable();
    reject = true;
    await expectLater(tick(), throwsA(isA<PlatformException>()));
    reject = false;
    await tick();
    await tick();
    await service.dshBackground(nonce!, 'active', cancelled: () async => false);
    expect(calls, ['start','mode:active','start','mode:active','start','mode:active']);
  });
}
