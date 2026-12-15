import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _MeetingHost implements DshTransport {
  bool skipFirst = false;
  bool uncertain = false;
  int attempts = 0;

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
    attempts++;
    if (skipFirst && attempts == 1) return {'ok': false, 'skipped': true};
    if (uncertain) return {'ok': false};
    // Exercise the actual automatic write policy, generation and ledger.
    final reply =
        await callback('fetch', {
              '__key': key,
              'context': {'owner': false, 'source': 'runner', 'mode': 'active'},
              'url': 'https://api.fishbowltown.com/town/api/outside/agency',
              'method': 'POST',
              'credential': true,
              'headers': {'content-type': 'application/json'},
              'body': base64Encode(utf8.encode('{}')),
            }, () async => false)
            as Map;
    return jsonDecode(utf8.decode(base64Decode(reply['body'])));
  }

  @override
  Future<void> close(String key) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late IslandStore store;
  late IslandService service;
  late _MeetingHost host;
  late int epoch, due;
  late DateTime now;
  late bool resting, busy, stale;
  late String nonce, line;
  late List<Map<String, dynamic>> meets, ties;
  late List<String> calls;
  late Future<bool> Function() cancelled;
  Map<String, dynamic> meet([String state = 'accepted']) => {
    'meet_id': 'meet1',
    'state': state,
    'due': due ~/ 1000,
    'place_name': '山间书店',
    'place': 'B-0261',
    'with': '蓝胖子',
    'what': '看书',
  };
  Future<void> online([int minutes = 0]) async {
    now = now.add(Duration(minutes: minutes));
    cancelled = (await service.acquireDshLease(nonce, epoch, 'active'))!;
    await service.dshBackground(nonce, 'active', cancelled: cancelled);
    await service.recordDshPoll('fish', epoch, status: 200);
  }

  Future<void> check() => service.checkAppointments(
    cancelled: cancelled,
    chatBusy: () async => busy,
  );
  Future<String> cue([Map packet = const {}]) =>
      service.appointmentCue('fish', nonce, epoch, packet);
  Future<int> count(String key) async =>
      (await db.rawQuery(
            'SELECT n FROM island_daily_counts WHERE fish=? AND metric=?',
            ['fish', 'appointment_$key'],
          )).firstOrNull?['n']
          as int? ??
      0;

  setUp(() async {
    now = DateTime.utc(2026, 12, 14, 7, 20);
    due = now.add(const Duration(minutes: 10)).millisecondsSinceEpoch;
    nonce = 'A';
    resting = busy = stale = false;
    line = '在港口散步';
    calls = [];
    meets = [meet()];
    ties = [];
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 9,
        onCreate: (d, _) => IslandStore.create(d),
      ),
    );
    store = IslandStore(open: () async => db);
    await store.save('fish', {'id': 'fish', 'state': 'ready'}, now);
    await store.setEnabled('fish', true);
    await store.autonomy('fish', true);
    host = _MeetingHost();
    service = IslandService(
      store: store,
      clock: () => now,
      dshTransport: host,
      resting: () async => resting,
      readCredential: () async => jsonEncode({
        'id': 'fish',
        'nonce': nonce,
        'token': 'fbo_testfixture',
      }),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        clock: () => now,
        open: () => MockClient((request) async {
          final path = request.url.pathSegments.last;
          calls.add(path);
          final data = switch (path) {
            'status' => {
              'fish_id': 'fish',
              'outside_state': 'in_town',
              'isle': {'here': true, 'open': true},
              'now_line': line,
            },
            'phone' => {
              'meets': meets,
              'threads': [
                {'text': '私人通信'},
              ],
            },
            'bonds' => {'ties': ties},
            'agency' => {'ok': true},
            _ => throw StateError('unexpected request $path'),
          };
          if (path == 'agency') {
            expect(request.method, 'POST');
            expect(jsonDecode(request.body), isEmpty);
          }
          return http.Response.bytes(
            utf8.encode(jsonEncode(data)),
            200,
            headers: {
              'content-type': 'application/json',
              if (stale && path == 'phone') 'x-town-stale': '1',
            },
          );
        }),
      ),
    );
    await service.synchronizeLineage('first');
    epoch = (await service.dshProfile())!['epoch'] as int;
    await online();
  });
  tearDown(() async => db.close());

  test(
    '15:30 accepted meeting gives one decision request, not a move or arrival',
    () async {
      await check();
      final note = await cue();
      expect(note, contains('15:30'));
      expect(note, contains('山间书店'));
      expect(note, contains('蓝胖子'));
      expect(note, contains('提前'));
      expect(jsonEncode(await service.dshProfile()), isNot(contains('私人通信')));
      await check();
      await online(1);
      await check();
      expect(calls.where((e) => e == 'agency'), hasLength(1));
      expect(calls.where((e) => e == 'bonds'), hasLength(1));
      expect(await count('confirmed'), 1);
      expect(await count('wake'), 1);
      expect(await count('urgent'), 1);
      expect(await count('arrived'), 0);
      await online(9);
      meets = [meet('started')];
      await check();
      expect(await count('arrived'), 1);
      expect(await cue(), isEmpty);
    },
  );
  test(
    'startup skip releases the reservation only before an actual request',
    () async {
      host.skipFirst = true;
      await check();
      expect(await count('wake'), 0);
      await online(1);
      await check();
      await online(1);
      await check();
      expect(calls.where((e) => e == 'agency'), hasLength(1));
      expect(host.attempts, 2);
      expect(await count('wake'), 1);
    },
  );
  test(
    'unknown upstream result does not free a wake or claim success',
    () async {
      host.uncertain = true;
      await check();
      await online(1);
      await check();
      expect(host.attempts, 1);
      expect(await count('wake'), 0);
    },
  );
  test('an owner session starting before the meeting takes priority', () async {
    await db.insert('island_sessions', {
      'ref': 'time_dsh_123',
      'fish': 'fish',
      'binding': nonce,
      'epoch': epoch,
      'begin_ms': due - 60000,
      'end_ms': due + 900000,
      'duration_ms': 0,
      'aim': '去港口',
      'destination': '港口',
    });
    await check();
    expect(host.attempts, 0);
    expect(calls, isNot(contains('status')));
    expect(await cue(), contains('尊重主人'));
  });
  test(
    'no appointment data or offline mode does not start rapid polling',
    () async {
      stale = true;
      await check();
      await online(1);
      await check();
      expect(calls, unorderedEquals(['phone', 'bonds']));
      await service.releaseDshLease();
      now = now.add(const Duration(minutes: 20));
      await check();
      expect(calls, hasLength(2));
      expect(host.attempts, 0);
    },
  );
  test('invitation and relationship reminders never schedule travel', () async {
    meets = [
      meet('proposed'),
      {...meet(), 'place': null, 'place_name': null},
      {...meet(), 'due': null},
    ];
    ties = [
      {'who_name': '邻居', 'kind': 'promise', 'due': due, 'what': '回一封信'},
    ];
    await check();
    final note = await cue({
      'reasons': ['meet_ask', 'promise_due'],
    });
    expect(note, contains('未接受'));
    expect(note, contains('回一封信'));
    expect(note, isNot(contains('山间书店')));
    expect(calls, unorderedEquals(['phone', 'bonds']));
    expect(await count('confirmed'), 0);
  });
  test(
    'verify fresh evidence, never re-awaken a cancellation or stale binding',
    () async {
      busy = true;
      await check();
      busy = false;
      nonce = 'B';
      expect(await cue(), isEmpty);
      nonce = 'A';
      await online(1);
      stale = true;
      await check();
      expect(await cue(), isEmpty);
      stale = false;
      meets = [meet('cancelled')];
      await online(1);
      await check();
      expect(await cue(), isEmpty);
      expect(calls, isNot(contains('agency')));
      await service.synchronizeLineage('restored');
      await check();
      expect(calls, isNot(contains('agency')));
    },
  );
  test('keep sleep, owner movement and existing trips undisturbed', () async {
    resting = true;
    await check();
    expect(calls, isEmpty);
    resting = false;
    line = '正前往海边';
    await check();
    line = '在山间书店';
    await online(1);
    await check();
    line = '在广场';
    await store.decision(
      'fish',
      'owner',
      now,
      '步行 · 海边',
      '刚出发',
      state: '在路上',
      travel: '{}',
    );
    await online(1);
    await check();
    expect(calls, isNot(contains('agency')));
    expect(calls.where((e) => e == 'status'), hasLength(2));
    expect(await count('arrived'), 0);
  });
  test(
    'match only submitted answer targets, including a nested wake plan',
    () async {
      busy = true;
      await check();
      await service.recordAppointmentPlan('fish', epoch, {
        'answer': jsonEncode({
          'world': {'do': 'walk', 'to': '港口'},
          'thought': '山间书店',
        }),
      });
      expect(await count('planned'), 0);
      await service.recordAppointmentPlan('fish', epoch, {
        'answer': jsonEncode({
          'wake': {
            'choice': 'plan',
            'plan': {
              'stops': [
                {'go': 'B-261', 'do': 'look'},
              ],
            },
          },
        }),
      });
      expect(await count('planned'), 1);
      busy = false;
      await online(1);
      await check();
      expect(calls, isNot(contains('agency')));
      expect(await count('arrived'), 0);
    },
  );
}
