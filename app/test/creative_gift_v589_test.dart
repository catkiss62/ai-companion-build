import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_delivery.dart';
import 'package:ai_companion_localfirst/core/creative/creative_release.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/proactive_intent.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late CreativeStore store;
  late CreativeDelivery delivery;
  late DateTime clock;
  const system = MethodChannel('ai_companion/system');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final notifications = <Map>[];
  var unread = 0;
  const source = '<button id="light">点亮</button><p id="state">亮了</p>';
  final version = CreativeContract.hash(source);
  final sourceKey = '${CreativeContract.sourcePrefix}$version';
  const today = '2026-12-25';

  setUp(() async {
    notifications.clear();
    unread = 0;
    messenger.setMockMethodCallHandler(system, (call) async {
      if (call.method == 'incrementOverlayUnread') unread++;
      if (call.method == 'postCompanionNotification')
        notifications.add(call.arguments as Map);
      return null;
    });
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CreativeStore(db);
    clock = DateTime(2026, 12, 25, 22);
    delivery = CreativeDelivery(
      db,
      now: () => clock,
      clientFactory: (_) => fail('local gift called the model'),
    );
    await store.setAutonomyEnabled(true);
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(system, null);
    await db.closeForTesting();
  });

  Future<String> ready({String? day = today, String ideaId = 'lamps'}) async {
    final finished = DateTime(2026, 12, 25, 18);
    final work = store.autonomousWork(
      {'id': ideaId, 'brief': '树叶里的灯', 'motive': '想留到今天送给你', 'evidence': []},
      finished,
      model: 'deepseek-flash',
      effort: 'max',
    );
    work.addAll({
      'status': 'ready',
      'title': '叶子灯',
      'current': version,
      'versions': [version],
      'completed_request': work['request_id'],
      'completed_at': finished.millisecondsSinceEpoch,
      if (day != null) 'target_day': day,
      'share_after': DateTime(2026, 12, 26).millisecondsSinceEpoch,
    });
    expect(await store.write({}, work, extra: {sourceKey: source}), isTrue);
    return work['id'] as String;
  }

  test(
    'ten quiet minutes from either side send one real card despite a recent quota entry',
    () async {
      final id = await ready();
      await db.setSetting('proactive_popup_mode', 'gentle');
      await db.setSetting('proactive_notification_sound', 'silent');
      await db.setSetting('proactive_notification_privacy', 'private');
      clock = DateTime(2026, 12, 25, 21, 59, 59);
      expect(await delivery.deliverGift(), isFalse);
      await db.insertMessage(
        ChatMessage(
          id: 'question',
          role: 'user',
          content: '晚安',
          createdAt: DateTime(2026, 12, 25, 21, 45),
        ),
      );
      await db.insertMessage(
        ChatMessage(
          id: 'reply',
          role: 'assistant',
          content: '睡吧',
          createdAt: DateTime(2026, 12, 25, 21, 55),
        ),
      );
      clock = DateTime(2026, 12, 25, 22, 4, 59);
      expect(await delivery.deliverGift(), isFalse);
      await (await db.database).insert('proactive_history', {
        'id': 'previous',
        'trigger_reason': 'ordinary',
        'decision': 'sent',
        'message_id': 'previous',
        'created_at': clock.millisecondsSinceEpoch,
      });
      clock = clock.add(const Duration(seconds: 1));
      expect(await delivery.deliverGift(), isTrue);
      final work = await store.get(id);
      final mid = work['completion_message_id'] as String;
      expect(
        mid,
        CreativeContract.completionMessageId(
          id,
          work['request_id'] as String,
          version,
        ),
      );
      final message = (await db.messageById(mid))!;
      expect(message.isProactive, isTrue);
      expect(message.expectsReply, isFalse);
      expect(message.content, contains('叶子灯'));
      expect(message.segments.single.text, message.content);
      expect(message.proactiveIntent, ProactiveIntentKind.socialShare.key);
      final card = (await store.forMessage(mid)).single;
      expect(card['card_kind'], 'delivered');
      expect(card['record_completed'], isTrue);
      expect(card['delivered_version'], version);
      expect(card['visibility'], 'shared');
      expect(await db.getSetting(CreativeRelease.ordinaryDayKey), isNot(today));
      clock = clock.add(const Duration(minutes: 15));
      expect(await delivery.deliverGift(), isFalse);
      expect(unread, 1);
      expect(notifications.single['messageId'], mid);
      expect(notifications.single['soundKey'], 'silent');
      expect(notifications.single['deliveryStyle'], 'quiet');
      expect(
        notifications.single['body'],
        ProactiveIntentKind.socialShare.privatePreview,
      );
      expect(await db.isLocalLeaseHeld('proactive_lease_until'), isFalse);
    },
  );

  test('ordinary, earlier and future works do not use the gift lane', () async {
    await ready(day: null);
    await ready(day: '2026-12-24', ideaId: 'earlier');
    await ready(day: '2026-12-26', ideaId: 'future');
    expect(await delivery.deliverGift(), isFalse);
    expect(await store.list(), isEmpty);
    expect(notifications, isEmpty);
  });

  test(
    'autonomy, chat and proactive leases and the exact source must still permit the gift',
    () async {
      await ready();
      await store.setAutonomyEnabled(false);
      expect(await delivery.deliverGift(), isFalse);
      await store.setAutonomyEnabled(true);
      expect(await db.tryAcquireLocalLease('chat_turn_lease'), isTrue);
      expect(await delivery.deliverGift(), isFalse);
      await db.releaseLocalLease('chat_turn_lease');
      expect(await db.tryAcquireProactiveLease(), isTrue);
      expect(await delivery.deliverGift(), isFalse);
      await db.releaseProactiveLease();
      await db.setSetting(sourceKey, 'stale');
      expect(await delivery.deliverGift(), isFalse);
      expect(await store.list(), isEmpty);
      expect(notifications, isEmpty);
      await db.setSetting(sourceKey, source);
      expect(await delivery.deliverGift(), isTrue);
    },
  );

  test('a rollover before commit cannot send yesterday’s greeting', () async {
    await ready();
    var calls = 0;
    final midnight = CreativeDelivery(
      db,
      now: () => calls++ == 0
          ? DateTime(2026, 12, 25, 23, 59, 59)
          : DateTime(2026, 12, 26),
    );
    expect(await midnight.deliverGift(), isFalse);
    expect(await store.list(), isEmpty);
    expect(await db.isLocalLeaseHeld('proactive_lease_until'), isFalse);
    expect(notifications, isEmpty);
  });
}
