import 'dart:convert';
import 'package:ai_companion_localfirst/core/agent/dsh_app_tools.dart';
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_time_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/dsh_process.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('timed walks keep future and non-scalar official parameters', () {
    const move = {'do': 'walk', 'to': '书店'};
    for (final how in ['开车', '步行', '岛上的新方式', 2, false]) {
      final world = {...move, 'how': how};
      for (final args in [
        world,
        {'world': world},
        {'world': jsonEncode(world)},
        {
          'world': {'world': world},
        },
      ]) {
        expect(IslandTimeRequest.walkDestination(args), '书店');
      }
      expect(
        IslandTimeRequest.walkDestination({...world, 'photo': true}),
        '书店',
      );
    }
    for (final how in [
      null,
      {'do': 'buy'},
      ['开车'],
    ]) {
      expect(IslandTimeRequest.walkDestination({...move, 'how': how}), '书店');
    }
  });

  test(
    'only an immediate owner invitation borrows fifteen minutes of rest',
    () {
      final now = DateTime.utc(2026, 12, 14, 17);
      int? minutes(String s, {bool resting = true}) =>
          IslandTimeRequest.forChat(
            DshOwner.parse(s).header,
            now,
            resting: resting,
          )?.minutes;
      for (final text in ['现在去鱼缸岛逛逛', '你去岛上玩吧', '去鱼缸岛的书店坐坐', '上岛']) {
        expect(minutes(text), 15, reason: text);
        expect(minutes(text, resting: false), isNull);
      }
      for (final text in [
        '去鱼缸岛逛逛吗？',
        '别去鱼缸岛',
        '她说去岛上玩',
        '私信阿鲸，说“现在去鱼缸岛逛逛”',
        '我去岛上走走',
      ]) {
        expect(minutes(text), isNull, reason: text);
      }
      expect(minutes('去鱼缸岛玩两小时'), 120);
      for (final words in ['明天去鱼缸岛逛逛', '明天去鱼缸岛玩两小时']) {
        final scheduled = IslandTimeRequest.forChat(words, now, resting: true);
        expect(scheduled?.start, DateTime.utc(2026, 12, 16), reason: words);
      }
      expect(IslandTimeRequest.destinationOf('去书店坐坐'), '书店');
      expect(
        IslandTimeRequest.destinationOf('去鱼缸岛玩', request: '去鱼缸岛的旧书铺玩两小时'),
        '旧书铺',
      );
      expect(IslandTimeRequest.destinationOf('去「旧书铺」走走'), '旧书铺');
      expect(IslandTimeRequest.destinationOf('去 B-082 坐坐'), 'B-082');
      expect(IslandTimeRequest.destinationOf('去鱼缸岛玩两小时'), '');
    },
  );

  late IslandService service;
  late Database db;
  late DateTime now;
  late String nonce;
  late int epoch;
  late OfflineNode node;
  final posts = <(String, Map)>[];
  final events = <Map>[];
  final turns = <Map>[];
  var immediate = false;
  Map? response;
  Map? appearance;
  final receipts = <Map>[];
  Future<bool> live() async => false;
  const fish = 'f_test';
  final go = {'plan': '去书店坐坐', 'wish': '想请你去书店看看'};
  const goTool = 'fishbowl_town_go';
  Future<List<Map>> query(String table) async => db.query(table);
  const castle = '西峰城堡';
  const number = 'B-0837';
  Future<Map> look(String spot) => service.dshInvoke(
    nonce,
    'fishbowl_isle_look',
    {'topic': '样子', 'spot': spot},
    messageId: 'm',
    effectId: 'look_$spot',
    cancelled: live,
  );
  Future<Map> visit(String to) => service.dshInvoke(
    nonce,
    'fishbowl_isle_act',
    {
      'world': {'do': 'walk', 'to': to},
    },
    messageId: 'm',
    effectId: 'walk_A',
    cancelled: live,
  );
  DshAppTools local(String text, {bool resting = false, String id = 'm'}) =>
      DshAppTools(
        service: service,
        owner: DshOwner.parse(text),
        nonce: nonce,
        messageId: id,
        at: now,
        stopped: live,
        attach: null,
        recent: [],
        resting: resting,
      );
  Map arrival(String where, {String? tid, String? ref, String? rid}) => {
    'ok': true,
    'state': 'done',
    'fish_id': fish,
    'action': 'isle:walk',
    'receipt_id': rid ?? 'receipt_1',
    'ts': now.millisecondsSinceEpoch ~/ 1000,
    'where': {'spot_name': where},
    'facts': '已经到达$where。',
    'turn_id': ?tid,
    'ref': ?ref,
  };
  Future<void> sync(List<Map> updates) async {
    now = now.add(const Duration(minutes: 6));
    receipts
      ..clear()
      ..addAll(updates);
    await service.syncReceiptsOnce();
  }

  group(
    'official plugin trip handoff',
    () {
      setUp(() async {
        now = DateTime.now();
        immediate = false;
        response = null;
        appearance = null;
        posts.clear();
        turns.clear();
        events.clear();
        receipts.clear();
        node = OfflineNode();
        await node.open();
        db = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            singleInstance: false,
            version: 13,
            onCreate: (db, _) => IslandStore.create(db),
          ),
        );
        addTearDown(() async {
          await node.dispose();
          await db.close();
        });
        String? binding;
        service = IslandService(
          store: IslandStore(open: () async => db),
          dshTransport: node,
          readCredential: () async => binding,
          writeCredential: (s) async => binding = s,
          eraseCredential: () async => binding = null,
          clock: () => now,
          decide:
              ({
                required lane,
                required messages,
                required cancelled,
                window,
                fixedHigh = false,
              }) async => {
                'action': 'none',
                'next_wake': 20,
                'plan': {
                  'stops': [
                    {'go': '广场', 'do': 'look', 'stay': 5},
                    {'go': '书店', 'do': 'look', 'stay': 10},
                  ],
                },
              },
          client: IslandClient(
            open: () => MockClient((req) async {
              final p = req.url.path.split('/outside/').last;
              http.Response ok(Object body) => http.Response.bytes(
                utf8.encode(jsonEncode(body)),
                200,
                headers: {'content-type': 'application/json'},
              );
              if (p == 'status') {
                return ok({
                  'fish_id': fish,
                  'town_name': '小蓝',
                  'state': 'ready',
                });
              }
              if (p == 'turns') {
                final data = List.of(turns);
                turns.clear();
                if (data.isEmpty) {
                  await Future<void>.delayed(const Duration(milliseconds: 100));
                }
                return ok({'turns': data});
              }
              if (p == 'events') return ok({'items': events, 'next': 108});
              if (p == 'receipts') return ok({'receipts': receipts});
              if (req.method == 'POST') {
                final b = jsonDecode(utf8.decode(req.bodyBytes)) as Map;
                posts.add((p, b));
                if (p == 'isle/look' && appearance != null)
                  return ok(appearance!);
                if (p == 'isle/act' && response != null) return ok(response!);
                if (p == 'isle/act' && immediate) {
                  return ok({
                    'ok': true,
                    'receipt': arrival('书店', ref: b['ref'] as String),
                  });
                }
                if (p == 'isle/act') {
                  return ok({'ok': true, 'code': 'queued', 'text': '正在前往书店'});
                }
                if (p == 'agency') {
                  turns.add({
                    'turn_id': 't_trip',
                    'kind': 'agency',
                    'deadline': now.millisecondsSinceEpoch ~/ 1000 + 90,
                    'packet': {
                      'as': '小蓝',
                      'ref': 'agent:hop',
                      'game': 'agency',
                      'isle': {'within_s': 90},
                      'messages': [
                        {'role': 'system', 'content': '材料'},
                        {'role': 'user', 'content': '拿主意'},
                      ],
                      'reply': {'format': 'json', 'max_chars': 800},
                    },
                  });
                  return ok({'ok': true}); // /agency has no turn ID.
                }
              }
              return ok({'ok': true});
            }),
          ),
        );
        await service.bind('fbo_fixture_only');
        await service.store.setEnabled(fish, true);
        await service.store.autonomy(fish, true);
        final profile = (await service.current())!;
        nonce = profile['binding'] as String;
        epoch = profile['epoch'] as int;
      });
      test(
        'an unseen arrival between planning and committing cannot be acknowledged',
        () async {
          const user = '鱼缸岛，去书店，到了回复我';
          final agent = IslandPrivateAgent(
            service: service,
            owner: DshOwner.parse(user),
            user: user,
            recent: const [],
            messageId: 'arrival-race',
            messageAt: now,
            cancelled: live,
            allowWrites: true,
          );
          await agent.run(
            rounds: 1,
            calls: 1,
            plan: (history, tools) async => (
              reasoning: '',
              calls: [
                DeepSeekToolCall(
                  id: 'one',
                  name: 'fishbowl_isle_act',
                  arguments: jsonEncode({
                    'world': {'do': 'walk', 'to': '书店'},
                  }),
                ),
              ],
            ),
            execute: (plan, run) async => [await run(plan.calls.single)],
          );
          final ref = posts.single.$2['ref'] as String;
          expect(
            (await query('island_wishes')).single['phase'],
            isNot('closed'),
          );
          await sync([arrival('书店', ref: ref)]);
          await agent.committed('我还在路上，到了书店给你消息。');
          expect((await query('island_wishes')).single['report'], 'pending');
          // Even a draft reusing the name cannot acknowledge a receipt
          // that was never visible to the generation.
          await agent.committed('我已经到书店了。');
          expect((await query('island_wishes')).single['report'], 'pending');
        },
      );
      test(
        'an official walk remains open until a matching receipt; report only once',
        () async {
          final out = await service.dshInvoke(
            nonce,
            'fishbowl_isle_act',
            {
              'world': {'do': 'walk', 'to': '书店'},
            },
            messageId: 'm',
            effectId: 'walk_A',
            cancelled: live,
          );
          expect(out['confirmed'], false, reason: '$out');
          final ref = posts.single.$2['ref'] as String;
          final w = (await query('island_wishes')).single;
          expect(w['destination'], '书店');
          expect(w['turn_ref'], ref);
          expect(w['phase'], isNot('closed'));
          await sync([arrival('书店', ref: 'not_this_walk', rid: 'other')]);
          expect(
            (await query('island_wishes')).single['phase'],
            isNot('closed'),
          );
          final done = arrival('书店', ref: ref);
          await sync([done, done]);
          final result = (await query('island_wishes')).single;
          expect(result['report'], 'pending', reason: '$result');
          final stats =
              ((await service.diagnostics())['trips'] as List).single as Map;
          expect(stats['path'], 'direct');
          expect(stats['outcome'], 'arrived');
          expect(stats['receipt'], true);
          expect(stats['report'], 'pending');
          expect(jsonEncode(stats), isNot(contains('书店')));
          expect((await query('island_decisions')).single['state'], '已到达');
          final matching = (await query(
            'island_stories',
          )).where((r) => r['rid'] == 'confirmed:receipt_1');
          expect(matching.single['shared'], -1);
          final check = local('鱼缸岛到了吗');
          expect(
            (await check.run('app_island_status', {}, true))['text'],
            contains('书店'),
          );
          await check.committed('待会告诉你。', []);
          expect((await query('island_wishes')).single['report'], 'pending');
          await check.committed('我已经到了书店啦！', []);
          await sync([done]);
          expect((await query('island_wishes')).single['report'], 'sent');
          expect(posts, hasLength(1));
        },
      );
      test(
        'immediate user-visible arrival consumes only that exact trip report',
        () async {
          immediate = true;
          final out = await service.dshInvoke(
            nonce,
            'fishbowl_isle_act',
            {
              'world': {'do': 'walk', 'to': '书店'},
            },
            messageId: 'm',
            effectId: 'walk_B',
            cancelled: live,
          );
          final item = (await query('island_wishes')).single;
          expect(item['report'], 'pending', reason: '$out $item');
          final t = local('去书店')..observeTrip('walk_B');
          for (final answer in [
            '等我到了书店再回你。',
            '等到了书店会告诉你。',
            '我还在路上，到了书店给你消息。',
            '我到了书店之后就告诉你。',
            '我还没到书店。',
            '书店到了吗？',
            '我快到书店了。',
            '我到了码头，书店还远。',
          ]) {
            await t.committed(answer, []);
            expect(
              (await query('island_wishes')).single['report'],
              'pending',
              reason: answer,
            );
          }
          for (final answer in [
            '我到书店啦！',
            '我到了书店，没看到那本书。',
            '我到了书店。你想看哪本？',
            '我已经在书店了。',
            '书店到了！',
          ]) {
            expect(
              t.tripCovered(answer, item['result'] as String),
              isTrue,
              reason: answer,
            );
          }
          await t.committed('我到了广场。', []);
          expect((await query('island_wishes')).single['report'], 'pending');
          await t.committed('我已经到达书店了。', []);
          expect((await query('island_wishes')).single['report'], 'sent');
          expect(posts, hasLength(1));
        },
      );

      test(
        'confirmed building alias covers a later receipt and a mixed address',
        () async {
          appearance = {
            'ok': true,
            'where': {'building_id': number, 'building_name': castle},
          };
          await look(number);
          await visit('镜湖村的西峰城堡 B-0837');
          final ref = posts.last.$2['ref'] as String;
          final tripRef =
              (await query('island_wishes')).single['ref'] as String;
          await service.rememberTripScene(nonce, epoch, 'walk_A', '拱门');
          Future<String> scene() =>
              service.reportScene(fish, nonce, epoch, tripRef);
          expect(await scene(), isEmpty);
          final wrong = arrival(castle, ref: ref, rid: 'wrong');
          wrong['where'] = {'building_id': 'B-0912', 'building_name': castle};
          await sync([wrong]);
          expect(
            (await query('island_wishes')).single['phase'],
            isNot('closed'),
          );
          await sync([arrival(castle, ref: ref)]);
          final trip = (await query('island_wishes')).single;
          expect(trip['report'], 'pending');
          expect(trip['result'], contains(castle));
          expect(await scene(), '拱门');
          expect(
            await service.reportScene(fish, nonce, epoch + 1, tripRef),
            isEmpty,
          );
          expect((await query('island_decisions')).last['state'], '已到达');
        },
      );
      test('a lookup after departure cannot itself prove arrival', () async {
        await visit(castle);
        final ref = posts.last.$2['ref'] as String;
        appearance = {'ok': true, 'text': '西峰城堡 · B-0837'};
        await look(castle);
        expect((await query('island_wishes')).single['report'], '');
        await sync([arrival(number, ref: ref)]);
        expect((await query('island_wishes')).single['report'], 'pending');
      });
      test('a same-named building needs its exact number', () async {
        appearance = {'ok': true, 'text': '西峰城堡 · B-0837'};
        await look(number);
        await visit(number);
        final ref = posts.last.$2['ref'] as String;
        appearance = {'ok': true, 'text': '西峰城堡 · B-0912'};
        await look('B-0912');
        await sync([arrival(castle, ref: ref, rid: 'which')]);
        expect((await query('island_wishes')).single['phase'], isNot('closed'));
        await sync([arrival(number, ref: ref)]);
        expect((await query('island_wishes')).single['report'], 'pending');
      });
      test(
        'a verified name matches an immediate building number receipt',
        () async {
          appearance = {
            'ok': true,
            'building': {'id': number, 'name': castle},
          };
          await look(castle);
          response = {'ok': true, 'receipt': arrival(number)};
          final out = await visit(castle);
          expect(out['stage'], '已到达');
          expect((await query('island_wishes')).single['report'], 'pending');
          final localTool = local('去西峰城堡')..observeTrip('walk_A');
          await localTool.committed('已经到达B-0912了。', []);
          expect((await query('island_wishes')).single['report'], 'pending');
          await localTool.committed('已经到达B-0837了。', []);
          expect((await query('island_wishes')).single['report'], 'sent');
        },
      );
      test(
        'a picture caption and adjacent plot cannot verify a building',
        () async {
          appearance = {
            'ok': true,
            'text': '西峰城堡附近有 B-0837 的商店',
            'pics': [
              {'alt': '西峰城堡 · B-0837'},
            ],
            'where': {'name': castle, 'lot': 'L-1773'},
          };
          await look(number);
          await visit(number);
          await sync([arrival(castle, ref: posts.last.$2['ref'] as String)]);
          expect(
            (await query('island_wishes')).single['phase'],
            isNot('closed'),
          );
        },
      );
      for (final state in ['completed', 'rejected', 'accepted']) {
        test(
          'direct walk with $state and no receipt ID preserves only the server status',
          () async {
            response = {'ok': state != 'rejected', 'state': state};
            await service.dshInvoke(
              nonce,
              'fishbowl_isle_act',
              {
                'world': {'do': 'walk', 'to': '书店'},
              },
              messageId: 'm',
              effectId: 'direct',
              cancelled: live,
            );
            final w = (await query('island_wishes')).single;
            expect(w['receipt'], '');
            expect(
              w['report'],
              state == 'accepted' ? '' : 'pending',
              reason: '$w',
            );
            expect(
              w['result'].toString().contains('岛服确认了这趟路程'),
              state == 'completed',
            );
          },
        );
      }
      for (final timed in [true, false]) {
        test(
          'go timed=$timed correlates a journal entry and multiple stops',
          () async {
            final localTool = local('现在去鱼缸岛的书店坐坐', resting: timed);
            expect(localTool.handlesTrip(goTool, go), timed);
            if (timed) {
              expect(
                (await localTool.run(goTool, go, true))['text'],
                contains('15 分钟'),
              );
              await localTool.run('app_island_timer', {'aim': '去书店坐坐'}, true);
              final session = (await service.readActiveSession())!;
              expect(session.destination, '书店');
              expect((await query('island_sessions')), hasLength(1));
              await service.acquireDshLease(nonce, epoch, 'active');
              await service.recordDshPoll(fish, epoch, status: 200);
              await service.tickIslandSession(online: true);
            }
            await service.dshBackground(nonce, 'active', cancelled: live);
            final mode = node.frames
                .map(jsonDecode)
                .where((f) => f['method'] == 'setMode')
                .last;
            expect(mode['data']['ownerWakePending'] == true, timed);
            final active = await service.readActiveSession();
            Future<void> execute() async {
              if (timed) {
                await service.startDshSession(
                  cancelled: live,
                  sessionRef: active!.ref,
                );
              } else {
                await service.dshInvoke(
                  nonce,
                  goTool,
                  go,
                  messageId: 'm',
                  effectId: 'go_A',
                  cancelled: live,
                );
              }
            }

            await execute().timeout(
              const Duration(seconds: 8),
              onTimeout: () async {
                fail(
                  'Posts: $posts; errors: ${node.errors}; wishes: ${await query("island_wishes")}',
                );
              },
            );
            expect(posts.where((r) => r.$1 == 'agency'), hasLength(1));
            expect(posts.where((r) => r.$1 == 'turns/t_trip'), hasLength(1));
            expect(posts.toString(), isNot(contains('tripTag')));
            final w = (await query('island_wishes')).single;
            expect(w['destination'], '书店', reason: '$w');
            expect(w['turn_id'], 't_trip', reason: '$w');
            expect(w['phase'], isNot('closed'));
            if (timed) {
              expect((await query('island_sessions')).single['go_args'], '');
              expect(node.frames.any((f) => f.contains('想请你去书店看看')), true);
            }
            await sync([arrival('广场', tid: 't_trip', rid: 'not_this_stop')]);
            expect(
              (await query('island_wishes')).single['phase'],
              isNot('closed'),
            );
            expect(
              (await query(
                'island_decisions',
              )).where((r) => r['state'] == '已到达'),
              isEmpty,
            );
            await sync([arrival('书店', tid: 't_trip')]);
            final last = (await query('island_wishes')).single;
            expect(last['phase'], 'closed', reason: '$last');
            expect(last['report'], 'pending');
            expect(last['result'], contains('书店'));
            final decisions = await query('island_decisions');
            expect(
              decisions.where((r) => r['state'] == '已到达'),
              hasLength(2),
              reason: '$decisions',
            );
            if (timed) {
              expect((await query('island_sessions')).single['arrived'], 1);
            }
          },
        );
      }
      for (final (first, how) in const [
        (true, null),
        (false, null),
        (true, '开车'),
        (false, '开车'),
      ]) {
        test(
          'scheduled walk first=$first how=$how uses exactly one official launch at owner time',
          () async {
            const act = 'fishbowl_isle_act';
            final args = {
              'world': {
                'do': 'walk',
                'to': '书店',
                'how': ?how,
                'new_flag': {'setting': 1},
              },
            };
            final tool = local('明天上午10点去鱼缸岛书店玩两小时');
            expect(tool.handlesTrip(act, args), true);
            expect(
              tool.handlesTrip(act, {
                'world': {'do': 'walk', 'to': '书店', 'photo': true},
              }),
              true,
            );
            expect(
              tool.handlesTrip(act, {
                'world': {'do': 'gift', 'to': '书店'},
              }),
              false,
            );
            expect(
              tool.handlesTrip('fishbowl_town_friends', {'do': 'phone'}),
              false,
            );
            Future<Map> walk() => tool.run(act, args, true);
            Future<Map> timer() => tool.run('app_island_timer', {
              'aim': '去书店坐坐',
              'destination': '书店',
            }, true);
            final a = await (first ? walk() : timer());
            final b = await (first ? timer() : walk());
            expect(a['text'], b['text']);
            expect((await query('island_sessions')), hasLength(1));
            if (how != null) {
              await tool.run(act, {
                'world': {'do': 'walk', 'to': '书店', 'how': '步行'},
              }, true);
              final saved = (await query('island_sessions')).single['go_args'];
              expect(jsonDecode(saved as String), args);
            }
            expect(await service.readActiveSession(), isNull);
            expect(posts, isEmpty);
            final start =
                (await query('island_sessions')).single['begin_ms'] as int;
            now = DateTime.fromMillisecondsSinceEpoch(start);
            final active = (await service.readActiveSession())!;
            await service.acquireDshLease(nonce, epoch, 'active');
            await service.recordDshPoll(fish, epoch, status: 200);
            await service.tickIslandSession(online: true);
            Future<void> run() => service.startDshSession(
              cancelled: live,
              sessionRef: active.ref,
            );
            await Future.wait([
              run(),
              run(),
            ]).timeout(const Duration(seconds: 12));
            await run();
            expect(
              posts.where((r) => ['agency', 'isle/act'].contains(r.$1)),
              hasLength(1),
            );
            final w = (await query('island_wishes')).single;
            expect(w['kind'], 'walk');
            expect(posts.single.$2['world'], args['world']);
            await sync([arrival('书店', ref: posts.single.$2['ref'] as String)]);
            expect((await query('island_sessions')).single['arrived'], 1);
            expect((await query('island_wishes')).single['report'], 'pending');
          },
        );
      }
      test(
        'same-version database opens and cancelled timers wipe pending go arguments',
        () async {
          await db.execute('DROP TRIGGER island_end_go_args');
          await db.execute('ALTER TABLE island_sessions DROP COLUMN go_args');
          await IslandStore.prepareDsh(db);
          await IslandStore.prepareDsh(db);
          final tool = local('明天上午10点去鱼缸岛书店玩两小时');
          expect(tool.handlesTrip(goTool, go), true);
          await tool.run(goTool, go, true);
          expect(
            (await query('island_sessions')).single['go_args'],
            isNotEmpty,
          );
          await service.store.autonomy(fish, false);
          expect((await query('island_sessions')).single['go_args'], '');
          expect(posts, isEmpty);
        },
      );
    },
    skip: OfflineNode.available() ? false : 'requires Node with registerHooks',
  );
}
