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
  late List<Map<String, dynamic>> prompts;
  const one = '回应委托。\n阿鲸：岛服确认已发出私信。';
  const pending = '回应委托。\n小米：发送结果待核实，未重复发送。';
  const partial = '$one\n小米：发送结果待核实，未重复发送。';
  Future<void> errand({
    String ref = 'request_1',
    String fish = 'f1',
    String binding = 'n',
    int epochDelta = 0,
    Duration age = Duration.zero,
    String report = 'pending',
    String phase = 'closed',
    String result = one,
  }) async {
    final at = now.subtract(age).millisecondsSinceEpoch;
    await local.insert('island_errands', {
      'ref': ref,
      'fish': fish,
      'binding': binding,
      'epoch': epoch + epochDelta,
      'born': at - 90000,
      'due': at - 30000,
      'expires': at + 50000,
      'schedule': 'date',
      'task': 'reply',
      'phase': phase,
      'result': result,
      'result_at': at,
      'report': report,
    });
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
        version: 8,
        onCreate: (db, _) => IslandStore.create(db),
      ),
    );
    final store = IslandStore(open: () async => local);
    now = DateTime.now();
    calls = 0;
    during = () async {};
    prompts = [];
    answer = {'text': '刚才给阿鲸发了条私信。'};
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
            expect(messages.first['content'], contains('JSON'));
            expect(jsonEncode(messages), isNot(contains('fbo_demo')));
            prompts.addAll(messages.map((m) => Map<String, dynamic>.from(m)));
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
    'completed errand speaks once, separate from regular wishes and proactive shares',
    () async {
      await errand();
      final sent = await reports.deliverOne();
      expect(sent?.content, answer['text']);
      expect(sent?.isProactive, false);
      expect(jsonEncode(prompts), contains('阿鲸'));
      expect(jsonEncode(prompts), isNot(contains('request_1')));
      await local.update('island_errands', {'report': 'pending'});
      expect(await reports.deliverOne(), isNull);
      expect((await local.query('island_errands')).single['report'], 'sent');
      expect(calls, 1);
      await local.insert('island_wishes', {
        'fish': 'f1',
        'ref': 'request_1',
        'binding': 'n',
        'epoch': epoch,
        'kind': 'go',
        'born': now.millisecondsSinceEpoch - 5000,
        'expires': now.millisecondsSinceEpoch + 5000,
        'aim': '出门',
        'destination': '公园',
        'phase': 'closed',
        'report': 'pending',
        'result_at': now.millisecondsSinceEpoch,
        'result': '已到公园。',
      });
      answer = {'text': '到公园啦。'};
      final other = await reports.deliverOne();
      expect(other?.content, '到公园啦。');
      expect(other?.id, isNot(sent?.id));
      expect(calls, 2);
      expect(await (await app.database).query('proactive_history'), isEmpty);
    },
  );

  test(
    'a partial result retains each recipient, never a blanket model success',
    () async {
      await errand(result: partial);
      answer = {'text': '我都回复好啦，她们都收到了。'};
      final text = (await reports.deliverOne())!.content;
      expect(text, contains('阿鲸：岛服确认已发出私信。'));
      expect(text, contains('小米：发送结果待核实，未重复发送。'));
      expect(text, isNot(contains('都回复')));
      expect(jsonEncode(prompts), contains('小米'));
      expect(await reports.deliverOne(), isNull);
      expect(calls, 1);
    },
  );

  test(
    'all successes keep her words, unknown and refusal cannot be promoted',
    () async {
      await errand(result: '$one\n小米：岛服确认已发出招呼。');
      answer = {'text': '阿鲸和小米那边，我都回过啦。'};
      expect((await reports.deliverOne())?.content, answer['text']);
      await errand(ref: 'r2', result: pending);
      answer = {'text': '已经发了！'};
      expect((await reports.deliverOne())?.content, contains('待核实'));
      await errand(ref: 'r3', result: '回应委托。\n小米：今天发满了，未能发送。');
      expect((await reports.deliverOne())?.content, contains('未能发送'));
    },
  );

  test(
    'scope excludes open, revoked, stale, future or unrelated results before inference',
    () async {
      await errand(phase: 'open');
      await errand(ref: 'r2', phase: 'cancelled', report: '');
      await errand(ref: 'r3', binding: 'other');
      await errand(ref: 'r4', epochDelta: -1);
      await errand(ref: 'r5', age: const Duration(hours: 12, seconds: 1));
      await errand(ref: 'r6', age: const Duration(seconds: -1));
      await errand(ref: 'r7', report: 'sent');
      await errand(ref: 'r8', fish: 'another');
      expect(await reports.deliverOne(), isNull);
      expect(calls, 0);
    },
  );

  test(
    'owner receipt, cancellation and device switch during generation suppress stale feedback',
    () async {
      await errand();
      during = () async {
        await local.update('island_errands', {'report': 'sent'});
      };
      expect(await reports.deliverOne(), isNull);
      await errand(ref: 'r2');
      during = () async {
        await local.update('island_errands', {'phase': 'cancelled'});
      };
      expect(await reports.deliverOne(), isNull);
      await errand(ref: 'r3');
      during = () async {
        await service.enable('n', false);
      };
      expect(await reports.deliverOne(), isNull);
      expect(calls, 3);
      expect(await app.recentMessagesForPrompt(limit: 3), isEmpty);
    },
  );

  test(
    'feedback cannot cross the twelve-hour boundary while generating',
    () async {
      await errand(age: const Duration(hours: 12));
      during = () async {
        now = now.add(const Duration(seconds: 1));
      };
      expect(await reports.deliverOne(), isNull);
      expect(calls, 1);
      expect(await app.recentMessagesForPrompt(limit: 3), isEmpty);
    },
  );

  test(
    'restore does not recreate a pending message or social action',
    () async {
      await errand();
      await service.synchronizeLineage('old');
      expect(await reports.deliverOne(), isNull);
      expect(calls, 0);
    },
  );

  test(
    'retry after a model miss does not block an independent result',
    () async {
      await errand(age: const Duration(minutes: 1));
      await errand(ref: 'r2', result: pending);
      answer = {};
      expect(await reports.deliverOne(), isNull);
      answer = {'text': '小米那边还没有确认。'};
      expect((await reports.deliverOne())?.content, contains('小米'));
      expect(calls, 2);
      expect(await reports.deliverOne(), isNull);
      now = now.add(const Duration(minutes: 2));
      answer = {'text': '阿鲸那边我回过啦。'};
      expect((await reports.deliverOne())?.content, contains('阿鲸'));
      expect(calls, 3);
    },
  );
  test('unsubstantiated alreadyTold cannot consume an unsent report', () async {
    await errand();
    answer = {'alreadyTold': true};
    final delivered = await reports.deliverOne();
    final row = (await local.query('island_errands')).single;
    expect(delivered?.content, contains('阿鲸：岛服确认已发出私信。'));
    expect(row['report'], 'sent');
    expect(await reports.deliverOne(), isNull);
  });
  for (final draft in [
    '刚才给小米发了条私信。',
    '阿鲸说收到了我的消息。',
    '阿鲸答应了，明天一起逛店。',
    '没能给阿鲸发私信。',
    '阿鲸和小米那边，我都回过啦。',
    '阿鲸那边我回过啦，她说明天见。',
    '阿鲸那边，我打过招呼啦。',
    '阿鲸发了条私信。',
    '阿鲸已经回复了。',
  ]) {
    test('a confirmed send to 阿鲸 cannot become $draft', () async {
      await errand();
      answer = {'text': draft};
      final delivered = await reports.deliverOne();
      expect(delivered!.content, isNot(draft));
      expect(delivered.content, contains('阿鲸'));
    });
  }
  test('a refusal cannot be paraphrased as an unacknowledged send', () async {
    await errand(result: '回应委托。\n小米：岛服未接受这条消息。');
    answer = {'text': '私信送过去了，小米还没回。'};
    final delivered = await reports.deliverOne();
    expect(delivered!.content, contains('未接受'));
  });
}
