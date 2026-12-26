import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_model.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_reports.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('completed orders and future notifications do not prove arrival', () {
    for (final action in ['isle:walk', 'drive', 'isle:plan']) {
      final receipt = {
        'action': action,
        'ok': true,
        'state': 'done',
        'receipt_id': 'r',
        'where': '书店',
        'ts': 1797500000,
      };
      for (final text in [
        '订单完成，但未能抵达书店。',
        '没能到达书店',
        '如果抵达书店，记得买书。',
        '到达后通知',
        '抵达书店后会通知你。',
      ]) {
        final row = {...receipt, 'facts': text};
        expect(islandReceiptStage(row), '待核对', reason: text);
        expect(islandArrivalStated(row), isFalse);
        expect(IslandTravel.completedTrip(row), isFalse);
        expect(islandReceipt(row, 'f1')?['label'], '待核对');
      }
      expect(islandReceiptStage({...receipt, 'facts': '已抵达书店。'}), '已到达');
    }
  });

  const channel = MethodChannel('ai_companion/system');
  const fish = 'f1', nonce = 'n';
  late Database db;
  late IslandService service;
  late Map<String, Object?> status;
  late String draft;
  late int calls;

  Future<Map> wish() async => (await db.query('island_wishes')).single;
  Future<Object?> state() async =>
      (await db.query('island_decisions', where: "key='walk'")).single['state'];

  Future<void> prepare() async {
    final now = DateTime.now();
    final start = now.subtract(const Duration(minutes: 5));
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
    await store.save(fish, {'id': fish}, now);
    await store.setEnabled(fish, true);
    await store.autonomy(fish, true);
    await db.insert('island_wishes', {
      'fish': fish, 'ref': 'walk', 'binding': nonce,
      'epoch': (await store.profile(fish))['epoch'],
      'born': start.millisecondsSinceEpoch,
      'expires': now.millisecondsSinceEpoch + 600000,
      'kind': 'walk', 'aim': '', 'destination': '书店',
      'phase': 'submitting', 'receipt': 'r',
    });
    await store.decision(
      fish, 'walk', start, '前往 · 书店', '', state: '待核对', travel: '{}',
    );
    await db.insert('receipts', {
      'fish': fish, 'rid': 'r', 'at': start.millisecondsSinceEpoch,
      'label': '待核对', 'action': 'isle:walk', 'detail': '', 'spent': '',
    });
    calls = 0;
    status = {
      'fish_id': fish, 'isle': {'here': true, 'where': '书店'},
      'now_at': now.millisecondsSinceEpoch ~/ 1000, 'now_line': '在书店看书',
    };
    service = IslandService(
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'id': fish, 'nonce': nonce, 'token': 'fbo_demo'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(open: () => MockClient((request) async {
        final body = switch (request.url.pathSegments.last) {
          'status' => status,
          'receipts' => {'ok': true, 'receipts': []},
          _ => {'ok': true},
        };
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200,
            headers: {'content-type': 'application/json'});
      })),
      decide: ({
        required messages,
        required lane,
        required cancelled,
        IslandModelWindow? window,
        bool fixedHigh = false,
      }) async {
        expect(lane, 'fishbowl_task_result');
        calls++;
        return {'text': draft};
      },
    );
  }

  test('activity needs matching fresh location from this stationary fish', () async {
    await prepare();
    final initial = status;
    status = {...initial, 'fish_id': 'other'};
    await expectLater(service.refresh(nonce), throwsA(isA<IslandError>()));
    for (final change in <Map<String, Object?>>[
      {'isle': {'here': true}},
      {'isle': {'here': true, 'where': '码头'}},
      {'isle': {'here': true, 'where': '书店', 'fish_id': 'other'}},
      {'isle': {'here': true, 'where': '书店', 'in_transit': true}},
      {'now_at': (initial['now_at'] as int) - 180},
      {'now_line': '正在前往书店'},
      {'now_line': '在码头'},
      {'now_line': '在书店街看书'},
      {'now_line': '在书店附近'},
      {'now_line': '在书店 附近'},
      {'now_line': '在书店（附近）'},
      {'now_line': '在书店·附近'},
      {'now_line': '在书店正在赶往码头'},
    ]) {
      status = {...initial, ...change};
      await service.refresh(nonce);
      expect(await state(), '待核对', reason: '$change');
      expect((await wish())['report'], '');
    }
    status = initial;
    await service.refresh(nonce);
    expect(await state(), '已到达');
    expect((await wish())['report'], 'pending');
  });

  for (final correct in [true, false]) {
    test('location repair grounds the report at the verified place ($correct)', () async {
      await prepare();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async =>
          call.method == 'runtimeProcessEpoch' ? 'trip-test' : null);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final app = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(app.closeForTesting);
      status['now_line'] = '在书店';
      await service.refresh(nonce);
      expect((await wish())['result'], '岛服确认了这趟路程。所在地点：书店。');
      draft = correct ? '我到书店了。' : '我到码头了。';
      final reports = IslandReports(app, service: service);
      final sent = await reports.deliverOne();
      expect(calls, 1);
      expect(sent?.content, correct ? draft : null);
      expect((await wish())['report'], correct ? 'sent' : 'pending');
    });
  }
}
