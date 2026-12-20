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


  for(final mode in ['accepted','proposed','cancelled','started','stale','asleep','already','nearby','planonly','negated','otherBusy','overlap','different','promise','promiseCancelled','promiseConflict']){
    test('AUD6 social meeting $mode',() async{
      if(['proposed','cancelled','started'].contains(mode)) meets=[meet(mode)];
      if(mode=='stale') stale=true;
      if(mode=='asleep') resting=true;
      if(mode=='already') line='在山间书店';
      if(mode=='nearby') line='在山间书店旁的花店';
      if(mode=='planonly') line='在码头，打算晚点去山间书店';
      if(mode=='negated') line='在港口，尚未到达山间书店';
      if(mode=='otherBusy') line='正在前往花店';
      if(mode=='overlap'||mode=='different'){
        meets.add({...meet(),'meet_id':'meet2','with':'小橙子','due':due~/1000+240,
            'place_name':'灯塔公园','place':'B-0199'});
        if(mode=='different')line='在山间书店';
      }
      if(mode.startsWith('promise')){
        meets=[];
        ties=[{'kind':'promise','who_name':'小橙子','what':switch(mode){
          'promiseCancelled'=>'今天不去灯塔公园见面了',
          'promiseConflict'=>'今天不去灯塔公园见面，明天再约',
          _=>'今天一起去灯塔公园见面'},'due':due~/1000}];
      }
      await check();
      final initial=await cue();
      final early=host.attempts;
      if(mode=='otherBusy')line='在花店';
      if(mode!='asleep'){await online(1);await check();}
      final second=host.attempts;
      if(['accepted','overlap','different','proposed'].contains(mode)){
        await online(10);
        await check();
      }
      final journal=(await db.rawQuery("SELECT name FROM sqlite_master WHERE name='island_meeting_checks'")).isNotEmpty ? await db.query('island_meeting_checks') : <Map<String,Object?>>[];
      print('AUD6 social meeting=$mode wake=$early/$second/${host.attempts} agency=${calls.where((e)=>e=="agency").length} count=${await count("confirmed")}/${await count("arrived")} cue=${initial.contains("山间书店")}/${initial.contains("灯塔公园")} marked=${journal.map((e)=>e["requested"]).toList()}');
    });
  }
  for(final mode in ['matching','changed','proposed','cancelled','busy','other']){
    test('AUD6 social change $mode',()async{
      busy=true;await check();busy=false;
      if(mode=='other'||mode=='matching'){
        await service.recordAppointmentPlan('fish',epoch,{'answer':{'world':{'do':'walk','to':mode=='other'?'其他书店':'山间书店'}}});
      }
      if(mode=='changed')meets=[{...meet(),'place':'B-2','place_name':'灯塔公园'}];
      if(mode=='proposed'||mode=='cancelled')meets=[meet(mode)];
      if(mode=='busy')busy=true;
      await online(1);await check();
      final first=host.attempts;
      await online(1);busy=false;await check();
      print('AUD6 social change=$mode wake=$first/${host.attempts} cue=${(await cue()).contains("灯塔公园")} planned=${await count("planned")}');
    });
  }

  const lunch = {
    'kind': 'promise',
    'who_name': '邻居',
    'what': '中午一起去海湾餐厅吃饭',
    'when_zh': '今天（12月15日）',
  };
  Future<void> atLunch() async {
    meets = [];
    ties = [
      {...lunch},
    ];
    await online(20 * 60 + 30); // Beijing 11:50 the following day.
  }

  for (final midnight in [false, true]) {
    test(
      'lunch promise, midnight marker $midnight, asks for one decision',
      () async {
        await atLunch();
        if (midnight) {
          ties.first['due'] =
              DateTime.utc(2026, 12, 14, 16).millisecondsSinceEpoch ~/ 1000;
        }
        await check();
        final note = await cue();
        expect(note, contains('海湾餐厅'));
        expect(note, contains('未约定具体钟点'));
        expect(note, isNot(contains('12:00')));
        expect(note, isNot(contains('00:00')));
        expect(calls, containsAll(['phone', 'bonds', 'status', 'agency']));
        expect(host.attempts, 1);
        expect(await count('confirmed'), 0);
        expect(await count('arrived'), 0);
        await online(10);
        await check();
        expect(host.attempts, 1);
        await online(95);
        await check();
        expect(await cue(), isEmpty);
      },
    );
  }
  test(
    'vague, past, canceled and changed promises cannot schedule lunch',
    () async {
      await atLunch();
      ties = [
        {...lunch, 'when_zh': '今天（12月14日）'},
        {...lunch, 'when_zh': ''},
        {...lunch, 'state': 'cancelled'},
        {...lunch, 'what': '一起去海湾餐厅吃饭'},
        {
          ...lunch,
          'due': now.add(const Duration(hours: 3)).millisecondsSinceEpoch,
        },
      ];
      await check();
      expect(await cue(), isEmpty);
      expect(host.attempts, 0);
    },
  );
  test(
    'only a scheduled time in the current Beijing day can refine a date',
    () async {
      await atLunch();
      ties = [
        {...lunch, 'when_zh': '今天 12:15'},
      ];
      await check();
      expect(await cue(), contains('12:15'));
      expect(host.attempts, 0);
      await online(10);
      line = '在海湾餐厅';
      await check();
      expect(calls, contains('status'));
      expect(host.attempts, 0);
      await online(10);
      line = '在港口';
      ties.clear();
      await check();
      expect(await cue(), isEmpty);
      expect(host.attempts, 0);
    },
  );
  test('a formal meeting replaces the same informal lunch reminder', () async {
    await atLunch();
    due = now.add(const Duration(minutes: 10)).millisecondsSinceEpoch;
    meets = [
      {...meet(), 'with': '邻居', 'place_name': '海湾餐厅', 'what': '吃饭'},
    ];
    await check();
    final note = await cue();
    expect(note, contains('小手机已确认'));
    expect(note, isNot(contains('关系约定')));
    expect(host.attempts, 1);
    await online(20);
    await check();
    expect(await cue(), isEmpty);
    expect(host.attempts, 1);
  });
  test(
    'a submitted social outing plan already covers the lunch wake',
    () async {
      await atLunch();
      busy = true;
      await check();
      await service.recordAppointmentPlan('fish', epoch, {
        'answer': jsonEncode({
          'world': {'do': 'walk', 'to': '海湾餐厅'},
        }),
      });
      busy = false;
      await online(10);
      await check();
      expect(await count('planned'), 1);
      expect(await count('confirmed'), 0);
      expect(host.attempts, 0);
    },
  );
  test(
    'relationship event accepts both timestamp units and hides date anchors',
    () async {
      final localMidnight = DateTime.utc(2026, 12, 14, 16);
      expect(
        islandMeetingNoticeTime(localMidnight.millisecondsSinceEpoch),
        '2026-12-15',
      );
      final lunchTime = localMidnight
          .add(const Duration(hours: 12))
          .millisecondsSinceEpoch;
      expect(islandMeetingNoticeTime(lunchTime), '2026-12-15 12:00');
      expect(islandMeetingNoticeTime(lunchTime ~/ 1000), '2026-12-15 12:00');
    },
  );
  for (final kind in ['go', 'walk']) {
    test(
      'only a newer confirmed arrival supersedes an open $kind trip',
      () async {
        final at = now.millisecondsSinceEpoch;
        final record = {
          'fish': 'fish',
          'binding': nonce,
          'epoch': epoch,
          'born': at - 20 * 60000,
          'expires': at + 3600000,
          'kind': kind,
          'phase': 'submitting',
          'aim': '去港口',
          'destination': '港口',
        };
        await db.insert('island_wishes', {...record, 'ref': 'old'});
        await store.decision(
          'fish',
          'old',
          now.subtract(const Duration(minutes: 20)),
          '驾车 · 港口',
          '原单未核对',
          state: '待核对',
          travel: '{}',
        );
        await db.insert('island_wishes', {
          ...record,
          'ref': 'new',
          'born': at - 8 * 60000,
          'kind': 'walk',
          'phase': 'closed',
          'aim': '去公园',
          'destination': '公园',
          'result': '岛服回执：没办成。',
        });
        await check();
        expect(calls, isNot(contains('status')));
        await db.update('island_wishes', {
          'result': '岛服确认了这趟路程。所在地点：公园。',
        }, where: "ref='new'");
        await online(1);
        line = '正在前往别处';
        await check();
        expect(calls, contains('status'));
        expect(host.attempts, 0);
        await online(1);
        line = '在公园';
        await check();
        expect(host.attempts, 1);
        expect(
          (await db.query('island_wishes', where: "ref='old'")).single['phase'],
          'submitting',
        );
      },
    );
  }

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
