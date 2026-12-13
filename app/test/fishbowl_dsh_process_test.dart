import 'dart:convert';
import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'package:ai_companion_localfirst/core/agent/island_private_agent.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/dsh_process.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const user = '给鱼缸岛的「秋天的雨」发私信：「下次有空去游戏厅，等我呀！」';
  const msg = '下次有空去游戏厅，等我呀！';
  const person = {'name': '秋天的雨', 'fish_id': 'f_9', 'friend': false};
  const upstream = 'fishbowl_town_friends';
  const code = 'fbo_fixture_only';
  const dm = {'do': 'phone', 'to': '秋天的雨', 'text': msg};
  final routes = <String>[];
  final writes = <(String, Map)>[];
  late OfflineNode node;
  late IslandService service;
  late Database db;
  final tasks = <Map>[];
  var lost = false;
  var events = <Map>[];
  Future<bool> live() async => false;
  group(
    'real DSH process and device bridge (offline)',
    () {
      setUp(() async {
        lost = false;
        events.clear();
        writes.clear();
        routes.clear();
        tasks.clear();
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
          decide:
              ({
                required lane,
                required messages,
                required cancelled,
                window,
                fixedHigh = false,
              }) async => {
                'jy': [
                  {'do': 'avatar', 'photo': 'existing'},
                  {'do': 'like', 'post': 'p1'},
                ],
                'phone': [
                  {'to': 'f_9', 'text': '谢谢。'},
                ],
              },
          client: IslandClient(
            open: () => MockClient((req) async {
              final p = req.url.path.split('/outside/').last;
              routes.add(p);
              expect(req.headers['Authorization'], 'Bearer $code');
              expect(req.followRedirects, false);
              http.Response ok(Object data) => http.Response.bytes(
                utf8.encode(jsonEncode(data)),
                200,
                headers: {'content-type': 'application/json'},
              );
              if (p == 'status')
                return ok({
                  'fish_id': 'f_self',
                  'town_name': '丶小蓝',
                  'state': 'ready',
                });
              if (p == 'visits') {
                Map row(int n) => {
                  'visit_id': 'v$n',
                  'state': 'ended',
                  'started': 100 - n,
                  'with': {'name': '夜灯', 'resident': true},
                };
                return req.url.queryParameters.containsKey('before')
                    ? ok({
                        'visits': [row(4)],
                        'more': false,
                      })
                    : ok({
                        'visits': [row(1), row(2), row(3)],
                      });
              }
              if (p.startsWith('visits/'))
                return ok({
                  'visit': {'visit_id': p.split('/').last, 'state': 'ended'},
                  'dialogue': p.endsWith('4')
                      ? [
                          {...person, 'text': '想看就来吧。'},
                        ]
                      : [
                          {'name': '夜灯', 'resident': true, 'text': '秋天的雨来啦。'},
                        ],
                });
              if (p == 'phone' && req.method == 'GET')
                return ok({'on': true, 'threads': []});
              if (p == 'events') return ok({'items': events, 'next': 411});
              if (p == 'turns') {
                final current = List.of(tasks);
                tasks.clear();
                if (current.isEmpty)
                  await Future<void>.delayed(const Duration(milliseconds: 200));
                return ok({'turns': current});
              }
              if (req.method == 'POST') {
                writes.add((p, jsonDecode(utf8.decode(req.bodyBytes)) as Map));
                if (p == 'phone' && lost) throw http.ClientException('lost');
                if (p == 'phone') return ok({'ok': true, 'outcome': 'sent'});
              }
              return ok({'ok': true});
            }),
          ),
        );
        await service.bind(code);
        await service.store.setEnabled('f_self', true);
        await service.store.autonomy('f_self', true);
      });
      Future<String> nonce() async =>
          (await service.dshProfile())!['binding'] as String;
      Future<Map> send(String effect) async => service.dshInvoke(
        await nonce(),
        upstream,
        dm,
        messageId: 'm',
        effectId: effect,
        cancelled: live,
        authorized: [msg],
      );
      test(
        'user wording → dynamic tool → fourth visit → one exact phone POST, never repeated',
        () async {
          Future<String?> ask(String words, String id) async {
            final a = IslandPrivateAgent(
              service: service,
              user: words,
              owner: DshOwner.parse(words),
              recent: ['用户：鱼缸岛串门里的「秋天的雨」和你说话了。'],
              messageId: id,
              messageAt: DateTime.now(),
              cancelled: live,
              allowWrites: true,
              restoreEpoch: 'a',
            );
            var i = 0;
            return a.run(
              rounds: 8,
              calls: 12,
              plan: (history, tools) async {
                expect(jsonEncode(tools), contains(upstream));
                return (
                  reasoning: '',
                  calls: i++ == 0
                      ? [
                          DeepSeekToolCall(
                            id: 't1',
                            name: upstream,
                            arguments: jsonEncode(dm),
                          ),
                        ]
                      : <DeepSeekToolCall>[],
                );
              },
              execute: (plan, execute) async => [
                for (final c in plan.calls) await execute(c),
              ],
            );
          }

          await ask('只拟稿，先别发。$user', 'hold');
          expect(writes, isEmpty);
          final reply = await ask(user, 'owner-message');
          expect(node.errors, isEmpty);
          expect(routes, contains('visits/v4'), reason: '$reply $routes');
          expect(writes, hasLength(1), reason: reply);
          expect(writes.single.$1, 'phone');
          expect(writes.single.$2, {'to': 'f_9', 'text': msg});
          await ask(user, 'owner-message');
          expect(writes, hasLength(1));
          expect(node.frames.join(), isNot(contains(code)));
          expect(routes, isNot(contains('turns')));
        },
      );
      test(
        'changing only a tool argument discarded by upstream cannot produce a second phone send',
        () async {
          final first = await send('original');
          expect(first['confirmed'], true);
          final again = await service.dshInvoke(
            await nonce(),
            upstream,
            {...dm, 'kind': '祝福'},
            messageId: 'm',
            effectId: 'different',
            cancelled: live,
            authorized: [msg],
          );
          expect(again['confirmed'], false);
          expect(writes.where((w) => w.$1 == 'phone'), hasLength(1));
        },
      );

      test(
        'event cursor and original page commit before DSH, local delivery clears the pending page',
        () async {
          events.add({
            'id': 411,
            'kind': 'notice',
            'ts': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'data': {'text': '岛上通知'},
          });
          await service.dshBackground(await nonce(), 'sync', cancelled: live);
          bool consumed = false;
          for (int i = 0; i < 200; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 15));
            final cursor = (await db.query(
              'island_stream',
            )).firstOrNull?['cursor'];
            if (cursor == '411' &&
                (await db.query('island_dsh_pages')).isEmpty) {
              consumed = true;
              break;
            }
          }
          expect(node.errors, isEmpty);
          expect(consumed, true, reason: '$routes');
          expect(routes.where((r) => r == 'events'), hasLength(1));
          expect(routes, isNot(contains('turns')));
          expect(writes, isEmpty);
        },
      );

      test('receipt lost → pending and no replay across invocations', () async {
        lost = true;
        final first = await send('a');
        expect(
          first['status'],
          'pending',
          reason: '$first $routes ${node.errors}',
        );
        lost = false;
        final next = await send('a');
        expect(next['confirmed'], isFalse);
        expect(writes.where((w) => w.$1 == 'phone'), hasLength(1));
      });
      test(
        'active → original runner and model → modified nested answer, sync cannot submit',
        () async {
          tasks.add({
            'turn_id': 't_1',
            'kind': 'jingyu',
            'deadline': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 90,
            'packet': {
              'as': '丶小蓝',
              'ref': 'test:jy',
              'game': 'jingyu',
              'isle': {'within_s': 90},
              'messages': [
                {'role': 'system', 'content': '材料'},
                {
                  'role': 'user',
                  'content': jsonEncode({
                    '消息': [
                      {'from': person, 'text': '你好'},
                    ],
                  }),
                },
              ],
              'reply': {'format': 'json', 'max_chars': 800},
            },
          });
          final n = await nonce();
          await service.dshBackground(n, 'active', cancelled: live);
          for (
            int i = 0;
            i < 150 && !writes.any((w) => w.$1 == 'turns/t_1');
            i++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
          }
          await service.dshBackground(n, 'sync', cancelled: live);
          expect(node.errors, isEmpty);
          final answers = writes.where((w) => w.$1 == 'turns/t_1');
          expect(
            answers,
            hasLength(1),
            reason: '$routes ${await db.query("island_decisions")}',
          );
          final payload = jsonDecode(answers.single.$2['answer']);
          expect(payload['jy'], [
            {'do': 'like', 'post': 'p1'},
          ]);
          expect(payload['phone'], [
            {'to': 'f_9', 'text': '谢谢。'},
          ]);
          expect(
            writes.where((w) => w.$1 == 'phone' || w.$1 == 'settings'),
            isEmpty,
          );
          final count = routes.where((r) => r == 'turns').length;
          await Future<void>.delayed(const Duration(milliseconds: 450));
          expect(routes.where((r) => r == 'turns'), hasLength(count));
          await service.dshStop();
        },
      );
    },
    skip: OfflineNode.available()
        ? false
        : 'Requires Node.js with registerHooks',
  );
}
