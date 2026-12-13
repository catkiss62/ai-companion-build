import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/fishbowl_tools.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_turn_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late IslandService service;
  late DateTime now;
  final sent = <Map>[], reads = <Map>[];
  Map ack = {};
  var serial = 0;
  setUp(() async {
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 8,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    addTearDown(db.close);
    await db.insert('fish', {
      'id': 'me',
      'status': '{"name":"本鲸"}',
      'enabled': 1,
      'synced': 0,
      'autonomous': 1,
    });
    now = DateTime.utc(2026, 12, 31, 12);
    reads.clear();
    sent.clear();
    ack = {};
    service = IslandService(
      store: IslandStore(open: () async => db),
      clock: () => now,
      readCredential: () async =>
          '{"id":"me","nonce":"bound","token":"fbo_fixture"}',
      writeCredential: (_) async {},
      eraseCredential: () async {},
      client: IslandClient(
        open: () => MockClient((request) async {
          final path = request.url.pathSegments.last;
          http.Response reply(Map data) =>
              http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
          if (request.method == 'POST' && path != 'settings') {
            final raw = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
            if (path == 'look') {
              reads.add(raw['read'] as Map);
              return reply({'ok': true, 'text': '已查到'});
            }
            expect(path, 'phone');
            sent.add(raw);
            return reply({
              'ok': true,
              'outcome': raw.containsKey('meet') ? 'meet' : 'sent',
              ...ack,
            });
          }
          return reply(switch (path) {
            'status' => {
              'fish_id': 'me',
              'town_name': '本鲸',
              'outside_state': 'in_town',
            },
            'settings' => {
              'settings': {'paused': false, 'phone': true},
            },
            'bonds' => {
              'friends': [
                {'fish_id': 'f1', 'name': '阿鲸'},
                {'fish_id': 'f2', 'name': '小白'},
              ],
            },
            _ => throw StateError('unexpected route $path'),
          });
        }),
      ),
    );
  });

  Future<String> send(String user, [Map? time, String text = '海边的云好漂亮。']) =>
      service.islandSocial(
        'bound',
        time == null ? 'phone' : 'meet',
        {
          'to': '阿鲸',
          'text': text,
          if (time != null) ...{'place': '码头', 'what': '散步', ...time},
        },
        'm${++serial}',
        userText: user,
        cancelled: () async => false,
      );

  test(
    'The addressee must be in the send instruction, with permission to send now',
    () async {
      for (final user in [
        '给阿鲸发私信了吗？',
        '一小时后给阿鲸发私信。',
        '明天回复阿鲸的私信。',
        '给小白发私信，告诉她我和阿鲸在码头。',
        '给阿鲸发私信的功能坏了吗？',
        '给阿鲸发私信，先写个草稿，等我确认。',
        '能不能给阿鲸发私信？',
        '查一下阿鲸的私信，她回复我了吗？',
        '给阿鲸和小白发私信。',
        '他说“给阿鲸发私信”',
        '回复小白的私信，问问阿鲸在哪里。',
      ]) {
        await send('鱼缸岛$user');
        expect(sent, isEmpty, reason: user);
      }
      const relay = '鱼缸岛给阿鲸发私信，告诉她我和小白在码头。';
      await send(relay);
      expect(
        sent,
        isEmpty,
        reason: 'The correct recipient cannot authorize unrelated text.',
      );
      await send(relay, null, '我和小白在码头。');
      await send('在鱼缸岛请帮我回复阿鲸的私信');
      await send('发条私信给鱼号f1。');
      expect(sent.map((m) => m['to']), ['f1', 'f1', 'f1']);
    },
  );

  test(
    'owner-directed messages also respect the friendship boundary',
    () async {
      const request = '鱼缸岛，给阿鲸发私信。';
      for (final body in ['当我的女朋友吧', '我爱你，做我的男朋友吧', '加我微 信']) {
        await send(request, null, body);
        expect(sent, isEmpty, reason: body);
      }
      await send(request, null, '我不谈恋爱，只做朋友吧');
      expect(sent.single['text'], '我不谈恋爱，只做朋友吧');
    },
  );

  test('Only a single matching meeting time may be transmitted', () async {
    for (final (phrase, time) in <(String, Map)>[
      ('今晚20:15', {'at': '20:15'}),
      ('今晚22:00', {'at': '23:00'}),
      ('今晚22:00', {'at': '22:00', 'in_hours': 1}),
      (
        '今晚22:00',
        {
          'meet': {'at': '22:00', 'place': '码头'},
          'in_hours': 2,
        },
      ),
      ('今晚22:00', {'in_hours': 4}),
      ('今晚22:00或23:00', {'at': '22:00'}),
      ('明天22:00', {'at': '22:00'}),
      ('半小时后', {'in_hours': 2}),
      ('半小时后', {'at': '20:30'}),
      ('半小时后', {'in_hours': 0.49}),
      ('三小时后', {'in_hours': 49}),
    ]) {
      await send('鱼缸岛约阿鲸$phrase去码头散步', time);
      expect(sent, isEmpty, reason: '$phrase $time');
    }
    await send('鱼缸岛约小白今晚22:00去码头散步，告诉她阿鲸也来', {'at': '22:00'});
    expect(sent, isEmpty);
    await send('鱼缸岛约阿鲸今晚十点去码头散步', {'at': '22:00'});
    await send('鱼缸岛现在约阿鲸去码头散步，半小时后见', {'in_hours': 0.5});
    await send('约阿鲸0.5小时后去码头散步', {'in_hours': 0.5});
    expect(sent.map((m) => m['meet']), [
      for (final time in [
        {'at': '22:00'},
        {'in_hours': 0.5},
        {'in_hours': 0.5},
      ])
        {'place': '码头', 'what': '散步', ...time},
    ]);
  });

  test(
    'Beijing 30-minute cutoff is inclusive and respects year rollover',
    () async {
      await send('约阿鲸今晚20:30去码头散步', {'at': '20:30'});
      expect(sent, hasLength(1));
      now = now.add(const Duration(seconds: 1));
      await send('约阿鲸今晚20:30去码头散步', {'at': '20:30'});
      expect(sent, hasLength(1));
      await send('约阿鲸明天20:30去码头散步', {'at': '20:30'});
      await send('约阿鲸明天00:05去码头散步', {'at': '00:05'});
      expect(sent, hasLength(3));
    },
  );

  test('A contradictory phone response stays unresolved', () async {
    for (final conflict in [
      {'do': 'hi'},
      {'to': 'f2'},
      {'ref': 'other'},
      {'code': 'guard'},
      {'ok': false, 'outcome': 'sent'},
      {
        'receipts': [
          {'ok': true, 'do': 'phone'},
        ],
      },
    ]) {
      ack = conflict;
      expect(await send('给阿鲸发私信'), contains('不重复发送'), reason: '$ack');
    }
    expect(sent, hasLength(6));
  });

  test(
    'Meeting schema accepts fractional hours and rejects ambiguous or invalid times',
    () {
      const id = FishbowlTools.friends;
      final schema = FishbowlTools.schema(
        FishbowlTools.definitions.firstWhere((d) => d.id == id),
      );
      final parameters = (schema['function'] as Map)['parameters'];
      expect(parameters['properties']['in_hours']['type'], 'number');
      for (final value in [0.5, 1, 1.25, 48]) {
        expect(
          FishbowlTools.valid(id, {'op': 'meet', 'in_hours': value}),
          isTrue,
        );
      }
      for (final values in [
        {'at': '22:00', 'in_hours': 1},
        {'in_hours': double.nan},
        {'in_hours': 0.49},
        {'in_hours': 48.01},
        {'in_hours': '0.5'},
        {},
      ]) {
        expect(FishbowlTools.valid(id, {'op': 'meet', ...values}), isFalse);
      }
    },
  );

  test(
    'Appearance, stats and price filters reach the official look request',
    () async {
      for (final (id, op, key, value) in [
        (FishbowlTools.status, '样子', 'spot', 'B-0421'),
        (FishbowlTools.status, '统计', 'more', '{"panel":"我的店"}'),
        (FishbowlTools.guide, '价', 'good', 'milk'),
      ]) {
        final args = {'op': op, key: value};
        expect(FishbowlTools.valid(id, args), isTrue);
        await service.privateIslandRead('bound', 0, op, args);
      }
      expect(reads, [
        {'topic': '样子', 'spot': 'B-0421'},
        {'topic': '统计', 'panel': '我的店'},
        {'topic': '价', 'good': 'milk'},
      ]);
      for (final more in ['[]', '{', '{"panel":"我的店","do":"buy"}']) {
        expect(
          FishbowlTools.valid(FishbowlTools.status, {'op': '统计', 'more': more}),
          isFalse,
        );
      }
    },
  );

  test(
    'Phone replies bind to an explicit peer, never quoted or nested identities',
    () {
      const command = {'to': 'f1', 'text': '你好呀'};
      Map reply(Map box, [Map? meet]) => IslandTurnPolicy.social(
        {
          'messages': [
            {
              'role': 'user',
              'content': jsonEncode({'小手机': box}),
            },
          ],
        },
        {
          'phone': {...command, 'meet': ?meet},
        },
      );
      for (final box in [
        {
          '没发出去': [
            {'鱼号': 'f1'},
          ],
        },
        {
          '新消息': [
            {'to': 'f1', 'from': '阿鲸'},
          ],
        },
        {
          '新消息': [
            {
              'fish_id': 'f2',
              'quote': {'fish_id': 'f1'},
            },
          ],
        },
        {
          '新消息': [
            {
              'fish_id': 'f2',
              'from': {'fish_id': 'f1'},
            },
          ],
        },
        {
          '新消息': [
            {
              'text': ['f1'],
            },
          ],
        },
      ]) {
        expect(reply(box), isEmpty, reason: '$box');
      }
      const incoming = {
        '新消息': [
          {
            'from': {'fish_id': 'f1'},
          },
        ],
      };
      expect(reply(incoming)['phone'], [command]);
      expect(
        reply(incoming, {
          'place': '码头',
          'what': '散步',
          'at': '22:00',
          'in_hours': 0.5,
        }),
        isEmpty,
      );
    },
  );
}
