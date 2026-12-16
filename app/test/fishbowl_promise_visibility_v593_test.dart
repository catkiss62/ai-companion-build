import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:ai_companion_localfirst/core/presentation/app_theme.dart';
import 'package:ai_companion_localfirst/core/presentation/whale_motion.dart';
import 'package:ai_companion_localfirst/features/fishbowl/fishbowl_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

DateTime _bj(int day, int hour, [int minute = 0]) =>
    DateTime.utc(2026, 12, day, hour - 8, minute);

const _lunch = {
  'kind': 'promise',
  'who_name': '邻居',
  'what': '中午一起去海湾餐厅吃饭',
};

class _Activity extends Fake implements IslandService {
  DateTime now = _bj(16, 13, 59);
  int remoteReads = 0;

  @override
  DateTime Function() get clock => () => now;

  @override
  Future<Map<String, dynamic>> current() async {
    final end = _bj(16, 14);
    return {
      'binding': 'slot',
      'id': 'fish',
      'name': '测试鱼',
      'enabled': true,
      'autonomous': true,
      'synced': now.millisecondsSinceEpoch,
      'nowAt': now.millisecondsSinceEpoch,
      'now': '在港口',
      'state': 'in_town',
      'isleHere': true,
      'isleOpen': true,
      'cents': 100,
      'quotas': {'photo': 5, 'art': 2, 'paint': 2, 'song': 2},
      'promises': [
        if (now.isBefore(end))
          {'who': '邻居', 'state': '约定', 'what': '到期自动收起'},
      ],
      if (now.isBefore(end)) 'promiseHideAt': end.millisecondsSinceEpoch,
    };
  }

  @override
  Future<void> refresh(String nonce) async {
    remoteReads++;
  }

  @override
  Future<List<Map<String, Object?>>> day(String nonce, int daysAgo) async => [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  testWidgets('a visible page expires cards locally without a network poll', (
    tester,
  ) async {
    final service = _Activity();
    await tester.binding.setSurfaceSize(const Size(440, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      theme: CompanionAppTheme.dark(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: WhaleMotionHost(child: child!),
      ),
      home: FishbowlPage(service: service),
    ));
    await tester.pumpAndSettle();
    expect(find.text('到期自动收起'), findsOneWidget);
    final reads = service.remoteReads;
    service.now = _bj(16, 14);
    await tester.pump(const Duration(minutes: 1));
    await tester.pumpAndSettle();
    expect(find.text('到期自动收起'), findsNothing);
    expect(service.remoteReads, reads);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  group('local relationship expiry', () {
    late Database db;
    late IslandStore store;
    late IslandService service;
    late DateTime now;
    late List<Map<String, dynamic>> ties, meets;
    late bool offline;

    setUp(() async {
      now = _bj(16, 12, 57);
      ties = [];
      meets = [];
      offline = false;
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 13,
          onCreate: (d, _) => IslandStore.create(d),
        ),
      );
      store = IslandStore(open: () async => db);
      await store.save('fish', {'id': 'fish', 'state': 'ready'}, now);
      await store.setEnabled('fish', true);
      await store.autonomy('fish', true);
      service = IslandService(
        store: store,
        clock: () => now,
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
            final path = request.url.pathSegments.last;
            if (offline && path == 'bonds') return http.Response('{}', 503);
            final body = switch (path) {
              'status' => {'fish_id': 'fish', 'outside_state': 'in_town'},
              'receipts' => {'receipts': []},
              'album' => {'items': [], 'making': [], 'given_back': []},
              'spending' => {'today': '0'},
              'bonds' => {'ties': ties},
              'phone' => {'meets': meets},
              'social' || 'look' || 'settings' => {'ok': true},
              _ => throw StateError('unexpected call to $path'),
            };
            return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
          }),
        ),
      );
    });
    tearDown(() => db.close());

