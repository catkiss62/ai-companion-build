import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/dsh_events.dart';

final _at = DateTime.utc(2026, 12, 13, 3);
final _status = {
  'fish_id': 'f1',
  'town_name': '丶浅浅',
  'today_town_spend_yuan': '0.18',
  'ghost_today': {
    'n': 3,
    'not_charged': 1,
    'yuan': '0.05',
    'line': 'extra raw line',
  },
};

class _Activity extends Fake implements IslandService {
  @override
  Future<Map<String, dynamic>> current() async => {
    ...islandStatus(_status),
    'binding': 'slot-a',
    'enabled': true,
    'autonomous': false,
    'synced': _at.millisecondsSinceEpoch,
  };

  @override
  Future<void> refresh(String nonce) async {}

  @override
  Future<List<Map<String, Object?>>> day(String nonce, int daysAgo) async => [
    {
      'at': _at.millisecondsSinceEpoch,
      'detail': '座位费 4 鲸币',
      'label': '其中饭票补兑',
      'spent': '0.03',
    },
  ];
}

void main() {
  sqfliteFfiInit();

  test(
    'ghost count uses only validated status fields and never charges twice',
    () {
      final summary = islandStatus(_status);
      expect(summary['spent'], '0.18');
      expect(summary['ghostToday'], '平台代写 3 次 · 已扣 ¥0.05 · 1 次未扣款');
      expect(summary.toString(), isNot(contains('extra raw line')));
      for (final broken in [
        null,
        'raw',
        {'n': 2, 'not_charged': 3, 'yuan': '0.02'},
        {'n': 2, 'not_charged': 1, 'yuan': '0.02 other'},
        {'n': 0, 'not_charged': 0, 'yuan': '0.00'},
      ]) {
        expect(
          islandStatus({..._status, 'ghost_today': broken}),
          isNot(contains('ghostToday')),
        );
      }
    },
  );

  testWidgets(
    'ledger distinguishes ticket top-ups from coins and ghost costs',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 880));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, view) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(1.35),
              disableAnimations: true,
            ),
            child: WhaleMotionHost(child: view!),
          ),
          home: FishbowlPage(service: _Activity()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('¥ 0.18'), findsOneWidget);
      expect(find.textContaining('平台代写 3 次'), findsOneWidget);
      expect(find.text('座位费 4 鲸币'), findsOneWidget);
      expect(find.text('其中饭票补兑　¥0.03'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'event replay separates coin fee, actual ticket conversion, and explanation',
    () async {
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 1,
          onCreate: (d, _) => IslandStore.create(d),
        ),
      );
      addTearDown(db.close);
      final events = <Map<String, Object?>>[];
      void record(
        String id,
        Map<String, Object> data, {
        String kind = 'outside_fee',
      }) {
        events.add({
          'id': id,
          'ts': _at.millisecondsSinceEpoch / 1000,
          'kind': kind,
          'data': data,
        });
      }

      record('wallet', {'amount_coin': 4, 'amount_yuan': '0.00'});
      record('topup', {'amount_coin': '4', 'amount_yuan': '0.03', 'ref': 'x'});
      record('unknown', {'amount_coin': 8, 'spent_yuan': '9.99'});
      record('legacy', {'amount_yuan': '0.04', 'facts': '旧座位费'});
      record('auto', {
        'source': 'auto',
        'amount_yuan': '0.03',
        'facts': '补兑了 3 鲸币',
        'ref': 'x',
      }, kind: 'decided');
      record('default', {'source': 'default', 'what': '替她出牌'}, kind: 'decided');
      record('other', {'fish_id': 'other', 'amount_yuan': '0.11'});
      String? token;
      final service = IslandService(
        clock: () => _at,
        store: IslandStore(open: () async => db),
        readCredential: () async => token,
        writeCredential: (s) async {
          token = s;
        },
        eraseCredential: () async {
          token = null;
        },
        client: IslandClient(
          open: () => MockClient((r) async {
            expect(r.method, 'GET');
            final body = switch (r.url.pathSegments.last) {
              'status' => _status,
              'events' => {'items': events, 'next': 'tick'},
              'receipts' => {'receipts': []},
              _ => fail('Unexpected request to ${r.url.path}'),
            };
            return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
          }),
        ),
      );
      await service.bind('fbo_example');
      final nonce = (await service.current())!['binding'] as String;
      await service.enable(nonce, true);
      await service.syncEventsOnce();
      await service.syncEventsOnce();
      final rows = {
        for (final row in await db.query('receipts')) row['rid']: row,
      };
      expect(rows, hasLength(6));
      expect(rows['event:wallet']!['detail'], '座位费 4 鲸币');
      expect(rows['event:wallet']!['spent'], '0.00');
      expect(rows['event:topup']!['label'], '其中饭票补兑');
      expect(rows['event:topup']!['spent'], '0.03');
      expect(rows['event:unknown']!['spent'], isEmpty);
      expect(rows['event:unknown']!['label'], '未提供补兑金额');
      expect(rows['event:legacy']!['detail'], '旧座位费');
      expect(rows['event:legacy']!['spent'], '0.04');
      expect(rows['event:auto']!['spent'], isEmpty);
      expect(rows['event:auto']!['detail'], '补兑了 3 鲸币');
      expect(rows['event:default']!['detail'], '替她出牌');
      expect(await db.query('island_stories'), isEmpty);
      expect((await service.current())!['spent'], '0.18');
    },
  );
}
