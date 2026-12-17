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
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 60));
    });
    await tester.pump();
    await tester.tap(find.text('3'));
    await tester.pump();
    expect(
      (await tester.runAsync(
        () => MonthlyRestDays.read(db, DateTime.now()),
      ))!.days,
      isNull,
    );
    await tester.tap(find.text('保存本月排班'));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 60));
    });
    await tester.pump();
    expect(find.text('排班已确认 · 1 天休息'), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 60));
    });
    await tester.pump();
    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
    expect(await tester.runAsync(() => MonthlyRestDays.enabled(db)), isFalse);
    expect(find.text('排班已确认 · 1 天休息'), findsOneWidget);
    await tester.tap(find.text('恢复为排班未知'));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 60));
    });
    await tester.pump();
    expect(find.textContaining('排班未知。'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