    Future<Map<String, dynamic>> page() async => (await service.current())!;
    Future<List> cards() async => (await page())['promises'] as List;
    Future<String> cue() async => service.appointmentCue(
      'fish', 'A', (await page())['epoch'] as int, {
        'reasons': ['promise_due'],
      },
    );

    test('midnight marker, grace period, query and formal meeting stay separate', () async {
      ties = [
        {..._lunch, 'due': _bj(16, 0).millisecondsSinceEpoch ~/ 1000},
      ];
      meets = [
        {
          'meet_id': 'book',
          'state': 'accepted',
          'with': '书友',
          'place_name': '书店',
          'due': _bj(16, 9).millisecondsSinceEpoch,
        },
      ];
      await service.refresh('A');
      expect((await page())['promiseHideAt'], _bj(16, 14).millisecondsSinceEpoch);
      expect(await cue(), contains('海湾餐厅'));
      now = _bj(16, 13, 59);
      await service.refresh('A');
      expect(await cards(), hasLength(1));
      expect(await cue(), isEmpty);
      now = _bj(16, 14);
      expect(await cards(), isEmpty);
      final answer = jsonDecode(await service.readPage('A', '约定')) as Map;
      expect(answer['关系约定'], isEmpty);
      expect(answer['小手机见面'], hasLength(1));
      expect((await store.profile('fish'))['promises'], hasLength(1));
      expect(await cue(), isEmpty);
    });

    test('precise times close after two hours, dates at Beijing midnight', () async {
      ties = [
        {..._lunch, 'due': _bj(16, 12, 30).millisecondsSinceEpoch},
        {..._lunch, 'when_zh': '今天 13:15'},
        {..._lunch, 'what': '带本书', 'when_zh': '12月16日'},
      ];
      await service.refresh('A');
      expect((await page())['promiseHideAt'], _bj(16, 14, 30).millisecondsSinceEpoch);
      now = _bj(16, 14, 30);
      expect(await cards(), hasLength(2));
      now = _bj(16, 15, 15);
      expect(await cards(), hasLength(1));
      now = _bj(17, 0);
      expect(await cards(), isEmpty);
    });

    test('no daily revival on polling or offline reads, rescheduling reopens', () async {
      ties = [{..._lunch, 'when_zh': '今天'}];
      await service.refresh('A');
      now = _bj(17, 12);
      offline = true;
      await service.refresh('A');
      expect(await cards(), isEmpty);
      offline = false;
      await service.refresh('A');
      expect(await cards(), isEmpty);
      expect(await cue(), isEmpty);
      ties = [{..._lunch, 'when_zh': '12月17日'}];
      final text = await service.readPage('A', '约定');
      expect(text, contains('海湾餐厅'));
      expect(text, isNot(contains('_first')));
      expect(await cue(), contains('海湾餐厅'));
    });

    test('undated period is display-only and follows its first occurrence', () async {
      now = _bj(15, 21);
      ties = [{..._lunch, 'tie_id': 'first'}];
      await service.refresh('A');
      expect((await page())['promiseHideAt'], _bj(16, 14).millisecondsSinceEpoch);
      now = _bj(16, 12);
      await service.refresh('A');
      expect(await cards(), hasLength(1));
      expect(await cue(), isEmpty);
      now = _bj(17, 12);
      await service.refresh('A');
      expect(await cards(), isEmpty);
      ties = [{..._lunch, 'tie_id': 'new'}];
      await service.refresh('A');
      expect(await cards(), hasLength(1));
      expect(await cue(), isEmpty);
    });

    test('open-ended agreements survive and cancelled rows are removed', () async {
      ties = [
        {..._lunch, 'what': '以后一起逛书店'},
        {..._lunch, 'what': '每周中午一起读书'},
        {..._lunch, 'state': 'cancelled'},
        {..._lunch, 'done': true},
      ];
      await service.refresh('A');
      now = _bj(25, 12);
      expect(await cards(), hasLength(2));
      expect((await page())['promiseHideAt'], isNull);
    });
  });
}
