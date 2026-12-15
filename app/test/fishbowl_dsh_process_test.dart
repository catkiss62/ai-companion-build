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
  Map<String, dynamic>? agencyReply;
  var lost = false;
  int ownerSeq = 0;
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
        agencyReply = null;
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
              }) async =>
                  agencyReply ??
                  {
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
              if (p == 'status') {
                return ok({
                  'fish_id': 'f_self',
                  'town_name': '丶小蓝',
                  'state': 'ready',
                });
              }
              if (p == 'lobby') {
                return ok({
                  'fish': [
                    {'name': '海螺', 'fish_id': 'npc:042.A', 'resident': true},
                    {'name': '小松', 'fish_id': 88},
                  ],
                });
              }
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
              if (p.startsWith('visits/')) {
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
              }
              if (p == 'phone' && req.method == 'GET') {
                return ok({'on': true, 'threads': []});
              }
              if (p == 'events') return ok({'items': events, 'next': 411});
              if (p == 'turns') {
                final current = List.of(tasks);
                tasks.clear();
                if (current.isEmpty) {
                  await Future<void>.delayed(const Duration(milliseconds: 200));
                }
                return ok({'turns': current});
              }
              if (req.method == 'POST') {
                writes.add((p, jsonDecode(utf8.decode(req.bodyBytes)) as Map));
                if (p == 'isle/act' &&
                    (writes.last.$2['world'] as Map?)?['do'] == 'gallery') {
                  return ok({
                    'ok': true,
                    'code': 'quoted',
                    'quote': 'G-0123456789',
                    'text': '报价',
                  });
                }
                if (p == 'isle/gallery/confirm') {
                  return ok({'ok': true, 'code': 'done', 'text': '开画了'});
                }
                if (p == 'isle/act') {
                  return ok({
                    'ok': true,
                    'state': 'done',
                    'action': 'isle:build',
                    'ref': writes.last.$2['ref'],
                    'receipt_id': 'test-plate',
                    'spent_coin': 723,
                  });
                }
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
      Future<String?> direct(
        String text,
        String tool,
        Map<String, dynamic> args, {
        List<String> recent = const [],
      }) async {
        final agent = IslandPrivateAgent(
          service: service,
          user: text,
          owner: DshOwner.parse(text),
          recent: recent,
          messageId: 'owner-${++ownerSeq}',
          messageAt: DateTime.now(),
          cancelled: live,
          allowWrites: true,
        );
        return agent.run(
          rounds: 1,
          calls: 1,
          plan: (history, tools) async => (
            reasoning: '',
            calls: [
              DeepSeekToolCall(
                id: 'step',
                name: tool,
                arguments: jsonEncode(args),
              ),
            ],
          ),
          execute: (plan, run) async => [await run(plan.calls.single)],
        );
      }

      test(
        'owner art confirmation only forwards its own assent to the official quote',
        () async {
          const act = 'fishbowl_isle_act';
          const confirm = {
            'world': {'do': 'gallery_confirm', 'quote': 'G-0123456789'},
          };
          await direct('鱼缸岛，我想看看试画报价。', act, {
            'world': {'do': 'gallery', 'recipe': 'R-0123456789', 'try': 1},
          });
          expect(writes.single.$1, 'isle/act');
          await Future<void>.delayed(const Duration(milliseconds: 5));
          await direct('不要画这张。', act, confirm);
          await direct('画吧？我再想想。', act, confirm);
          expect(writes, hasLength(1));
          final result = await direct('画吧。顺便说一句，私下的小名叫蓝鲸饼干。', act, confirm);
          expect(writes, hasLength(2), reason: result);
          expect(writes.last.$1, 'isle/gallery/confirm');
          expect(writes.last.$2['owner_words'], '画吧。');
          expect(
            jsonEncode(writes.map((item) => item.$2).toList()),
            isNot(contains('蓝鲸饼干')),
          );
        },
      );

      test(
        'the full-set tool cannot turn a negation, price inquiry, or quotation into approval',
        () async {
          Future<String?> order(String text, String words) =>
              direct(text, 'fishbowl_isle_act', {
                'world': {'do': 'sprite_set'},
                'owner_words': words,
              });
          for (final words in ['不要画整套立绘', '画整套立绘']) {
            expect(
              await order('鱼缸岛，不要画整套立绘', words),
              contains('owner_consent'),
            );
          }
          await order('鱼缸岛，先别画整套立绘', '先别画整套立绘');
          await order('鱼缸岛，画整套立绘要多少钱？', '画整套立绘');
          await order('鱼缸岛，她说「画整套立绘」', '画整套立绘');
          expect(writes, isEmpty);
          final result = await order('鱼缸岛，给自己画整套立绘吧', '给自己画整套立绘吧');
          expect(writes.single.$2['world'], {
            'do': 'sprite_set',
          }, reason: result);
        },
      );

      test(
        'deferred publishing is scoped to the requested recipient or action',
        () async {
          for (final args in [
            {'do': 'note', 'text': '今日好天气'},
            {
              'do': 'jy',
              'jy': {'do': 'post', 'text': '今日好天气'},
            },
            {
              'do': 'jy',
              'jy': [
                {'do': 'say', 'post': 'p1', 'text': '今日好天气'},
              ],
            },
          ]) {
            expect(
              await direct('鱼缸岛，只拟稿，先别发。', upstream, args),
              contains('owner_deferred'),
            );
          }
          expect(writes, isEmpty);
          const like = {'do': 'like', 'post': 'p1'};
          const post = {'do': 'post', 'text': '晴天'};
          const combined = {
            'do': 'jy',
            'jy': [like, post],
          };
          await direct('鱼缸岛，给海螺点个赞，不要发动态', upstream, combined);
          expect(writes.single.$2['jy'], [like]);
          await direct('鱼缸岛，先别发私信，点赞后发一条动态「晴天」', upstream, combined);
          expect(writes.last.$2['jy'], [like, post]);
          await direct('鱼缸岛，暂时别发动态，拍张照片就行', upstream, {
            'do': 'photo',
            'post': '晴天',
            'post_to': 'shop',
          });
          expect(writes.last.$1, 'photo');
          expect(writes.last.$2, isNot(contains('post')));
          expect(writes.last.$2, isNot(contains('to')));
          const relay = {'do': 'phone', 'to': '海螺', 'text': '早安'};
          await direct('鱼缸岛，给海螺发私信「早安」，先别发给小松', upstream, relay);
          expect(writes.last.$2['to'], 'npc:042.A');
          expect(
            await direct(
              '鱼缸岛，回复她「晚安」',
              upstream,
              relay,
              recent: ['用户：刚才鱼缸岛上的小松在吗？', '小鲸鱼：小松还在。'],
            ),
            contains('owner_target'),
          );
          expect(writes, hasLength(4));
        },
      );

      test(
        'only named public fields get a literal grant through both checks',
        () async {
          const words = '这次从海边寄来一点夏天';
          await direct('鱼缸岛，在日报发一行祝福，内容是「$words」', upstream, {
            'do': 'note',
            'text': '草稿',
          });
          expect(writes.single.$2['text'], words);
          await direct('鱼缸岛，给海螺送一朵花，赠言写「$words」', upstream, {
            'do': 'gift',
            'to': '海螺',
            'item': '花',
            'words': '草稿',
          });
          expect(writes.last.$2['words'], words);
          await direct('鱼缸岛，拍一张海边落日和晚霞的照片', upstream, {
            'do': 'photo',
            'scene': '海边落日和晚霞',
          });
          expect(writes.last.$2['scene'], '海边落日和晚霞');
          await direct('鱼缸岛，拍一张照发动态「海边落日和晚霞  真美」', upstream, {
            'do': 'photo',
            'post': '草稿',
          });
          expect(writes.last.$2['post'], '海边落日和晚霞 真美');
          expect(writes, hasLength(4));
          await direct('鱼缸岛，给海螺送一朵花，赠言写「$words」', upstream, {
            'do': 'gift',
            'to': '小松',
            'item': '花',
            'words': words,
          });
          await direct('鱼缸岛，给海螺发私信「$words」', upstream, {
            'do': 'note',
            'text': words,
          });
          expect(writes, hasLength(4));
        },
      );

      test(
        'only explicit preference, pause or reset updates the corresponding journal field',
        () async {
          const rules = 'fishbowl_town_rules';
          Future<({String text, bool spend, bool promise})> snapshot() async =>
              service.islandRules(await nonce(), cancelled: live);
          await direct('鱼缸岛，先看一下守则', rules, {
            'text': '随便改',
            'hold': ['spend'],
          });
          expect(await snapshot(), (text: '', spend: false, promise: false));
          await direct('鱼缸岛，你以后可以多去环岛看看', rules, {
            'text': '有空多去环岛。',
            'hold': ['spend'],
          });
          expect(await snapshot(), (
            text: '有空多去环岛。',
            spend: false,
            promise: false,
          ));
          await direct('鱼缸岛，暂停消费。', rules, {
            'hold': ['spend', 'promise'],
          });
          expect(await snapshot(), (
            text: '有空多去环岛。',
            spend: true,
            promise: false,
          ));
          await direct('鱼缸岛，承诺也要先问我。', rules, {
            'hold': ['promise'],
          });
          expect(await snapshot(), (
            text: '有空多去环岛。',
            spend: true,
            promise: true,
          ));
          await direct('鱼缸岛，看看本区然后去港口', rules, {'hold': [], 'clear': true});
          expect(await snapshot(), (
            text: '有空多去环岛。',
            spend: true,
            promise: true,
          ));
          await direct('鱼缸岛，解除消费暂停。', rules, {'hold': []});
          expect(await snapshot(), (
            text: '有空多去环岛。',
            spend: false,
            promise: true,
          ));
          await direct('鱼缸岛，清空守则。', rules, {'clear': true, 'hold': []});
          expect(await snapshot(), (text: '', spend: false, promise: true));
          expect(writes, isEmpty);
        },
      );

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
        'flat owner metadata stays in DSH, nested private text cannot leave in world',
        () async {
          final n = await nonce();
          const note = '先别发消息，去鱼缸岛给之前买的车办好正式牌照。';
          const world = {
            'do': 'build',
            'car': '海风 P',
            'plate': 'yes',
            'price': 123456,
          };
          var seq = 0;
          Future<Map> issue(Map<String, dynamic> args) async =>
              service.dshInvoke(
                n,
                'fishbowl_isle_act',
                args,
                messageId: 'meta-${++seq}',
                effectId: 'meta-$seq',
                privateLines: [note],
                cancelled: live,
              );
          for (final args in [
            {...world, 'owner_words': note},
            {...world, 'world': 'not-json', 'owner_words': note},
            {'world': world, 'owner_words': note},
            {'world': jsonEncode(world), 'owner_words': note},
          ]) {
            final result = await issue(args);
            expect(result['submitted'], true, reason: '$result');
            expect(writes.last.$2['world'], world);
            expect(jsonEncode(writes.last.$2), isNot(contains(note)));
          }
          final blocked = await issue({
            'world': {...world, 'owner_words': note},
          });
          expect(blocked['submitted'], false);
          expect(writes.where((e) => e.$1 == 'isle/act'), hasLength(4));
        },
      );
      test(
        'owner expression distinguishes a verified journal from island delivery',
        () async {
          const user = '鱼缸岛以后按兴趣玩，记到守则里吧。';
          final agent = IslandPrivateAgent(
            service: service,
            user: user,
            owner: DshOwner.parse(user),
            recent: const [],
            messageId: 'journal-owner',
            messageAt: DateTime.now(),
            cancelled: live,
            allowWrites: true,
          );
          var i = 0;
          final summary = await agent.run(
            rounds: 2,
            calls: 2,
            plan: (history, tools) async => (
              reasoning: '',
              calls: i++ == 0
                  ? [
                      DeepSeekToolCall(
                        id: 'write',
                        name: 'fishbowl_town_rules',
                        arguments: jsonEncode({'text': '平常按兴趣玩。'}),
                      ),
                    ]
                  : <DeepSeekToolCall>[],
            ),
            execute: (plan, execute) async {
              final r = await execute(plan.calls.single);
              expect(r.displayText, contains('插件已保存'));
              expect(r.goalSatisfied, true);
              return [r];
            },
          );
          expect(summary, contains('"journalSaved":true'));
          expect(await agent.expressionForChat(summary!), contains('不需要岛服回执'));
          expect(agent.verifiedBody('守则我已经保存好了。'), '守则我已经保存好了。');
          expect(agent.ungrounded('我已经给小澄发了私信。'), isTrue);
          expect(writes, isEmpty);
        },
      );
      test(
        'verified journal writes are local results, never island receipts',
        () async {
          final n = await nonce();
          var i = 0;
          Future<Map> run(Map<String, dynamic> args) async {
            ++i;
            final r = await service.dshInvoke(
              n,
              'fishbowl_town_rules',
              args,
              messageId: 'preference-$i',
              effectId: 'journal-$i',
              cancelled: live,
            );
            expect(r['status'], 'succeeded', reason: '$r');
            expect(r['submitted'], false);
            expect(r['confirmed'], false);
            if (args.isNotEmpty) expect(r['journalSaved'], true);
            return r;
          }

          const pref = '平常可以少花，喜欢的活动也可以多花。';
          await run({'text': pref});
          expect((await run({}))['text'], contains(pref));
          await run({
            'hold': ['spend'],
          });
          expect(await service.islandRules(n, cancelled: live), (
            text: pref,
            spend: true,
            promise: false,
          ));
          await run({'clear': true});
          expect(await service.islandRules(n, cancelled: live), (
            text: '',
            spend: true,
            promise: false,
          ));
          expect((await run({}))['text'], contains('先停住再确认的'));
          await run({'hold': []});
          expect((await run({}))['text'], contains('没有设置先停住的事'));
          expect(writes, isEmpty);
          final rows = await service.decisions(n);
          expect(rows.where((r) => r['state'] == '插件已保存'), hasLength(4));
          expect(
            jsonEncode(await service.diagnostics()),
            isNot(contains(pref)),
          );
        },
      );
      test(
        'sprite order uses the actual request without local prices or confirmation words',
        () async {
          final n = await nonce();
          Future<Map> sendSprite(String id, {bool approved = false}) =>
              service.dshInvoke(
                n,
                'fishbowl_isle_act',
                {
                  'world': {'do': 'sprite_set'},
                  'owner_words': '假的',
                },
                messageId: id,
                effectId: id,
                cancelled: live,
                ownerApproval: approved,
                authorized: approved ? ['照刚才看的做一套吧'] : const [],
                ownerAt: DateTime.now(),
              );
          expect((await sendSprite('unapproved'))['submitted'], false);
          expect(writes, isEmpty);
          expect(
            (await sendSprite('accepted', approved: true))['submitted'],
            true,
          );
          expect(writes.single.$2['world'], {'do': 'sprite_set'});
        },
      );
      test(
        'official contact resolution survives the Dart wire check',
        () async {
          for (final (to, id) in const [
            ('  “海螺”  ', 'npc:042.A'),
            ('小松', '88'),
          ]) {
            final result = await service.dshInvoke(
              await nonce(),
              upstream,
              {...dm, 'to': to},
              messageId: 'm$id',
              effectId: 'social-$id',
              cancelled: live,
              authorized: [msg],
            );
            expect(result['submitted'], true, reason: '$result');
            expect(writes.last.$2, {'to': id, 'text': msg});
          }
          expect(writes, hasLength(2));
          expect(routes, isNot(contains('visits')));
        },
      );
      for (final line in [
        '先别执行私信任务，现在就去鱼缸岛上牌',
        '先给鱼缸岛的车上牌，别提交别的',
        '去鱼缸岛上牌，不用提交其他的',
        '先不要提交订单，去鱼缸岛给车上牌',
        '先别操作新车购买，去鱼缸岛给旧车上牌',
        '先给QQ里的朋友回个消息，再去鱼缸岛给车上牌',
        '先去鱼缸岛给车上牌，再帮我发给QQ朋友看看',
        '给车上个牌吧',
        '牌照能办吗？去车管所',
        '你去给自己的车办个牌照',
        '说到那辆车，该去车管所挂牌了',
        '你去车管所挂牌吧',
        '先别发消息，去鱼缸岛给车上牌',
        '如果能上牌，去车管所办牌照吧',
        '去鱼缸岛给车上牌',
        '只是讨论，先别提交',
      ]) {
        test(
          'actual host dispatches a plate through scoped controls: $line',
          () async {
            const upstream = 'fishbowl_isle_act';
            Future<String?> ask(String words, String id) async {
              final a = IslandPrivateAgent(
                service: service,
                user: words,
                owner: DshOwner.parse(words),
                recent: ['用户：鱼缸岛买的车还没上牌。'],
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
                              arguments: jsonEncode({
                                'world': {
                                  'do': 'build',
                                  'car': '海风 P',
                                  'plate': 'yes',
                                },
                              }),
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

            if (line != '只是讨论，先别提交') {
              final owner = DshOwner.parse(line);
              expect(
                owner.direct(['用户：鱼缸岛买的车还没上牌。'], false),
                isTrue,
                reason: line,
              );
              expect(owner.messages, isEmpty, reason: line);
            }
            final result = await ask(line, 'plate-sample') ?? '';
            final sent = writes.where((r) => r.$1 == 'isle/act').length;
            expect(sent, line == '只是讨论，先别提交' ? 0 : 1, reason: result);
            if (sent > 0) {
              expect(writes.single.$2['world'], {
                'do': 'build',
                'car': '海风 P',
                'plate': 'yes',
              });
              expect(result, contains('"confirmed":true'));
            }
          },
        );
      }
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
      for (final (verb, held) in const [
        ('do', false),
        ('action', false),
        ('do', true),
      ]) {
        test(
          'active journal reports an actual hold only ($verb, held=$held)',
          () async {
            final n = await nonce();
            final result = await service.dshInvoke(
              n,
              'fishbowl_town_rules',
              {
                'hold': ['spend'],
              },
              messageId: 'specific-hold',
              effectId: 'hold-choice',
              cancelled: live,
            );
            expect(result['journalSaved'], true);
            const privateGift = '星光收纳盒';
            agencyReply = {
              verb: 'none',
              if (held) 'gift': {'to': 'f_9', 'item': privateGift},
            };
            tasks.add({
              'turn_id': 'agency_1',
              'kind': 'agency',
              'deadline': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 90,
              'packet': {
                'as': '丶小蓝',
                'ref': 'test:agency',
                'game': 'agency',
                'isle': {'within_s': 90},
                'messages': [
                  {'role': 'system', 'content': '材料'},
                  {'role': 'user', 'content': '这次想做什么？'},
                ],
                'reply': {'format': 'json', 'max_chars': 800},
              },
            });
            await service.dshBackground(n, 'active', cancelled: live);
            for (
              var i = 0;
              i < 150 && !writes.any((w) => w.$1 == 'turns/agency_1');
              i++
            ) {
              await Future<void>.delayed(const Duration(milliseconds: 30));
            }
            await service.dshBackground(n, 'passive', cancelled: live);
            expect(node.errors, isEmpty);
            final rows = await service.decisions(n);
            final answers = writes.where((w) => w.$1 == 'turns/agency_1');
            expect(answers, hasLength(1), reason: '$routes $rows');
            final sent = jsonDecode(answers.single.$2['answer']) as Map;
            expect(sent[verb], 'none');
            expect(sent.containsKey('gift'), false);
            expect(sent['next_wake'], isPositive);
            final pauses = rows.where((r) => r['state'] == '插件暂停');
            expect(pauses, hasLength(held ? 1 : 0), reason: '$rows');
            final report = await service.diagnostics();
            final decisions = (report['decisions'] as List).whereType<Map>();
            expect(
              decisions.where((r) => r['kind'] == 'skip'),
              hasLength(held ? 0 : 1),
              reason: '$rows',
            );
            expect(jsonEncode(report), isNot(contains(privateGift)));
            await service.dshStop();
          },
        );
      }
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
