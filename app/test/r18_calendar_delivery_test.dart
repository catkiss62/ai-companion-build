import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/phone/calendar_reminder_followup.dart';
import 'package:ai_companion_localfirst/core/phone/calendar_reminder_state.dart';
import 'package:ai_companion_localfirst/core/phone/calendar_reminder_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/system');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final title = List.filled(79, '准').join() + '🐳';
  late AppDatabase db;
  late DateTime clock;
  late CalendarReminder target;
  late Map<String, Object?> event;
  late String revision;
  late String occurrence;
  late int sequence;
  late int syncs;
  late List<Map<String, Object?>> notices;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    clock = DateTime.now();
    final start = clock.subtract(const Duration(seconds: 10));
    final due = DateTime(start.year, start.month, start.day, start.hour, start.minute);
    target = CalendarReminder(id: 'target', title: title, year: due.year,
        month: due.month, day: due.day, yearly: false, hour: due.hour, minute: due.minute);
    occurrence = 'target:${due.millisecondsSinceEpoch}';
    event = {
      'id': target.id, 'title': title, 'occurrence': occurrence,
      'startedAt': start.millisecondsSinceEpoch, 'scheduledAt': due.millisecondsSinceEpoch,
      'status': 'ringing', 'delivery': 'pending',
    };
    revision = await CalendarReminderStateStore.revision(await db.database);
    sequence = 1;
    syncs = 0;
    notices = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'calendarReminderState':
          return jsonDecode(jsonEncode({
            'revision': revision, 'sequence': sequence, 'records': [event],
          }));
        case 'markCalendarReminderDelivery':
          final args = Map<String, Object?>.from(call.arguments as Map);
          if (args['revision'] == revision && event['delivery'] == 'pending') {
            event['delivery'] = args['outcome'];
            sequence++;
          }
          return null;
        case 'syncCalendarReminders':
          syncs++;
          return true;
        case 'postCompanionNotification':
          notices.add(Map<String, Object?>.from(call.arguments as Map));
          return null;
        default:
          return null;
      }
    });
    await CalendarReminderStore(db).save([target]);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await db.closeForTesting();
  });

  CalendarReminderFollowup pass(CalendarReminderGenerator generate) =>
      CalendarReminderFollowup(db, now: () => clock, generator: generate);

  test('R18 long title survives unrelated calendar edits with one request', () async {
    var calls = 0;
    final worker = pass((messages, current, id) async {
      calls++;
      expect(messages.last['content'], contains(title));
      await CalendarReminderStore(db).save([
        const CalendarReminder(id: 'other', title: '开会',
            year: 2028, month: 8, day: 8, yearly: false),
        target,
      ]);
      expect(await current(), isTrue);
      return (text: '<emotion>正常</emotion>该出发啦', model: 'fixture');
    });
    await worker.deliverOne();
    clock = clock.add(const Duration(minutes: 6));
    await worker.deliverOne();
    expect(calls, 1);
    expect((await db.messageById('calendar-reminder:$occurrence'))?.content, '该出发啦');
    expect(notices, hasLength(1));
    expect(await worker.nextRetryDelay(), isNull);
  });

  test('R18 reject a changed target rule even if the same minute still matches', () async {
    final worker = pass((messages, current, id) async {
      final replacement = CalendarReminder.fromJson({...target.toJson(), 'repeat': 'daily'});
      expect(replacement.occurrenceTime(id), isNotNull);
      await CalendarReminderStore(db).save([replacement]);
      expect(await current(), isFalse);
      return (text: '原来的提醒', model: 'fixture');
    });
    await worker.deliverOne();
    expect(await db.messageById('calendar-reminder:$occurrence'), isNull);
    expect(notices, isEmpty);
  });

  test('R18 a confirmed reminder retries the body at 1 and 5 minutes without rearming', () async {
    var calls = 0;
    CalendarReminderFollowup worker() => pass((messages, current, id) async {
      calls++;
      if (calls < 3) return null;
      return (text: '<emotion>正常</emotion>提醒正文', model: 'fixture');
    });
    final first = worker();
    await first.deliverOne();
    expect(await first.nextRetryDelay(), const Duration(minutes: 1));
    event['status'] = 'confirmed';
    event['stoppedAt'] = clock.millisecondsSinceEpoch;
    sequence++;
    clock = clock.add(const Duration(seconds: 45));
    final resumed = worker();
    await resumed.deliverOne();
    expect(await resumed.nextRetryDelay(), const Duration(seconds: 15));
    expect(calls, 1);
    clock = clock.add(const Duration(seconds: 15));
    await resumed.deliverOne();
    expect(await resumed.nextRetryDelay(), const Duration(minutes: 5));
    clock = clock.add(const Duration(minutes: 5));
    await resumed.deliverOne();
    expect(await resumed.nextRetryDelay(), isNull);
    expect(calls, 3);
    expect(event['delivery'], 'delivered');
    expect(event['status'], 'confirmed');
    expect(notices.single['soundKey'], 'silent');
    expect(syncs, 1);
  });

  test('R18 failed body stops waking after three attempts', () async {
    var calls = 0;
    final worker = pass((messages, current, id) async {
      calls++;
      return null;
    });
    for (final minutes in [0, 1, 5]) {
      clock = clock.add(Duration(minutes: minutes));
      await worker.deliverOne();
    }
    expect(await worker.nextRetryDelay(), isNull);
    clock = clock.add(const Duration(hours: 1));
    await worker.deliverOne();
    expect(calls, 3);
    expect(notices, isEmpty);
    expect(syncs, 1);
  });

  test('R18 user response during retry wait cancels the next request', () async {
    var calls = 0;
    final worker = pass((messages, current, id) async {
      calls++;
      return null;
    });
    await worker.deliverOne();
    await db.insertMessage(ChatMessage(id: 'user', role: 'user', content: '收到',
        createdAt: DateTime.now()));
    expect(await worker.nextRetryDelay(), isNull);
    clock = clock.add(const Duration(minutes: 1));
    await worker.deliverOne();
    expect(event['delivery'], 'cancelled');
    expect(calls, 1);
    expect(notices, isEmpty);
  });
}
