import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_delivery.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

http.Response _reply(String text) {
  final data = jsonEncode({
    'choices': [
      {'delta': {'content': text}, 'finish_reason': 'stop'},
    ],
  });
  return http.Response('data: $data\n\ndata: [DONE]\n\n', 200,
      headers: {'content-type': 'text/event-stream; charset=utf-8'});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CreativeStore store;
  late String id;
  late DateTime clock;
  late int calls;

  Future<void> user(int index) async {
    await (await db.database).insert('messages', {
      'id': 'u$index', 'role': 'user', 'content': '普通聊天第${index}句', 'created_at': index,
    });
  }

  setUp(() async {
    clock = DateTime.now();
    calls = 0;
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CreativeStore(db);
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-key'});
    await SecureConfig.instance.writeChatProvider(ChatApiProvider.deepSeek);
    final work = await store.commission(
      deepThinking: true, requestId: 'r18', messageId: 'commission',
      brief: '做一个点灯作品', requestQuote: '做一个点灯作品', latestText: '做一个点灯作品',
    );
    id = work['id'] as String;
    const source = '<button>灯</button>';
    final version = CreativeContract.hash(source);
    expect(await store.write(work, {
      ...work, 'title': '灯', 'intro': '点一下亮灯', 'status': 'ready',
      'current': version, 'versions': [version],
      'completion_message_id': CreativeContract.completionMessageId(id, 'r18', version),
    }, extra: {
      '${CreativeContract.sourcePrefix}$version': source,
      CreativeDelivery.key(id): jsonEncode(CreativeDelivery.pending(
          work, version, {'checks': [1]}, clock.millisecondsSinceEpoch)),
    }), isTrue);
    await user(1);
  });
  tearDown(() async { await db.closeForTesting(); });

  CreativeDelivery runner(Future<http.Response> Function() respond) =>
      CreativeDelivery(db, now: () => clock, clientFactory: (abort) =>
          DeepSeekClient(abortWhen: abort, streamClientFactory: () => MockClient((_) async {
            calls++;
            return respond();
          })));
  Future<Map<String, dynamic>> notice() => CreativeDelivery(db).read(id);
  Future<List<Map<String, Object?>>> messages() async => (await db.database)
      .query('messages', where: "proactive_intent = 'creative_ready'");
  Future<void> tick(CreativeDelivery delivery) async {
    clock = clock.add(const Duration(minutes: 5));
    await delivery.runOnce();
  }

  test('legacy spaced JSON remains discoverable and cannot reuse a pre-reset body', () async {
    const pretty = JsonEncoder.withIndent('  ');
    await db.setSetting(CreativeDelivery.key(id), pretty.convert({
      ...await notice(), 'phase': 'generated', 'user_id': 'u1', 'text': '旧话题的通知。',
    }));
    await db.setSetting(CreativeStore.key(id), pretty.convert(await store.get(id)));
    expect((await db.beginFreshConversationContext()).applied, isTrue);
    final delivery = runner(() async => _reply('小灯做好啦。'));
    await delivery.runOnce();
    expect((await notice())['text'], isEmpty);
    expect(await messages(), isEmpty);
    await tick(delivery);
    expect((await messages()).single['content'], '小灯做好啦。');
    expect(calls, 1);
  });

  for (final reset in [false, true]) {
    test('checkpoint after restart, same user ID, further context reset=$reset', () async {
      expect((await db.beginFreshConversationContext()).applied, isTrue);
      await runner(() async {
        await db.tryAcquireLocalLease('chat_turn_lease');
        return _reply('沿着前面聊的事，小灯做好啦。');
      }).runOnce();
      expect((await notice())['phase'], 'generated');
      expect((await notice())['conversation_context_reset_count'], '1');
      await db.releaseLocalLease('chat_turn_lease');
      if (reset) expect((await db.beginFreshConversationContext()).applied, isTrue);
      final restarted = runner(() async => _reply('小灯做好啦，点一下试试。'));
      await restarted.runOnce();
      if (reset) {
        expect(await messages(), isEmpty);
        expect((await notice())['text'], isEmpty);
        expect((await notice())['form_context_json'], isEmpty);
        expect((await notice())['failures'], 0);
      }
      await tick(restarted);
      expect((await messages()).single['content'],
          reset ? '小灯做好啦，点一下试试。' : '沿着前面聊的事，小灯做好啦。');
      expect(calls, reset ? 2 : 1);
    });
  }

  test('reset during generation drops the late draft, not the ready work', () async {
    final delivery = runner(() async {
      if (calls == 1) {
        await db.beginFreshConversationContext();
        return _reply('这句还在旧对话里。');
      }
      return _reply('小灯做好了。');
    });
    await delivery.runOnce();
    expect(await messages(), isEmpty);
    expect((await notice())['status'], 'pending');
    expect((await notice())['text'], isEmpty);
    expect((await notice())['failures'], 0);
    expect((await store.get(id))['status'], 'ready');
    await tick(delivery);
    expect((await messages()).single['content'], '小灯做好了。');
    expect(calls, 2);
  });

  test('three chat interruptions spend no retries, even with a real earlier failure', () async {
    final delivery = runner(() async {
      if (calls == 1) return http.Response('unavailable', 503);
      if (calls <= 4) {
        await user(calls);
        return _reply('旧话题里的小灯。');
      }
      return _reply('刚做好一盏小灯。');
    });
    await delivery.runOnce();
    for (var i = 0; i < 3; i++) {
      await tick(delivery);
      final saved = await notice();
      expect(saved['status'], 'pending');
      expect(saved['preempt'], 'user_chat');
      expect(saved['failures'], 1);
      expect(saved['text'], isEmpty);
      expect(await messages(), isEmpty);
    }
    await tick(delivery);
    expect((await messages()).single['content'], '刚做好一盏小灯。');
    expect(calls, 5);
  });

  test('three real failures pause, manual retry wakes a sleeping outbox', () async {
    final poll = CreativeQueuePoll();
    final delivery = runner(() async => http.Response('unavailable', 503));
    for (var i = 0; i < 4; i++) { await tick(delivery); }
    expect(calls, CreativeDelivery.maxAttempts);
    expect((await notice())['status'], 'paused');
    expect((await notice())['failures'], CreativeDelivery.maxAttempts);
    await delivery.runOnce(poll: poll);
    expect(poll.begin(clock.add(const Duration(seconds: 5))), isFalse);
    await delivery.retry(id);
    await runner(() async => _reply('小灯亮了。')).runOnce(poll: poll);
    expect((await messages()).single['content'], '小灯亮了。');
  });

  test('empty queue backs off, rechecks without a signal, and sees a racing commission', () async {
    final poll = CreativeQueuePoll();
    expect(poll.begin(clock), isTrue);
    poll.markEmpty(clock);
    expect(poll.begin(clock.add(const Duration(seconds: 5))), isFalse);
    clock = clock.add(const Duration(seconds: 30));
    expect(poll.begin(clock), isTrue);
    expect(await store.list(pendingOnly: true, includePrivate: true), isEmpty);
    final queued = await store.commission(deepThinking: true, requestId: 'next',
        messageId: 'other', brief: '做一个钟', requestQuote: '做一个钟', latestText: '做一个钟');
    poll.markEmpty(clock);
    clock = clock.add(const Duration(seconds: 5));
    expect(poll.begin(clock), isTrue);
    expect((await store.list(pendingOnly: true, includePrivate: true)).single['id'], queued['id']);
    expect(poll.begin(clock.add(const Duration(seconds: 5))), isTrue);
  });
}
