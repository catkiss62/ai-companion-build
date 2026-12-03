import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/core/self/dream_contract.dart';
import 'package:ai_companion_localfirst/core/self/dream_engine.dart';
import 'package:ai_companion_localfirst/core/self/dream_catchup.dart';
import 'package:ai_companion_localfirst/core/self/dream_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> change(
  String id,
  String understanding,
  List<DreamSource> sources,
) => {
  'action': 'upsert',
  'id': id,
  'domain': 'play',
  'stance': 'tentative',
  'understanding': understanding,
  'choice': '我可以尝试一种节奏。',
  'uncertainty': '还可以继续观察。',
  'reason': '这些经历给我留下了不同的印象。',
  'basis': 'reinterpretation',
  'evidence': [
    for (final s in sources)
      {'id': s.id, 'quote': s.text.substring(0, 6), 'role': 'support'},
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  final now = DateTime(2026, 12, 3, 12);
  final day = DreamContract.day(now);
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() async {
    await db.closeForTesting();
  });
  Future<Map<String, dynamic>> cursor() async {
    final sql = await db.database;
    final row = (await sql.query(
      'messages',
      columns: ['source_ingest_seq', 'created_at', 'id'],
      orderBy: 'source_ingest_seq DESC',
      limit: 1,
    )).single;
    return {
      'chat_seq': row['source_ingest_seq'],
      'chat_at': row['created_at'],
      'chat_id': row['id'],
      'web_at': 0,
      'web_id': '',
    };
  }

  Future<void> put(
    String id,
    String text,
    DateTime at, {
    String role = 'user',
    bool rp = false,
  }) => db.insertMessage(
    ChatMessage(
      id: id,
      role: role,
      content: text,
      createdAt: at,
      worldBookContextJson: rp
          ? const WorldBookTurnContext(roleplaySessionId: 'fiction').encode()
          : '',
    ),
  );

  test(
    'nearest three roleplay rows cannot hide a fourth qualified original',
    () async {
      final base = now.subtract(const Duration(hours: 2));
      await put('old', '蓝鸦落进了白杨树，鸟语停下的时候。', base, role: 'assistant');
      for (int i = 1; i <= 3; i++) {
        await put(
          'rp$i',
          '这是一段角色扮演的台词$i。',
          base.add(Duration(minutes: i)),
          rp: true,
        );
      }
      await put(
        'real',
        '蓝鸦落进了白杨树，白色树叶摇曳。',
        base.add(const Duration(minutes: 4)),
      );
      final store = DreamStore(db);
      final sql = await db.database;
      final original = (await DreamStore.originals(sql, [
        'chat:old',
      ])).values.single;
      final old = DreamContract.apply(
        payload: {
          'changes': [
            change('watch.own', '我会停下来看树叶摇摇晃晃。', [original]),
          ],
        },
        state: {},
        sources: [original],
        now: base,
      )!;
      await db.setSetting(
        DreamStore.stateKey,
        jsonEncode({
          ...old,
          'cursor': await cursor(),
          'last_weekly_at': now.millisecondsSinceEpoch,
        }),
      );
      await sql.insert('qq_receipts', {
        'id': 'old@0',
        'message_id': 'old',
        'message_revision': 0,
        'created_at': base.millisecondsSinceEpoch,
        'source_stamp': '[]',
      });
      expect(await store.usableInsights(), isEmpty);
      expect((await DreamStore.originals(sql, ['chat:real'])).keys, [
        'chat:real',
      ]);
      final seen = <Map<String, Object?>>[];
      final engine = DreamEngine(
        db,
        reviewer: (m) async {
          seen.add(m);
          return {'changes': []};
        },
      );
      expect(await engine.maybeDream(now: now, manual: true), true);
      expect(seen, hasLength(1));
      expect(
        (seen.first['sources'] as List).whereType<Map>().map((s) => s['id']),
        contains('chat:real'),
      );
      final state = await store.load();
      expect(state['evidence_policy'], 2);
      expect(state['insights'], hasLength(1));
      expect(
        await engine.maybeDream(
          now: now.add(const Duration(minutes: 1)),
          manual: true,
        ),
        false,
      );
      final later = now.add(const Duration(days: 1));
      await put(
        'later',
        '冰箱漏水、账单号码更新。',
        later.subtract(const Duration(minutes: 20)),
      );
      expect(await engine.maybeDream(now: later, manual: true), true);
      expect(seen, hasLength(2));
      expect(await store.usableInsights(), isEmpty);
    },
  );

  test(
    'legitimate ten-by-six current and replaced draft integrates inside the budget',
    () async {
      final base = now.subtract(const Duration(days: 2));
      final sql = await db.database;
      final store = DreamStore(db);
      const subjects = [
        '颜色搭配',
        '观察鸟鸣',
        '谈话节奏',
        '协作游戏',
        '空间构图',
        '记录风景',
        '练习耐心',
        '推理解谜',
        '面对变化',
        '描述情绪',
      ];
      String longText(String prefix, int i) {
        final subject = subjects[(i ~/ 6) % 10];
        final line =
            '关于$subject，第${i % 6 + 1}次观察让我注意到更细微的差异。我把当时的顺序、印象和自己的反应逐项记下。';
        return '$prefix${i.toString().padLeft(3, '0')}：$subject。' + line * 50;
      }

      for (int i = 0; i < 60; i++)
        await put('base$i', longText('A', i), base.add(Duration(seconds: i)));
      final baselineSources = await DreamStore.originals(sql, [
        for (int i = 0; i < 60; i++) 'chat:base$i',
      ]);
      Map<String, dynamic> state = {};
      for (int i = 0; i < 10; i++) {
        final refs = [
          for (int k = 0; k < 6; k++) baselineSources['chat:base${i * 6 + k}']!,
        ];
        state = DreamContract.apply(
          payload: {
            'changes': [change('topic.$i', '面对${subjects[i]}时我习惯先独立观察。', refs)],
          },
          state: state,
          sources: refs,
          now: base,
        )!;
      }
      final baselineCursor = await cursor();
      await db.setSetting(
        DreamStore.stateKey,
        jsonEncode({
          ...state,
          'cursor': baselineCursor,
          'last_success_day': day,
          'last_weekly_at': now.millisecondsSinceEpoch,
          'evidence_policy': 2,
        }),
      );
      for (int i = 0; i < 102; i++)
        await put(
          'new$i',
          i < 60 ? longText('B', i) : '额外素材无须处理$i',
          base.add(Duration(minutes: 5, seconds: i)),
        );
      await db.setSetting(DreamEngine.catchupBatchKey, '12');
      int rewrites = 0, calls = 0;
      final engine = DreamEngine(
        db,
        reviewer: (m) async {
          calls++;
          if (m['phase'] == 'catchup_integrate') {
            expect((m['sources'] as List), hasLength(120));
            expect(jsonEncode(m).length, lessThan(180000));
            return {'changes': []};
          }
          expect(m['phase'], 'catchup_read');
          final fresh = (m['sources'] as List)
              .cast<Map>()
              .where((s) => s['fresh'] == true)
              .toList();
          final changes = <Map<String, dynamic>>[];
          for (
            var i = 0;
            i + 6 <= fresh.length && rewrites < 10 && changes.length < 2;
            i += 6
          ) {
            final refs = fresh
                .skip(i)
                .take(6)
                .map(
                  (s) => DreamSource(
                    id: s['id'],
                    kind: s['kind'],
                    text: s['text'],
                    at: s['at'],
                    fresh: true,
                  ),
                )
                .toList();
            changes.add(
              change(
                'topic.$rewrites',
                '讨论${subjects[rewrites]}时我愿意先交换彼此的看法。',
                refs,
              ),
            );
            rewrites++;
          }
          return {'changes': changes};
        },
      );
      expect(await engine.maybeDream(now: now, manual: true), true);
      for (
        int i = 0;
        i < 35 && (await store.load())['catchup']['ready'] != true;
        i++
      ) {
        await engine.maybeDream(now: now, manual: true);
      }
      final midway = await store.load();
      expect(midway['catchup']['ready'], true);
      expect(rewrites, 10);
      final material = await DreamCatchup.integrationMaterial(
        db,
        midway,
        Map<String, dynamic>.from(midway['catchup']),
      );
      final chars = jsonEncode(
        material.sources.map((s) => s.toJson()).toList(),
      ).length;
      expect(material.sources, hasLength(120));
      expect(chars, greaterThan(180000));
      final before = calls;
      expect(await engine.maybeDream(now: now, manual: true), true);
      expect((await store.load())['catchup'], isNull);
      expect(calls, before + 1);
    },
  );
}
