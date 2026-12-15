import 'package:ai_companion_localfirst/core/creative/creative_inspiration_engine.dart';
import 'package:ai_companion_localfirst/core/creative/creative_occasion.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime(2026, 12, 23, 12);
  final festivalDates = CreativeOccasion.calendar(now);
  const gift = {
    'gift_for_partner': true,
    'target_day': '2026-12-25',
    'occasion': '圣诞节',
  };

  String? resolve(Map decision, {String? quote, String? heldDay}) =>
      CreativeOccasion.targetDay(
        now: now,
        festivalDates: festivalDates,
        decision: decision,
        heldDay: heldDay,
        chatEvidence: [
          if (quote != null)
            (
              quote: quote,
              at: DateTime(2026, 12, 22, 23, 55).millisecondsSinceEpoch,
            ),
        ],
      );

  test('a verified local calendar entry requires an explicit partner gift', () {
    expect(festivalDates['2026-12-25'], contains('圣诞节'));
    expect(
      CreativeOccasion.calendar(DateTime(2026, 2, 16))['2026-02-17'],
      contains('春节'),
    );
    expect(resolve(gift), '2026-12-25');
    expect(resolve({'brief': '做一盏圣诞主题的小灯'}), isNull);
    expect(resolve({...gift, 'gift_for_partner': false}), isNull);
    expect(resolve({...gift, 'occasion': '元旦'}), isNull);
    expect(resolve({...gift, 'target_day': '2026-02-30'}), isNull);
    expect(resolve({...gift, 'target_day': '2025-12-25'}), isNull);
    expect(resolve({...gift, 'target_day': '2027-12-25'}), isNull);
  });

  test('date evidence for a personal occasion is grounded in chat', () {
    final birthday = {...gift, 'occasion': '生日'};
    expect(resolve(birthday), isNull);
    expect(resolve(birthday, quote: '我的生日是12月25日'), '2026-12-25');
    expect(resolve(birthday, quote: '这张明信片写着12月25日'), isNull);
    expect(resolve(birthday, quote: '我的生日是12月26日'), isNull);
    final agreed = {...gift, 'occasion': '约定'};
    expect(resolve(agreed, quote: '约好在2026-12-25'), '2026-12-25');
    expect(resolve(agreed, quote: '约好在2027-12-25'), isNull);
    expect(
      resolve({...agreed, 'target_day': '2026-12-23'}, quote: '那就约在明天'),
      '2026-12-23',
    );
  });

  test('a held idea keeps its original day unless explicitly changed', () {
    expect(resolve({}, heldDay: '2026-12-25'), '2026-12-25');
    expect(resolve({}, heldDay: '2026-12-21'), '2026-12-21');
    expect(
      resolve({'target_day': '2026-12-21'}, heldDay: '2026-12-21'),
      '2026-12-21',
    );
    expect(resolve({'gift_for_partner': false}, heldDay: '2026-12-25'), isNull);
  });

  test(
    'one existing inspiration review carries the day to the queued work',
    () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final store = CreativeStore(db);
      await store.setAutonomyEnabled(true);
      await db.insertMessage(
        ChatMessage(
          id: 'source',
          role: 'user',
          content: '今天街边暖色小灯都亮起来了，很漂亮',
          createdAt: now.subtract(const Duration(hours: 1)),
        ),
      );
      var calls = 0;
      final engine = CreativeInspirationEngine(
        db,
        reviewer: (input) async {
          calls++;
          expect(
            (input['festival_dates'] as Map)['2026-12-25'],
            contains('圣诞节'),
          );
          final source = (input['sources'] as List).whereType<Map>().first;
          return {
            ...gift,
            'action': 'start',
            'brief': '亮起的小灯',
            'motive': '想把这份暖意做成圣诞礼物送给你',
            'classification': [
              {'id': source['id'], 'kind': 'experience'},
            ],
            'evidence': [
              {'id': source['id'], 'quote': source['text']},
            ],
          };
        },
      );
      expect(await engine.maybeThink(now: now, manual: true), isTrue);
      expect(calls, 1);
      final work = (await store.list(includePrivate: true)).single;
      expect(work['target_day'], '2026-12-25');
      expect(work['visibility'], 'private');
      expect(work['status'], 'queued');
    },
  );
}
