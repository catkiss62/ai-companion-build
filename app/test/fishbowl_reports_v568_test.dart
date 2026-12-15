import 'package:ai_companion_localfirst/core/agent/dsh_owner.dart';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_model.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_reports.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_service.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/system');
  late AppDatabase app;
  late Database local;
  late IslandService service;
  late IslandReports reports;
  late int epoch;
  late int calls;
  late DateTime now;
  late Future<void> Function() during;
  late Map<String, dynamic> answer;
  Future<void> wish({
    String ref = 'request_1',
    String report = 'pending',
    String phase = 'closed',
  }) async {
    await local.insert('island_wishes', {
      'fish': 'f1',
      'ref': ref,
      'born': now.millisecondsSinceEpoch - 90000,
      'expires': now.millisecondsSinceEpoch + 50000,
      'binding': 'n',
      'epoch': epoch,
      'kind': 'go',
      'aim': '散步',
      'destination': '公园',
      'report': report,
      'result_at': now.millisecondsSinceEpoch,
      'phase': phase,
      'result': '已到达公园。',
    });
  }

  Future<void> order({
    String state = 'done',
    String category = 'song',
    bool private = true,
  }) async {
    await local.insert('island_media_requests', {
      'fish': 'f1',
      'ref': 'med_12',
      'oid': 'o1',
      'phase': state,
      'week': 'w',
      'category': category,
    });
    if (private) {
      await local.insert('island_media_reports', {
        'fish': 'f1',
        'ref': 'med_12',
        'binding': 'n',
        'epoch': epoch,
        'born': now.millisecondsSinceEpoch,
      });
    }
  }

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'runtimeProcessEpoch' ? 'reply-test' : null,
        );
    app = await AppDatabase.createForTesting(databaseFactoryFfi);
    local = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        version: 7,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    final store = IslandStore(open: () async => local);
    now = DateTime.now();
    calls = 0;
    during = () async {};
    answer = {'text': '我到公园了。'};
    await store.save('f1', {'id': 'f1'}, now);
    await store.setEnabled('f1', true);
    await store.autonomy('f1', true);
    epoch = (await store.profile('f1'))['epoch'] as int;
    service = IslandService(
      client: IslandClient(open: () => throw StateError('offline tests')),
      store: store,
      clock: () => now,
      readCredential: () async =>
          jsonEncode({'id': 'f1', 'nonce': 'n', 'token': 'fbo_demo'}),
      writeCredential: (_) async {},
      eraseCredential: () async {},
      decide:
          ({
            required messages,
            required lane,
            required cancelled,
            IslandModelWindow? window,
            bool fixedHigh = false,
          }) async {
            expect(lane, 'fishbowl_task_result');
            expect(jsonEncode(messages), isNot(contains('fbo_demo')));
            calls++;
            await during();
            return answer;
          },
    );
    reports = IslandReports(app, service: service);
  });
  tearDown(() async {
    await app.closeForTesting();
    await local.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'activity timeline does not upgrade a plan ack or negation into an arrival',
    () {
      Map<String, Object?>? record(String kind, String reason) =>
          islandReceipt({
            'action': 'isle:$kind',
            'state': 'done',
            'ok': true,
            'receipt_id': 'a',
            'ts': now.millisecondsSinceEpoch ~/ 1000,
            'reason': reason,
            'where': {'spot_name': '镜湖'},
          }, 'f1');
      expect(record('plan', '新计划交给岛上了')?['label'], '待核对');
      expect(record('plan', '已收下')?['label'], '已受理');
      expect(record('walk', '还没到镜湖')?['label'], '待核对');
      expect(record('walk', '已到达镜湖')?['label'], '已完成');
    },
  );

  test(
    'questions about prices or capabilities cannot place an order',
    () async {
      for (final question in ['鱼缸岛现在可以拍艺术照吗？', '岛上能不能拍艺术照？', '在岛上拍艺术照多少钱？']) {
        // Owner intent is resolved once, before any DSH invocation.
        expect(DshOwner.parse(question).messages, isEmpty);
      }
      expect(await local.query('island_media_requests'), isEmpty);
      expect(await local.query('island_media_reports'), isEmpty);
    },
  );

  test(
    'v6 pending agency survives migration; no accidental notification',
    () async {
      for (final name in [
        'island_wishes',
        'island_agency_guard',
        'island_private_effects',
        'island_receiver_state',
        'island_claims',
        'island_media_reports',
        'island_report_attempts',
      ]) {
        await local.execute('DROP TABLE $name');
      }
      await local.execute(
        """CREATE TABLE island_wishes(ref TEXT PRIMARY KEY,fish TEXT NOT NULL,binding TEXT NOT NULL,epoch INTEGER NOT NULL,
      born INTEGER NOT NULL,expires INTEGER NOT NULL,kind TEXT NOT NULL,aim TEXT NOT NULL,destination TEXT NOT NULL,phase TEXT NOT NULL,
      result TEXT NOT NULL DEFAULT '',attempts INTEGER NOT NULL DEFAULT 0,retry_at INTEGER NOT NULL DEFAULT 0,receipt TEXT NOT NULL DEFAULT '')""",
      );
      await local.rawInsert(
        "INSERT INTO island_wishes VALUES('x','f1','n',?,1,9999999999999,'go','散步','','asked','已申请',1,0,'')",
        [epoch],
      );
      await IslandStore.upgrade(local, 6, 7);
      final r = (await local.query('island_wishes')).single;
      expect(r['phase'], 'asked');
      expect(r['aim'], '散步');
      expect(r['report'], '');
      expect(await reports.deliverOne(), isNull);
      expect(calls, 0);
      expect((await service.current())?['enabled'], true);
    },
  );
  test(
    'explicit completion once without share or proactive quota, crash-safe message ID',
    () async {
      await wish();
      final sent = await reports.deliverOne();
      expect(sent?.content, '我到公园了。');
      expect(sent?.isProactive, false);
      await local.update('island_wishes', {'report': 'pending'});
      expect(await reports.deliverOne(), isNull);
      expect((await local.query('island_wishes')).single['report'], 'sent');
      expect(calls, 1);
      expect(await (await app.database).query('proactive_history'), isEmpty);
    },
  );
  test(
    'pending requests and already answered results do not enter model',
    () async {
      await wish(phase: 'asked');
      await wish(ref: 'r2', report: 'sent');
      await order(private: false);
      expect(await reports.deliverOne(), isNull);
      expect(calls, 0);
    },
  );
  test(
    'a newer owner query or switch during generation suppresses followup',
    () async {
      await wish();
      during = () async => service.reportConsumed('n', 'request_1');
      expect(await reports.deliverOne(), isNull);
      expect(calls, 1);
      await wish(ref: 'r2');
      during = () async => service.enable('n', false);
      expect(await reports.deliverOne(), isNull);
      expect(calls, 2);
      expect(await app.recentMessagesForPrompt(limit: 3), isEmpty);
    },
  );
  test('restoring archive never revives a pending island reply', () async {
    await wish();
    await service.synchronizeLineage('before-restore');
    expect(await reports.deliverOne(), isNull);
    expect(calls, 0);
  });
  test(
    'completed image waits for original, explicit photo retrieval consumes it',
    () async {
      await order(category: 'photo');
      expect(await reports.deliverOne(), isNull);
      await local.insert('island_album_inbox', {
        'fish': 'f1',
        'at': now.millisecondsSinceEpoch,
        'rid': 'event:media:o1',
        'oid': 'o1',
        'identity_hash': '',
        'album': 'img',
      });
      await service.islandImagesDelivered('n', ['img']);
      expect(await reports.deliverOne(), isNull);
      expect(calls, 0);
    },
  );
  test(
    'no timer-driven repeats when response unavailable, transient error can recover',
    () async {
      await order(state: 'refunded');
      answer = {};
      expect(await reports.deliverOne(), isNull);
      expect(await reports.deliverOne(), isNull);
      expect(calls, 1);
      now = now.add(const Duration(minutes: 2));
      answer = {'text': '刚才点歌的钱退回来了。'};
      expect((await reports.deliverOne())?.content, answer['text']);
      expect(calls, 2);
    },
  );

  test('a sync-only trip cannot block a newer media refund', () async {
    await service.store.autonomy('f1', false);
    epoch = (await service.store.profile('f1'))['epoch'] as int;
    await wish();
    now = now.add(const Duration(minutes: 1));
    await order(state: 'refunded');
    answer = {'text': '刚才点歌的钱退回来了。'};
    expect((await reports.deliverOne())?.content, answer['text']);
    expect(await reports.deliverOne(), isNull);
    expect(calls, 1);
    expect((await local.query('island_wishes')).single['report'], 'pending');
    expect(
      (await local.query('island_media_reports')).single['report'],
      'sent',
    );
    expect((await service.current())?['autonomous'], false);
  });

  for (final boundary in ['restore', 'rebind', 'sync off']) {
    test(
      'switches never promote a media report from before $boundary',
      () async {
        await order(state: 'refunded');
        final store = service.store;
        if (boundary == 'restore') {
          await service.synchronizeLineage('original');
          await service.synchronizeLineage('reloaded');
        } else if (boundary == 'rebind') {
          await local.update('island_media_reports', {'binding': 'another'});
        } else {
          await store.setEnabled('f1', false);
          await store.setEnabled('f1', true);
        }
        await store.autonomy('f1', false, binding: 'n');
        await store.autonomy('f1', true, binding: 'n');
        final row = (await local.query('island_media_reports')).single;
        expect(row['epoch'], epoch);
        expect(await reports.deliverOne(), isNull);
        expect(calls, 0);
      },
    );
  }

  test('automatic mode retains the order of eligible reports', () async {
    await wish();
    now = now.add(const Duration(minutes: 1));
    await order(state: 'refunded');
    expect((await reports.deliverOne())?.content, '我到公园了。');
    answer = {'text': '刚才点歌的钱退回来了。'};
    expect((await reports.deliverOne())?.content, answer['text']);
    expect(calls, 2);
  });

  for (final state in ['refused', 'refunded', 'done']) {
    test('media receipt $state governs what can be reported to chat', () async {
      await order(state: state);
      answer = {'text': '这首歌已经唱完了。'};
      final msg = await reports.deliverOne();
      if (state == 'done') {
        expect(msg?.content, answer['text']);
        return;
      }
      expect(msg, isNull);
      expect(
        (await local.query('island_media_reports')).single['report'],
        'pending',
      );
      expect(await app.recentMessagesForPrompt(limit: 3), isEmpty);
      now = now.add(const Duration(minutes: 2));
      answer = {'text': state == 'refunded' ? '刚才点歌的钱退回来了。' : '想点歌，结果岛上没接单。'};
      expect((await reports.deliverOne())?.content, answer['text']);
    });
  }

  test(
    'failed trip cannot be reported as successful, a truthful retry keeps its own voice',
    () async {
      await wish();
      await local.update('island_wishes', {'result': '没能到达公园，行程已取消。'});
      answer = {'text': '我到公园啦。'};
      expect(await reports.deliverOne(), isNull);
      expect(await app.recentMessagesForPrompt(limit: 3), isEmpty);
      now = now.add(const Duration(minutes: 2));
      answer = {'text': '这次没能到公园，有点遗憾。'};
      expect((await reports.deliverOne())?.content, answer['text']);
    },
  );

  test('trip notification cannot change the destination', () async {
    await wish();
    await local.update('island_wishes', {
      'result': '岛服确认了这趟路程。所在地点：公园。下一站可去码头。',
    });
    answer = {'text': '我到码头啦。'};
    expect(await reports.deliverOne(), isNull);
    expect(await app.recentMessagesForPrompt(limit: 3), isEmpty);
  });

  test(
    'a changed receipt during composition invalidates the previous draft',
    () async {
      await wish();
      during = () async {
        await local.update('island_wishes', {
          'result': '没能到达公园，已取消。',
          'result_at': now.millisecondsSinceEpoch + 1,
        });
      };
      expect(await reports.deliverOne(), isNull);
      expect(await app.recentMessagesForPrompt(limit: 3), isEmpty);
    },
  );

  test('a changed media result cannot be sent from a stale draft', () async {
    await order();
    answer = {'text': '这首歌已经唱完了。'};
    during = () async {
      await local.update('island_media_requests', {'phase': 'refunded'});
    };
    expect(await reports.deliverOne(), isNull);
    expect(await app.recentMessagesForPrompt(limit: 3), isEmpty);
  });
  test(
    'an order receipt does not confirm amounts or conflicting success',
    () async {
      await order(state: 'refunded');
      answer = {'text': '岛上已经退了3元。'};
      expect(await reports.deliverOne(), isNull);
      now = now.add(const Duration(minutes: 2));
      answer = {'text': '退款后歌也唱完了。'};
      expect(await reports.deliverOne(), isNull);
      now = now.add(const Duration(minutes: 3));
      answer = {'text': '退款成功了，这回没听上呀。'};
      expect((await reports.deliverOne())?.content, answer['text']);
    },
  );
}
