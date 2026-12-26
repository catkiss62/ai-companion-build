import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/work_host_actions.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/phone/calendar_reminder_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('a reminder body grants no immediate cancellation, edit or audio', () {
    for (final goal in [
      '明天九点提醒我取消订单',
      '明天八点提醒我查询车票',
      '十分钟后提醒我不要迟到',
      '请提醒我删除文件',
      '提醒我把会议改到周五',
      '提醒我朗读课文',
      '提醒我不要响铃',
      '提醒我整理文档',
      '帮我设个提醒：查询订单',
      '别忘了提醒我关闭自动续费',
    ]) {
      final withdrawn = <String>{};
      expect(WorkHostActions.requested(goal, withdrawnAudio: withdrawn),
          {'remind'}, reason: goal);
      expect(withdrawn, isEmpty, reason: goal);
    }
    expect(WorkHostActions.requested('提醒我取消订单，完成后响一声'), {'remind', 'ring'});
    expect(WorkHostActions.requested('取消刚才的提醒'), {'cancel'});
    expect(WorkHostActions.requested('把喝水提醒改到明天八点'), {'reschedule'});
    expect(WorkHostActions.requested('朗读「提醒我查询，取消订单」'), {'speak'});
    for (final goal in [
      '别提醒我取消订单',
      '如何设置提醒我查询车票',
      '如果明天八点提醒我喝水',
      '能不能提醒我喝水？',
      '演示一下提醒我取消订单',
      '明天提醒我查询订单，算了，不要提醒了',
      '提醒我取消订单，别提醒我取消订单',
    ]) {
      expect(WorkHostActions.requested(goal), isEmpty, reason: goal);
    }
  });

  test('only an unquoted tail about the request declines creation', () {
    for (final goal in [
      '明天九点提醒我喝水这条不用了',
      '明天八点提醒我喝水这件事不用设置了',
      '明天九点提醒我喝水这个功能怎么用',
      '提醒我查询车票这条不用了',
      '提醒我取消订单这条不用了',
      '提醒我朗读课文这条不用了',
    ]) {
      expect(WorkHostActions.requested(goal), isEmpty, reason: goal);
    }
    for (final goal in [
      '明天提醒我「喝水这条不用了」',
      '明天提醒我喝水这条不用了之后改做运动',
      '提醒我告诉同事这条不用了',
      '提醒我这个功能怎么用',
      '提醒我问同事这个功能怎么用',
      '提醒我查询这个功能怎么用',
    ]) {
      expect(WorkHostActions.requested(goal), {'remind'}, reason: goal);
    }
    expect(WorkHostActions.requested('提醒我取消订单这条不用了，完成后响一声'), {'ring'});
  });

  late AppDatabase db;
  const key = CalendarReminderStore.settingKey;
  const channel = MethodChannel('ai_companion/system');
  final date = DateTime.now().add(const Duration(days: 3));
  final day = date.toIso8601String().substring(0, 10);
  WorkHostActions host(String order, String goal) => WorkHostActions(
      db, order, 'T', WorkHostActions.requested(goal),
      GenerationCancellationToken(), goal: goal);

  group('durable work reminders', () {
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'syncCalendarReminders') return true;
        throw MissingPluginException();
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    });

    test('payload verbs cannot touch the latest alarm or create extra items', () async {
      await host('old', '明天九点提醒我吃药').execute({
        'action': 'remind', 'text': '吃药', 'local_time': '${day}T09:00',
      });
      const goal = '十点提醒我取消两条提醒，十一点提醒我查询订单，不要提醒我查询订单';
      final next = host('new', goal);
      await expectLater(next.execute({'action': 'cancel'}), throwsFormatException);
      await expectLater(next.execute({
        'action': 'remind', 'text': '查询订单', 'local_time': '${day}T11:00',
      }), throwsFormatException);
      await next.execute({
        'action': 'remind', 'text': '取消两条提醒', 'local_time': '${day}T10:00',
      });
      expect(next.confirmed, {'remind'});
      expect((await CalendarReminderStore(db).load()).map((e) => e.title),
          ['吃药', '取消两条提醒']);
    });

    for (final goal in [
      '九点提醒我喝水这条不用了，十点提醒我取药',
      '十点提醒我取药，九点提醒我喝水这条不用了',
      '十点提醒我取药，九点提醒我喝水这个功能怎么用',
    ]) {
      test('declining one request preserves existing and unrelated reminders: $goal', () async {
        await host('old', '八点提醒我喝水').execute({
          'action': 'remind', 'text': '喝水', 'local_time': '${day}T08:00',
        });
        final next = host('new', goal);
        expect(next.allowed, {'remind'});
        await expectLater(next.execute({
          'action': 'remind', 'text': '喝水', 'local_time': '${day}T09:00',
        }), throwsFormatException);
        await next.execute({
          'action': 'remind', 'text': '取药', 'local_time': '${day}T10:00',
        });
        expect(next.confirmed, {'remind'});
        expect(await host('new', goal).verifyExisting(), hasLength(1));
        final rows = await CalendarReminderStore(db).load();
        expect(rows.map((r) => '${r.title}@${r.hour}'), ['喝水@8', '取药@10']);
      });
    }

    for (final repeat in ['weekly', 'daily', 'yearly', 'once']) {
      test('editing time preserves $repeat and verifies the original receipt', () async {
        final saved = <String, Object?>{
          'id': 'work-old', 'title': '喝水', 'year': 2024, 'month': 1, 'day': 5,
          'hour': 8, 'minute': 0, 'yearly': repeat == 'yearly',
          if (repeat != 'yearly') 'repeat': repeat,
          'weekdays': repeat == 'weekly' ? [2, 6] : <int>[],
          'enabled': repeat == 'daily', 'unknown': 'preserve',
        };
        await db.setSetting(key, jsonEncode([saved]));
        await db.setSetting('work_reminder_thread_work-old', 'T');
        const goal = '把喝水提醒改到明天十一点';
        final args = {'action': 'reschedule', 'target': '喝水', 'local_time': '${day}T11:30'};
        final reply = await host('move', goal).execute(args);
        expect(reply['enabled'], saved['enabled']);
        expect(reply['repeat'], repeat);
        expect((await host('move', goal).execute(args))['reused'], isTrue);
        expect(await host('move', goal).verifyExisting(), hasLength(1));
        expect(jsonDecode((await db.getSetting(key))!), [
          {...saved, 'year': date.year, 'month': date.month, 'day': date.day,
            'hour': 11, 'minute': 30},
        ]);
        final moved = (await CalendarReminderStore(db).load()).single;
        expect(moved.repeat, repeat);
        expect(moved.enabled, saved['enabled']);
        expect(moved.weekdays, saved['weekdays']);
      });
    }
  });
}
