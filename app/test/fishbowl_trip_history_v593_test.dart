import 'dart:convert';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const fish = 'test', nonce = 'binding';
  late DateTime now;
  late Database db;
  late IslandStore store;
  late IslandService service;
  late int epoch;
  late List<Map> ledger;
  late Map<String, Object?> status;
  int writes = 0;

  setUp(() async {
    now = DateTime.utc(2026, 12, 16, 5);
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 13,
        singleInstance: false,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    store = IslandStore(open: () async => db);
    await store.save(fish, {'id': fish, 'name': '小鱼'}, now);
    await store.setEnabled(fish, true);
    await store.autonomy(fish, true);
    epoch = (await store.profile(fish))['epoch'] as int;
    ledger = [];
    writes = 0;
    status = {'fish_id': fish, 'isle': {'here': true}};
    service = IslandService(
      store: store,
      clock: () => now,
      client: IslandClient(open: () => MockClient((request) async {
        if (request.method != 'GET') {
          final path = request.url.pathSegments.last;
          if (request.method == 'POST' && path == 'look') {
            final body = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
            expect(body.keys, ['read']);
            expect(body['read']['topic'], '我的');
          } else if (request.method == 'POST' && path == 'settings') {
            expect(jsonDecode(utf8.decode(request.bodyBytes)), isEmpty);
          } else {
            writes++;
          }
        }
        final response = switch (request.url.path.split('/').last) {
          'status' => status,
          'receipts' => {'ok': true, 'receipts': ledger},
          _ => {'ok': true},
        };
        return http.Response.bytes(utf8.encode(jsonEncode(response)), 200,
            headers: {'content-type': 'application/json'});
      })),
      readCredential: () async =>
          jsonEncode({'id': fish, 'nonce': nonce, 'token': 'fbo_test'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
    );
  });

  Future<void> trip(String id, String destination, int minutes, {
    String stage = '待核对',
    String binding = nonce,
  }) async {
    final start = now.subtract(Duration(minutes: minutes));
    final at = start.millisecondsSinceEpoch;
    await db.insert('island_wishes', {
      'ref': id, 'fish': fish, 'binding': binding, 'epoch': epoch,
      'born': at, 'expires': at + const Duration(hours: 2).inMilliseconds,
      'kind': 'walk', 'aim': '', 'destination': destination,
      'phase': 'submitting', 'receipt': 'r_$id',
    });
    await store.decision(fish, id, start, '前往 · $destination', '',
        state: stage, travel: '{}');
    await db.insert('receipts', {
      'fish': fish, 'rid': 'r_$id', 'at': at, 'label': '待核对',
      'action': 'isle:walk', 'detail': '', 'spent': '',
    });
  }

  Future<Map> wish(String id) async => (await db.query(
    'island_wishes', where: 'ref=?', whereArgs: [id],
  )).single;
  Future<Object?> state(String id) async => (await db.query(
    'island_decisions', where: 'key=?', whereArgs: [id],
  )).single['state'];

  Map<String, Object?> arrival(String id, String place) => {
    'receipt_id': id, 'action': 'isle:walk', 'fish_id': fish,
    'where': place, 'state': 'arrived',
    'ts': now.millisecondsSinceEpoch ~/ 1000,
  };


  for(final mode in ['match','simple','activity','separator','wrong','wrongSpot','enroute','stale','late','old','offsite','sameTime']){
    test('AUD6 social location $mode',()async{
      await trip('test_me','书店',mode=='late'?121:5);
      final timestamp=now.millisecondsSinceEpoch~/1000;
      status.addAll({
        'isle':{'here':true,'where':mode=='wrongSpot'?'码头':'书店',
          if(mode=='enroute')'traveling':true},
        'now_line':switch(mode){
          'simple'=>'正在书店',
          'activity'=>'正在书店看书',
          'separator'=>'正在书店 · 看书',
          'wrong'=>'正在码头',
          'wrongSpot'=>'正在书店',
          'offsite'=>'在路上，预计十分钟后到达书店',
          _=>''},
        'now_at':timestamp-(mode=='old'?100:mode=='sameTime'?300:0),
        if(mode=='stale')'stale':true,
      });
      await service.refresh(nonce);
      final current=await wish('test_me');
      print('AUD6 social location=$mode stage=${await state("test_me")} report=${current["report"]} closed=${current["phase"]} writes=$writes');
    });
  }
  for(final mode in ['ok','only','not','before','wait','future','detour','other','stale','queued','denied','accept','pending_time','negative','question','fee']){
    test('AUD6 social status $mode',()async{
      await trip('order','书店',5);
      final row={...arrival('r_order', mode=='other'?'花店':'书店'),
        'ref':'order','ok':true,'state':switch(mode){
         'queued'=>'queued','denied'=>'failed','accept'=>'accepted','only'=>'arrived',_=>'done'},
        'facts':switch(mode){
         'not'=>'还没到达书店','before'=>'到达之前请耐心等待','wait'=>'等待抵达书店',
         'future'=>'到达书店后会通知你。','detour'=>'已改道，在去码头的路上。',
         'negative'=>'未能抵达书店','question'=>'是否到达书店？','fee'=>'停车已扣费。','pending_time'=>'已出发',
         'only'=>'',_=>'已到达书店'},
        if(mode=='fee')'spent_coin':1,
        if(mode=='pending_time')'arrived_at':now.millisecondsSinceEpoch~/1000+600,
        if(mode=='stale')'stale':true,
      };
      ledger=[row];
      await service.syncReceiptsOnce();
      final current=await wish('order');
      final first=await state('order');
      final history=(await db.query('island_stories')).length;
      now=now.add(const Duration(minutes:6));
      ledger=[{...arrival('r_order','书店'),'ok':true,'facts':'已到达书店。','ref':'order'}];
      await service.syncReceiptsOnce();
      print('AUD6 social status=$mode raw=${islandReceiptStage(row)} first=$first report=${current["report"]} phase=${current["phase"]} stories=$history final=${await state("order")} writes=$writes');
    });
  }

  test('identified final evidence does not require a second success flag', () {
    expect(islandReceiptPlaces({
      'where': {'place_name': '广场', 'to': '渡口'},
    }), ['广场']);
    expect(islandReceiptPlaces({'where': {'to': '渡口'}}), ['渡口']);
    final result = arrival('r', '渡口');
    expect(islandReceiptStage(result), '已到达');
    final timestamped = {...result, 'state': '', 'arrived_at': result['ts']};
    expect(islandReceiptStage(timestamped), '已到达');
    for (final update in <Map>[
      {'ok': false}, {'state': 'queued'}, {'receipt_pending': true},
      {'facts': '预计十分钟后到达'}, {'_staleRead': true},
      {'arrived_at': (result['ts'] as int) + 600},
      {'action': 'isle:plan'}, {'action': 'isle:parking', 'spent_coin': 1},
    ]) {
      expect(islandReceiptStage({...timestamped, ...update}), isNot('已到达'));
    }
  });

  test('expired trip closes quietly and a late matching receipt corrects history', () async {
    await trip('old', '书店', 121);
    await trip('other', '书店', 125, binding: 'otherBinding');
    await service.decisions(nonce);
    expect(await state('old'), '已结束·未核实');
    expect(await state('other'), '待核对');
    final rows = await service.day(nonce, 0);
    expect(rows.firstWhere((r) => r['rid'] == 'r_old')['stage'], '已结束·未核实');
    expect((await wish('old'))['report'], '');
    ledger = [arrival('r_old', '广场')];
    await service.syncReceiptsOnce();
    expect(await state('old'), '已结束·未核实');
    now = now.add(const Duration(minutes: 6));
    ledger = [arrival('r_old', '书店')];
    await service.syncReceiptsOnce();
    expect(await state('old'), '已到达');
    expect((await wish('old'))['report'], '');
    expect((await wish('other'))['phase'], 'submitting');
    expect(writes, 0);
  });

  test('local repair respects an explicit stop over a conflicting description', () async {
    await trip('trip', '书店', 15);
    for (final detail in ['已到达书店 · 地点：码头', '并非已到达书店']) {
      await db.update('receipts', {'label': '已完成', 'stage': '已到达', 'detail': detail});
      await service.day(nonce, 0);
      expect(await state('trip'), '待核对');
    }
    await db.update('receipts', {'detail': '已抵达 · 地点：书店'});
    await service.day(nonce, 0);
    expect(await state('trip'), '已到达');
    expect(writes, 0);
  });

  test('only a newer accepted different direct outing replaces an open one', () async {
    await trip('first', '书店', 15);
    await trip('repeat', '书店', 12, stage: '在路上');
    await trip('refused', '码头', 10, stage: '未办成');
    await service.day(nonce, 0);
    expect(await state('first'), '待核对');
    await trip('next', '烤鱼店', 4, stage: '在路上');
    await service.decisions(nonce);
    expect(await state('repeat'), '已改道');
    expect(await state('next'), '在路上');
    expect(await state('refused'), '未办成');
    expect((await wish('repeat'))['report'], '');
    await store.save(fish, {'id': fish}, now, receipts: [
      islandReceipt({...arrival('r_repeat', '书店'), 'state': 'queued'}, fish)!,
    ]);
    final rows = await service.day(nonce, 0);
    expect(rows.firstWhere((r) => r['rid'] == 'r_repeat')['stage'], '已改道');
    expect(writes, 0);
  });

  test('location belongs to the latest request only, never an ETA or stale snapshot', () async {
    await trip('old', '书店', 8);
    await trip('time_walk', '书店', 5);
    final ms = now.millisecondsSinceEpoch;
    await db.insert('island_sessions', {
      'ref': 'time_walk', 'fish': fish, 'binding': nonce, 'epoch': epoch,
      'begin_ms': ms - 300000, 'end_ms': ms + 300000,
      'duration_ms': 600000, 'aim': '', 'destination': '书店', 'state': 'running',
    });
    status.addAll({'now_line': '正在前往书店', 'now_at': ms ~/ 1000});
    await service.refresh(nonce);
    expect(await state('time_walk'), '待核对');
    status.addAll({
      'now_line': '正在书店', 'now_at': ms ~/ 1000 - 600,
      'isle': {'here': true, 'where': '书店'},
    });
    await service.refresh(nonce);
    expect(await state('time_walk'), '待核对');
    status['now_at'] = ms ~/ 1000;
    for (final field in ['traveling', 'en_route', 'to']) {
      status['isle'] = {'here': true, 'where': '书店', field: field == 'to' ? '码头' : true};
      await service.refresh(nonce);
      expect(await state('time_walk'), '待核对');
    }
    status['isle'] = {'here': true};
    await service.refresh(nonce);
    expect(await state('time_walk'), '已到达');
    expect((await wish('time_walk'))['report'], 'pending');
    expect((await db.query('island_sessions')).single['arrived'], 1);
    expect(await state('old'), '待核对');
    await service.reportConsumed(nonce, 'time_walk');
    await service.refresh(nonce);
    expect((await wish('time_walk'))['report'], 'sent');
    expect(writes, 0);
  });

  Future<void> agency(String id, {int minutes = 1, bool direct = false,
      bool legacy = false, int? generation, String state = '已受理',
      List<String> stops = const ['书店']}) async {
    final start = now.subtract(Duration(minutes: minutes));
    final req = 'req_$id';
    final key = 'turn:$id';
    final data = {
      if (direct) 'mode': '驾车',
      if (!legacy) 'stops': [
        for (final stop in stops) sha256.convert(utf8.encode(stop)).toString(),
      ],
    };
    await store.decision(fish, key, start,
        direct ? '驾车 · 书店' : '上岛行程 · ${stops.join(' → ')}', '',
        state: state, travel: data.isEmpty ? null : jsonEncode(data));
    await db.insert('island_dsh_effects', {
      'fish': fish, 'request': req, 'effect': 'e_$id', 'epoch': generation ?? epoch,
      'phase': 'confirmed', 'at': start.millisecondsSinceEpoch,
    });
    for (final (scope, value) in [('decision', key), ('wire', id), ('receipt', 'r_$id')]) {
      await db.insert('island_dsh_ids', {
        'fish': fish, 'scope': scope, 'value': value, 'request': req,
      });
    }
    await db.insert('receipts', {
      'fish': fish, 'rid': 'r_$id', 'at': start.millisecondsSinceEpoch,
      'action': direct ? 'isle:drive' : 'isle:plan', 'stage': '已受理', 'label': '已受理',
      'detail': '行程已受理', 'spent': '2.00',
    });
  }

  test('two visits to the same stop require different receipts', () async {
    const key = 'turn:trip';
    await agency('trip', state: '待核对', stops: ['书店', '码头', '书店']);
    await reconcileIslandTurn(db, fish, {
      ...arrival('extra', '书店'), 'action': 'isle:shop', 'state': 'failed',
      'turn_id': 'trip', 'ok': false,
    }, observedAt: now);
    expect(await state(key), '待核对');
    Future<void> receive(String id, String where) async {
      await reconcileIslandTurn(db, fish,
          {...arrival(id, where), 'turn_id': 'trip'}, observedAt: now);
    }
    await receive('one', '书店');
    await receive('two', '码头');
    await receive('one', '书店');
    expect(await state(key), '部分完成');
    await receive('other', '小店');
    expect(await state(key), '部分完成');
    await receive('three', '书店');
    expect(await state(key), '已到达');
    expect(writes, 0);
  });

  Future<Map<String, Object?>> receipt(String id) async => (await db.query(
    'receipts', where: 'fish=? AND rid=?', whereArgs: [fish, 'r_$id'],
  )).single;

  test('a new receipt settles only the linked itinerary and preserves the original charge', () async {
    await agency('mine');
    await agency('other');
    final original = await receipt('mine');
    ledger = [{...arrival('r_walk', '书店'), 'turn_id': 'mine'}];
    await service.syncReceiptsOnce();
    expect(await state('turn:mine'), '已到达');
    expect(await state('turn:other'), '已受理');
    await service.day(nonce, 0);
    expect(await receipt('mine'), {...original, 'stage': '已到达'});
    expect((await receipt('other'))['stage'], '已受理');
    expect(writes, 0);
  });

  test('wrong stop, unrelated result, stale request or conflicting ids do not settle a single stop', () async {
    await agency('mine');
    await agency('car', direct: true);
    await agency('old', generation: epoch - 1);
    for (final id in ['mine', 'car', 'old']) {
      for (final item in [
        arrival('r_else', '广场'),
        {...arrival('r_fail', '书店'), 'action': 'isle:shop', 'ok': false},
        {...arrival('r_late', '书店'), 'ts': now.subtract(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000},
        arrival(id == 'mine' ? 'r_car' : 'r_mine', '书店'),
        if (id == 'old') arrival('r_old_move', '书店'),
      ]) {
        await reconcileIslandTurn(db, fish, {...item, 'turn_id': id}, observedAt: now);
        expect(await state('turn:$id'), '已受理', reason: '$id $item');
      }
    }
    await reconcileIslandTurn(db, fish, {...arrival('r_good', '书店'), 'turn_id': 'car'}, observedAt: now);
    await service.decisions(nonce);
    expect(await state('turn:car'), '已到达');
    expect((await receipt('car'))['stage'], '已到达');
    expect(writes, 0);
  });

  test('a verified stop ID may also expose its public name, never an unrelated stop', () async {
    await agency('address', stops: ['B-0001']);
    await db.update('receipts', {'detail': '地点：书店'},
        where: 'fish=? AND rid=?', whereArgs: [fish, 'r_address']);
    await db.insert('island_dsh_ids', {
      'fish': fish, 'scope': 'receipt', 'value': 'r_else', 'request': 'req_address',
    });
    await db.insert('receipts', {
      ...(await receipt('address')), 'rid': 'r_else', 'detail': '地点：码头',
    });
    await reconcileIslandTurn(db, fish, {
      ...arrival('r_ack', '书店'), 'turn_id': 'address',
      'where': {'spot_name': '书店', 'spot_id': 'B-01'},
    }, observedAt: now);
    expect(await state('turn:address'), '已到达');
    expect((await receipt('address'))['stage'], '已到达');
    expect((await receipt('else'))['stage'], '已受理');
    expect(writes, 0);
  });

  test('an acknowledgement stored after verified arrival is repaired only for that request', () async {
    await agency('reverse');
    final ack = await receipt('reverse');
    await db.delete('receipts', where: 'fish=? AND rid=?', whereArgs: [fish, 'r_reverse']);
    await reconcileIslandTurn(db, fish, {
      ...arrival('other_rid', '书店'), 'turn_id': 'reverse',
    }, observedAt: now);
    expect(await state('turn:reverse'), '已到达');
    await db.insert('receipts', ack);
    await service.day(nonce, 0);
    expect(await receipt('reverse'), {...ack, 'stage': '已到达'});
    await store.save(fish, {'id': fish}, now, receipts: [ack]);
    expect((await receipt('reverse'))['stage'], '已到达');
    expect(writes, 0);
  });

  test('archived agency travel needs proof to promote receipts, even after a late arrival', () async {
    await agency('drive', minutes: 121, legacy: true, direct: true);
    await agency('unknown', minutes: 370, legacy: true, state: '已到达');
    await agency('expired', minutes: 370);
    await agency('prior', minutes: 370, generation: epoch - 1);
    await service.day(nonce, 0);
    for (final id in ['drive', 'unknown', 'expired']) {
      expect((await receipt(id))['stage'], '已结束·未核实', reason: id);
    }
    expect(await state('turn:drive'), '已结束·未核实');
    expect(await state('turn:prior'), '已受理');
    expect((await receipt('prior'))['stage'], '已受理');
    await reconcileIslandTurn(db, fish, {
      ...arrival('r_final', '书店'), 'turn_id': 'expired',
    }, observedAt: now);
    await service.day(nonce, 0);
    expect(await state('turn:expired'), '已到达');
    expect((await receipt('expired'))['stage'], '已到达');
    expect(writes, 0);
  });

  test('a partial route cannot complete pending plan receipts or rewrite individual stop receipts', () async {
    await agency('several', stops: ['书店', '码头']);
    await db.insert('island_dsh_ids', {
      'fish': fish, 'scope': 'receipt', 'value': 'r_stop', 'request': 'req_several',
    });
    await db.insert('receipts', {
      ...(await receipt('several')), 'rid': 'r_stop', 'action': 'walk',
      'detail': '地点：广场',
    });
    for (final place in ['书店', '码头']) {
      await reconcileIslandTurn(db, fish, {
        ...arrival(place == '书店' ? 'r_a' : 'r_b', place), 'turn_id': 'several',
      }, observedAt: now);
      await service.day(nonce, 0);
      expect((await receipt('several'))['stage'], place == '书店' ? '已受理' : '已到达');
      expect((await receipt('stop'))['stage'], '已受理');
    }
    expect(writes, 0);
  });

  test('a plan without a private trip expires only for this account and epoch', () async {
    final start = now.subtract(const Duration(hours: 6));
    await store.decision(fish, 'turn:t', start, '上岛行程 · 码头', '', state: '待核对');
    await db.insert('island_dsh_effects', {
      'fish': fish, 'request': 'req', 'effect': 'e', 'epoch': epoch,
      'phase': 'pending', 'at': start.millisecondsSinceEpoch,
    });
    await db.insert('island_dsh_ids', {
      'fish': fish, 'scope': 'decision', 'value': 'turn:t', 'request': 'req',
    });
    await db.insert('island_dsh_ids', {
      'fish': fish, 'scope': 'receipt', 'value': 'r_plan', 'request': 'req',
    });
    final planAck = {
      'action': 'isle:plan', 'receipt_id': 'r_plan', 'state': 'accepted',
      'ts': start.millisecondsSinceEpoch ~/ 1000, 'ok': true,
    };
    Future<void> replay() async {
      await store.save(fish, {'id': fish}, now,
          receipts: [islandReceipt(planAck, fish)!]);
    }
    await replay();
    await service.decisions(nonce);
    expect(await state('turn:t'), '已结束·未核实');
    await replay();
    expect((await db.query('receipts')).single['stage'], '已结束·未核实');
    expect(writes, 0);
  });
}
