import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _WakeHost implements DshTransport {
  int wakes = 0;

  @override
  Future<Object?> request(
    String key,
    String method,
    Map<String, dynamic> data, {
    required DshCallback callback,
    Future<bool> Function()? cancelled,
    Duration? timeout,
  }) async {
    if (method != 'meetingWake') return null;
    wakes++;
    return {'ok': true};
  }

  @override
  Future<void> close(String key) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime.utc(2026, 12, 15, 3, 50); // Beijing 11:50
  final due = now.add(const Duration(minutes: 10)).millisecondsSinceEpoch;
  late Database db;
  late IslandService service;
  late _WakeHost host;
  late int epoch;
  late Future<bool> Function() cancelled;
  late List<Map<String, dynamic>> meets, ties;
  late String line;
  late Map<String, dynamic> where;
  late bool busy;

  Map<String, dynamic> meeting(int offset) => {
    'meet_id': 'meet-$offset',
    'state': 'accepted',
    'due': due ~/ 1000 + offset * 60,
    'place_name': offset == 0 ? '山间书店' : '海湾餐厅',
    'place': offset == 0 ? 'B-0261' : 'B-0262',
    'with': '邻居$offset',
  };

  Map<String, dynamic> promise(String who, String what) => {
    'kind': 'promise',
    'who_name': who,
    'what': what,
    'due': due ~/ 1000,
  };

  Future<void> check() => service.checkAppointments(
    cancelled: cancelled,
    chatBusy: () async => busy,
  );

  setUp(() async {
    meets = [meeting(0)];
    ties = [];
    line = '在港口';
    where = {};
    busy = false;
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 9,
        onCreate: (d, _) => IslandStore.create(d),
      ),
    );
    final store = IslandStore(open: () async => db);
    await store.save('fish', {'id': 'fish', 'state': 'ready'}, now);
    await store.setEnabled('fish', true);
    await store.autonomy('fish', true);
    host = _WakeHost();
    service = IslandService(
      store: store,
      clock: () => now,
      dshTransport: host,
      readCredential: () async => jsonEncode({
        'id': 'fish',
        'nonce': 'A',
        'token': 'fbo_testfixture',
      }),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        clock: () => now,
        open: () => MockClient((request) async {
          final data = switch (request.url.pathSegments.last) {
            'phone' => {'meets': meets},
            'bonds' => {'ties': ties},
            'status' => {
              'fish_id': 'fish',
              'outside_state': 'in_town',
              'isle': {'here': true, 'open': true},
              'where': where,
              'now_line': line,
            },
            _ => throw StateError('unexpected request'),
          };
          return http.Response.bytes(
            utf8.encode(jsonEncode(data)),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      ),
    );
    await service.synchronizeLineage('first');
    epoch = (await service.dshProfile())!['epoch'] as int;
    cancelled = (await service.acquireDshLease('A', epoch, 'active'))!;
    await service.dshBackground('A', 'active', cancelled: cancelled);
    await service.recordDshPoll('fish', epoch, status: 200);
  });
  tearDown(() async => db.close());

  for (final text in ['在山间书店附近', '在山间书店·附近', '在港口，打算去山间书店', '还没到山间书店']) {
    test('a destination mention does not prove presence: $text', () async {
      line = text;
      where = {'to': 'B-261'};
      await check();
      expect(host.wakes, 1);
      expect((await db.query('island_meeting_checks')).single['arrived'], 0);
    });
  }

  test('exact location and movement still suppress requests', () async {
    for (final text in ['在山间书店 · 看书', '我在山间书店', '在山间书店看书', '已到达山间书店', '正在前往山间书店']) {
      line = text;
      await check();
    }
    line = '正在看书';
    where = {'place_id': 'B-261'};
    await check();
    expect(host.wakes, 0);
    expect((await db.query('island_meeting_checks')).single['arrived'], 0);
  });

  test('close meetings are requested in order once each', () async {
    meets = [meeting(2), meeting(0)];
    await check();
    expect(host.wakes, 1);
    final first = await db.query('island_meeting_checks', where: 'requested=1');
    expect(first.single['due'], due);
    await check();
    await check();
    expect(host.wakes, 2);
    final rows = await db.query('island_meeting_checks', where: 'requested=1');
    expect(rows, hasLength(2));
  });

  test('an existing plan skips its own wake but not a later one', () async {
    meets = [meeting(0), meeting(2)];
    busy = true;
    await check();
    await service.recordAppointmentPlan('fish', epoch, {
      'answer': jsonEncode({
        'world': {'do': 'walk', 'to': 'B-261'},
      }),
    });
    busy = false;
    await check();
    expect(host.wakes, 1);
    final rows = await db.query('island_meeting_checks', orderBy: 'due');
    expect(rows.first['planned'], 1);
    expect(rows.first['requested'], 0);
    expect(rows.last['requested'], 1);
  });

  test('a recorded arrival cannot hide the next due meeting', () async {
    meets = [meeting(0), meeting(2), meeting(8)];
    busy = true;
    await check();
    // The next phone snapshot can still show an already started visit
    // as accepted. Keep the recorded arrival as the stronger evidence.
    await db.update(
      'island_meeting_checks',
      {'arrived': 1},
      where: 'due=?',
      whereArgs: [due],
    );
    busy = false;
    await check();
    await check();
    expect(host.wakes, 1);
    final rows = await db.query('island_meeting_checks', orderBy: 'due');
    expect(rows.map((r) => r['requested']), [0, 1, 0]);
  });

  test('a withdrawn informal meeting with an old due time stays quiet', () async {
    meets = [];
    ties = [
      promise('甲', '中午一起去书店，改期了'),
      promise('乙', '海湾餐厅见面，今天去不了'),
      promise('丙', '中午一起吃饭，别等我了'),
      {...promise('丁', '书店见面'), 'when_zh': '改到明天'},
      promise('戊', '中午一起去书店，改到东街了'),
      promise('己', '中午一起去书店，改成三点'),
      promise('庚', '取消在海边见面的约定'),
      promise('辛', '原本不取消，后来还是取消了海边见面'),
      {...promise('壬', '下雨也不取消，在海边见面'), 'cancelled': true},
      {...promise('癸', '下雨也不取消，在海边见面'), 'state': 'cancelled'},
    ];
    await check();
    expect(host.wakes, 0);
    expect(await service.appointmentCue('fish', 'A', epoch, {}), isEmpty);
  });

  for (final (what, timeHint) in [
    ('下雨也不取消，在海边见面', ''),
    ('在海边见面，我带上书店买的明信片', '今天中午，不会改期'),
    ('不在书店见面，约在海边见面', ''),
  ]) {
    test('R29.7.18 one chance to consider the original promise: $what', () async {
      meets = [];
      ties = [{...promise('甲', what), 'when_zh': timeHint}];
      busy = true;
      await check();
      final cue = await service.appointmentCue('fish', 'A', epoch, {});
      expect(cue, contains(what));
      if (timeHint.isNotEmpty) expect(cue, contains(timeHint));
      expect(cue, contains('否定和改口'));
      expect(host.wakes, 0);
      busy = false;
      line = '正在前往书店';
      await check();
      expect(host.wakes, 0);
      line = '在书店';
      await check();
      await check();
      expect(host.wakes, 1);
      final row = (await db.query('island_meeting_checks')).single;
      expect(row['requested'], 1);
      expect(row['planned'], 0);
      expect(row['arrived'], 0);
    });
  }

  for (final destination in ['海边', '书店']) {
    test('R29.7.18 only the actual meeting place covers the wake: $destination', () async {
      meets = [];
      ties = [promise('甲', '在海边见面，我带上书店买的明信片')];
      line = '在海边';
      await check();
      expect(host.wakes, 0);
      await service.recordAppointmentPlan('fish', epoch, {
        'answer': jsonEncode({'world': {'do': 'walk', 'to': destination}}),
      });
      line = '在港口';
      await check();
      await check();
      final same = destination == '海边';
      expect(host.wakes, same ? 0 : 1);
      final row = (await db.query('island_meeting_checks')).single;
      expect(row['planned'], same ? 1 : 0);
      expect(row['requested'], same ? 0 : 1);
      expect(row['arrived'], 0);
    });
  }

  test('R29.7.18 a shorter place name is not proof of being at the rendezvous', () async {
    meets = [];
    ties = [promise('甲', '去山间书店见面')];
    line = '在山间书店';
    await check();
    expect(host.wakes, 0);
    line = '在书店';
    await check();
    expect(host.wakes, 1);
    expect((await db.query('island_meeting_checks')).single['arrived'], 0);
  });

  test('R29.7.18 a later formal stop is not the earlier postcard meeting', () async {
    meets = [{...meeting(0), 'with': '甲', 'due': due ~/ 1000 + 3 * 3600}];
    ties = [promise('甲', '在海边见面，我带上山间书店买的明信片')];
    await check();
    await check();
    expect(host.wakes, 1);
    final cue = await service.appointmentCue('fish', 'A', epoch, {});
    expect(cue, contains('小手机已确认'));
    expect(cue, contains('关系约定'));
  });

  test('distinct live promises keep separate deduplication keys', () async {
    meets = [];
    ties = [
      promise('甲', '算了一下时间，中午一起去书店，不见不散'),
      promise('乙', '海湾餐厅见面'),
    ];
    await check();
    expect(host.wakes, 1);
    await check();
    await check();
    expect(host.wakes, 2);
  });

  test('three-day journal cleanup keeps this wake and other fish', () async {
    await check();
    final cutoff = now.subtract(const Duration(days: 3)).millisecondsSinceEpoch;
    for (final (fish, ref, at) in [
      ('fish', 'past', cutoff - 1),
      ('fish', 'boundary', cutoff),
      ('other', 'other', cutoff - 1),
    ]) {
      await db.insert('island_meeting_checks', {
        'fish': fish, 'ref': ref, 'due': at, 'requested': 1,
      });
    }
    await check();
    expect(host.wakes, 1);
    final refs = (await db.query('island_meeting_checks')).map((r) => r['ref']);
    expect(refs, hasLength(3));
    expect(refs, containsAll(['boundary', 'other']));
    expect(refs, isNot(contains('past')));
  });
}
