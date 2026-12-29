import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/memory/monthly_rest_days.dart';
import 'package:ai_companion_localfirst/core/memory/remembered_user_facts.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/features/memory/monthly_rest_days_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
  });

  test(
    'month boundaries, invalid data, empty confirmation and reset',
    () async {
      final feb = DateTime(2028, 2, 29, 23, 59);
      final mar = DateTime(2028, 3, 1);
      expect((await MonthlyRestDays.read(db, feb)).days, isNull);
      await MonthlyRestDays(feb, [29, 2, 2]).save(db);
      expect((await MonthlyRestDays.read(db, feb)).days, [2, 29]);
      expect((await MonthlyRestDays.read(db, mar)).days, isNull);
      await MonthlyRestDays(mar, []).save(db);
      expect((await MonthlyRestDays.read(db, mar)).days, isEmpty);
      await db.setSetting(MonthlyRestDays(feb, null).key, '[30]');
      expect((await MonthlyRestDays.read(db, feb)).days, isNull);
      await MonthlyRestDays(mar, null).save(db);
      expect((await MonthlyRestDays.read(db, mar)).days, isNull);
      expect(
        MonthlyRestDays(DateTime(2028, 12), null).key,
        isNot(MonthlyRestDays(DateTime(2029, 1), null).key),
      );
    },
  );

  test(
    'normal and proactive prompts place roster immediately after manual facts',
    () async {
      await RememberedUserFactsStore(db).save(
        const RememberedUserFacts([
          RememberedUserFact(subject: '早餐', content: '八点'),
        ]),
      );
      final date = DateTime(2026, 12, 4, 23, 13);
      await MonthlyRestDays(date, [6]).save(db);
      for (final mode in PromptGenerationMode.values) {
        final prompt = await PromptBuilder(db).buildChatPrompt(
          latestUserText: '今天休息吗',
          recent: [],
          desire: DesireSnapshot(),
          thoughts: [],
          mode: mode,
          now: date,
          nsfwActive: false,
          nsfwReferenceActive: false,
        );
        final messages = prompt.messages
            .map((m) => m['content'].toString())
            .toList();
        final facts = messages.indexWhere((s) => s.contains('用户明确保存的日常事实'));
        expect(facts, greaterThan(0));
        final roster = messages[facts + 1];
        expect(roster, contains('休息日为 6 日'));
        expect(roster, contains('今天 2026-12-04（周五）：工作日'));
        expect(roster, contains('明天 2026-12-05（周六）：工作日'));
        expect(roster, contains('临时调班或请假为先'));
        expect(roster, contains('周末习惯只作背景'));
        expect(roster, contains('起床时间以用户另外说过的安排为准'));
        expect(prompt.messages[facts + 1]['role'], 'system');
      }
    },
  );

  test('Saturday work and the next confirmed rest day stay explicit after midnight', () async {
    final date = DateTime(2026,12,18,1,21);
    await MonthlyRestDays(date, [6,12,13,20,26,27]).save(db);
    final prompt = (await MonthlyRestDays.forPrompt(db,date))!;
    expect(prompt, contains('后天 2026-12-20（周日）：休息日'));
    expect(prompt, contains('休息前最后一个工作日是 2026-12-19（周六）'));
    expect(prompt, contains('下一休息日是 2026-12-20'));
    expect(await MonthlyRestDays.forPrompt(db,DateTime(2026,12,18,18)), prompt);
    expect(await MonthlyRestDays.forPrompt(db,DateTime(2026,12,20)), isNot(contains('休息前最后一个工作日是')));
    expect(await MonthlyRestDays.forPrompt(db,DateTime(2026,12,31)), isNot(contains('下一休息日是')));
    await MonthlyRestDays(DateTime(2027,1),[2]).save(db);
    expect(await MonthlyRestDays.forPrompt(db,DateTime(2026,12,31)),contains('休息前最后一个工作日是 2027-01-01'));
  });

  test(
    'tomorrow uses the roster of its own local month, including New Year',
    () async {
      final dec = DateTime(2026, 12, 31, 23, 59);
      await MonthlyRestDays(dec, [31]).save(db);
      final unknown = await MonthlyRestDays.forPrompt(db, dec.toUtc());
      expect(unknown, contains('今天 2026-12-31（周四）：休息日'));
      expect(unknown, contains('明天 2027-01-01（周五）：排班未确认'));

      final jan = DateTime(2027, 1);
      await MonthlyRestDays(jan, []).save(db);
      expect(
        await MonthlyRestDays.forPrompt(db, dec),
        contains('明天 2027-01-01（周五）：工作日'),
      );
      await MonthlyRestDays(jan, [1]).save(db);
      expect(
        await MonthlyRestDays.forPrompt(db, dec),
        contains('明天 2027-01-01（周五）：休息日'),
      );

      final sat = DateTime(2026, 12, 5);
      await MonthlyRestDays(sat, [6]).save(db);
      expect(
        await MonthlyRestDays.forPrompt(db, sat),
        contains('今天 2026-12-05（周六）：工作日；明天 2026-12-06（周日）：休息日'),
      );
    },
  );

  test(
    'disabled roster omits both unknown and saved schedules from both chat modes',
    () async {
      final date = DateTime(2028, 2, 11);
      expect(await MonthlyRestDays.enabled(db), isTrue);
      await MonthlyRestDays.setEnabled(db, false);
      for (final selected in [
        null,
        <int>[],
        [4, 22],
      ]) {
        await MonthlyRestDays(date, selected).save(db);
        for (final mode in PromptGenerationMode.values) {
          final built = await PromptBuilder(db).buildChatPrompt(
            latestUserText: '今天休息吗',
            recent: [],
            desire: DesireSnapshot(),
            thoughts: [],
            mode: mode,
            now: date,
            nsfwActive: false,
            nsfwReferenceActive: false,
          );
          expect(
            built.messages.map((m) => m['content']).join(),
            isNot(contains('用户手动登记的月度排班')),
          );
        }
      }
      expect((await MonthlyRestDays.read(db, date)).days, [4, 22]);
      expect(await MonthlyRestDays.forPrompt(db, DateTime(2028, 3)), isNull);
      await MonthlyRestDays.setEnabled(db, true);
      expect(await MonthlyRestDays.forPrompt(db, date), contains('4、22 日'));
      expect(
        await MonthlyRestDays.forPrompt(db, DateTime(2028, 3)),
        contains('今天 2028-03-01（周三）：排班未确认'),
      );
    },
  );

  test('next month is visible early and weekend status follows the correct roster', () async {
    final april = DateTime(2027, 4, 30, 23, 59);
    final may = DateTime(2027, 5);
    await MonthlyRestDays(april, [5]).save(db);
    await MonthlyRestDays(may, [2, 9]).save(db);
    final early = (await MonthlyRestDays.forPrompt(db, DateTime(2027, 4, 1)))!;
    expect(early, contains('2027年5月：用户已确认下月排班，休息日为 2、9 日'));
    expect(early, contains('下一休息日是 2027-04-05'));
    final end = (await MonthlyRestDays.forPrompt(db, april))!;
    expect(end, contains('明天 2027-05-01（周六）：工作日'));
    expect(end, contains('后天 2027-05-02（周日）：休息日'));
    expect(end, contains('休息前最后一个工作日是 2027-05-01'));
    expect(end, contains('下一休息日是 2027-05-02'));
    await MonthlyRestDays(may, [1]).save(db);
    final changed = (await MonthlyRestDays.forPrompt(db, april))!;
    expect(changed, contains('明天 2027-05-01（周六）：休息日'));
    expect(changed, contains('休息前最后一个工作日是 2027-04-30'));
    await MonthlyRestDays(april, null).save(db);
    final gap = (await MonthlyRestDays.forPrompt(db, april))!;
    expect(gap, contains('今天 2027-04-30（周五）：排班未确认'));
    expect(gap, contains('明天 2027-05-01（周六）：休息日'));
    expect(gap, isNot(contains('休息前最后一个工作日是')));
    await MonthlyRestDays(may, []).save(db);
    expect(await MonthlyRestDays.forPrompt(db, april), contains('已确认下月没有排定的休息日'));
    await MonthlyRestDays(may, null).save(db);
    expect(await MonthlyRestDays.forPrompt(db, april), contains('明天 2027-05-01（周六）：排班未确认'));
  });

  test('only real calendar maintenance expires keys, preserving flags and leap-day settings', () async {
    final dec = MonthlyRestDays(DateTime(2027, 12), [31]);
    final jan = MonthlyRestDays(DateTime(2028, 1), []);
    final feb = MonthlyRestDays(DateTime(2028, 2), [29]);
    final mar = MonthlyRestDays(DateTime(2028, 3), [1]);
    for (final roster in [dec, jan, feb, mar]) {
      await roster.save(db);
    }
    const unrelated = 'user_rest_days_v1_2027_12_backup';
    await db.setSetting(unrelated, 'keep');
    await MonthlyRestDays.forPrompt(db, DateTime(2023, 4));
    expect((await MonthlyRestDays.read(db, dec.month)).days, [31]);
    await MonthlyRestDays.setEnabled(db, false);
    DateTime now() => DateTime(2028, 1, 31);
    await MonthlyRestDays.retainWindow(db, now);
    await expectLater(dec.save(db, clock: now), throwsStateError);
    expect(await db.getSetting(dec.key), isNull);
    expect(await db.getSetting(mar.key), isNull);
    expect(await db.getSetting(unrelated), 'keep');
    expect((await MonthlyRestDays.read(db, jan.month)).days, isEmpty);
    expect((await MonthlyRestDays.read(db, feb.month)).days, [29]);
    expect(await MonthlyRestDays.forPrompt(db, now()), isNull);
    await MonthlyRestDays.setEnabled(db, true);
    expect(await MonthlyRestDays.forPrompt(db, now()), contains('下一休息日是 2028-02-29'));
  });

  // SQLite uses real asynchronous work, independent of the widget test clock.
  Future<void> waitForText(WidgetTester tester, String value) async {
    final wanted = find.textContaining(value);
    for (var i = 0; i < 80 && wanted.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
    expect(wanted, findsOneWidget);
  }

  testWidgets('month tabs keep drafts separate and roll December into January', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 720);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    var now = DateTime(2027, 12, 31, 23);
    final dec = MonthlyRestDays(now, [7]);
    final jan = DateTime(2028, 1);
    await tester.runAsync(() => dec.save(db));
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: SingleChildScrollView(child: MonthlyRestDaysCard(db, now: () => now)),
    )));
    Future<void> tap(String text) async {
      final button = find.text(text);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
    }
    await waitForText(tester, '排班已确认 · 1 天休息');
    await tap('3');
    await tap('下个月');
    expect(find.text('下月休息日 · 2028年1月'), findsOneWidget);
    expect(find.text('确认下月无休息日'), findsOneWidget);
    await tap('1');
    await tap('这个月');
    expect(find.text('本月有未保存的修改'), findsOneWidget);
    await tap('下个月');
    expect(find.text('下月有未保存的修改'), findsOneWidget);
    expect((await tester.runAsync(() => MonthlyRestDays.read(db, jan)))!.days, isNull);
    await tap('保存下月排班');
    await waitForText(tester, '排班已确认 · 1 天休息');
    expect((await tester.runAsync(() => MonthlyRestDays.read(db, dec.month)))!.days, [7]);
    expect((await tester.runAsync(() => MonthlyRestDays.read(db, jan)))!.days, [1]);
    await tap('2');
    now = jan;
    await tester.pump(const Duration(hours: 1));
    expect(find.text('本月休息日 · 2028年1月'), findsOneWidget);
    expect(find.text('本月有未保存的修改'), findsOneWidget);
    await tap('下个月');
    await waitForText(tester, '排班未知。');
    expect(find.text('下月休息日 · 2028年2月'), findsOneWidget);
    expect(find.text('29'), findsOneWidget);
    expect(find.text('30'), findsNothing);
    expect(await tester.runAsync(() => db.getSetting(dec.key)), isNull);
    await tap('确认下月无休息日');
    await waitForText(tester, '排班已确认 · 0 天休息');
    await tap('恢复为排班未知');
    await waitForText(tester, '排班未知。');
    expect((await tester.runAsync(() => MonthlyRestDays.read(db, jan)))!.days, [1]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('calendar keeps draft private until saved and permits reset', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: MonthlyRestDaysCard(db)),
        ),
      ),
    );
    await waitForText(tester, '排班未知。');
    await tester.tap(find.text('3'));
    await tester.pump();
    expect(
      (await tester.runAsync(
        () => MonthlyRestDays.read(db, DateTime.now()),
      ))!.days,
      isNull,
    );
    await tester.tap(find.text('保存本月排班'));
    await waitForText(tester, '排班已确认 · 1 天休息');
    expect(find.text('排班已确认 · 1 天休息'), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await waitForText(tester, '聊天不使用排班');
    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
    expect(await tester.runAsync(() => MonthlyRestDays.enabled(db)), isFalse);
    expect(find.text('排班已确认 · 1 天休息'), findsOneWidget);
    await tester.tap(find.text('恢复为排班未知'));
    await waitForText(tester, '排班未知。');
    expect(find.textContaining('排班未知。'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
