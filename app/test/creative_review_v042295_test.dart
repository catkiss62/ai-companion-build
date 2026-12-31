import 'dart:convert';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/creative/creative_autonomy_policy.dart';
import 'package:ai_companion_localfirst/core/creative/creative_contract.dart';
import 'package:ai_companion_localfirst/core/creative/creative_store.dart';
import 'package:ai_companion_localfirst/core/creative/creative_inspiration_engine.dart';
import 'package:ai_companion_localfirst/core/self/dream_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final now = DateTime(2026, 10, 12, 12);
  late AppDatabase db;
  late CreativeStore store;
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    store = CreativeStore(db);
  });
  tearDown(() => db.closeForTesting());
  Future<void> msg(String id) async {
    await db.insertMessage(
      ChatMessage(
        id: id,
        role: 'user',
        content: '这一片树叶的颜色很漂亮',
        createdAt: now.subtract(const Duration(minutes: 5)),
      ),
    );
  }

  Future<void> restore() async {
    await db.importAll(
      Map<String, dynamic>.from(jsonDecode(jsonEncode(await db.exportAll()))),
    );
  }

  Map<String, dynamic> choose(Map<String, Object?> input, String action) {
    final src = (input['sources'] as List).whereType<Map>().first;
    return {
      'classification': [
        {'id': src['id'], 'kind': 'experience'},
      ],
      'action': action,
      'idea_id': '',
      'brief': '记录树叶的颜色',
      'motive': '想留住这个颜色',
      'evidence': [
        {'id': src['id'], 'quote': src['text']},
      ],
    };
  }

  Future<Map<String, dynamic>> state() async => CreativeContract.decode(
    await db.getSetting(CreativeAutonomyPolicy.stateKey),
  );
  test(
    'turning on after restoring a disabled account excludes pre-restore chat',
    () async {
      await store.setAutonomyEnabled(false);
      await msg('imported');
      expect(await db.getSetting(CreativeAutonomyPolicy.stateKey), isNull);
      await restore();
      await store.setAutonomyEnabled(true);
      List<Map> seen = [];
      final didThink = await CreativeInspirationEngine(
        db,
        reviewer: (m) async {
          seen = (m['sources'] as List).cast<Map>();
          return choose(m, 'start');
        },
      ).maybeThink(now: now, manual: true);
      expect(didThink, false);
      expect(seen, isEmpty);
      expect(await store.list(includePrivate: true), isEmpty);
    },
  );
  test(
    'a new hold preserves all frozen ideas from a full restored archive before manual resume',
    () async {
      await store.setAutonomyEnabled(true);
      final count = CreativeAutonomyPolicy.maxIdeas;
      // R11 requires a live quote for manual resume. Keep the archive source
      // distinct from the fresh message used for the new hold after restore.
      await db.insertMessage(
        ChatMessage(
          id: 'archive-input',
          role: 'user',
          content: '落日把整片山坡染成了橘色。',
          createdAt: now.subtract(const Duration(hours: 1)),
        ),
      );
      final source = (await DreamStore.originals(
        await db.database,
        const ['chat:archive-input'],
      )).values.single;
      await db.setSetting(
        CreativeAutonomyPolicy.stateKey,
        jsonEncode({
          'schema': 1,
          'ideas': [
            for (var i = 0; i < count; i++)
              {
                'id': 'old-$i',
                'brief': '旧构思$i',
                'motive': '当时的想法',
                'evidence': [
                  {
                    'id': source.id,
                    'quote': source.text,
                    'fingerprint': source.fingerprint,
                  },
                ],
                'status': 'held',
              },
          ],
        }),
      );
      await restore();
      expect(
        ((await state())['ideas'] as List).where(
          (i) => i['restore_frozen'] == true,
        ),
        hasLength(count),
      );
      await msg('fresh');
      expect(
        await CreativeInspirationEngine(
          db,
          reviewer: (m) async => choose(m, 'hold'),
        ).maybeThink(now: now, manual: true),
        true,
      );
      expect(
        ((await state())['ideas'] as List).where(
          (i) => i['restore_frozen'] == true,
        ),
        hasLength(count),
      );
      final choices = await store.restoreChoices();
      expect(choices.length, count);
      expect(await store.resumeImported(choices.firstWhere((c) => c.id == 'old-0')), true);
      expect((await store.restoreChoices()).length, count - 1);
      expect(((await state())['ideas'] as List).where((i) => i['restore_kept'] == true).single['id'], 'old-0');
      expect(
        ((await state())['ideas'] as List).map((i) => i['id']),
        contains('old-0'),
      );
    },
  );
  test('a restored idea without evidence stays frozen and cannot be resumed', () async {
    await store.setAutonomyEnabled(true);
    await db.setSetting(
      CreativeAutonomyPolicy.stateKey,
      jsonEncode({
        'schema': 1,
        'ideas': [
          {
            'id': 'unverified',
            'brief': '旧构思',
            'motive': '当时的想法',
            'evidence': [],
            'status': 'held',
          },
        ],
      }),
    );
    await restore();
    expect(((await state())['ideas'] as List).single['restore_frozen'], isTrue);
    expect(await store.restoreChoices(), isEmpty);
  });
  Future<void> excludedBatch(int previous) async {
    final sql = await db.database;
    final base = now
        .subtract(const Duration(hours: 1))
        .millisecondsSinceEpoch;
    await sql.transaction((txn) async {
      for (var i = 0; i < 240; i++) {
        await txn.insert('messages', {
          'id': 'ignored-$i',
          'role': i.isEven ? 'user' : 'assistant',
          'content': '旧角色扮演对白',
          'worldbook_context_json': jsonEncode({
            'v': 1,
            'roleplay_session_id': 'session-old',
          }),
          'created_at': base + i,
          'source_ingest_seq': previous + i + 1,
        });
      }
    });
  }

  test('R29.7.19 automatic review advances over 240 exclusions despite old insight evidence', () async {
    await store.setAutonomyEnabled(true);
    await db.setSetting('background_offpeak_enabled', '0');
    await msg('old');
    final original = (await DreamStore.originals(await db.database, ['chat:old'])).values.single;
    await db.setSetting(DreamStore.stateKey, jsonEncode({
      'insights': [{
        'id': 'colors', 'domain': 'general', 'understanding': '我喜欢看树叶的颜色。',
        'evidence': [{
          'id': original.id, 'quote': original.text,
          'fingerprint': original.fingerprint, 'at': original.at,
        }],
      }],
    }));
    final calls = <List<Map>>[];
    final engine = CreativeInspirationEngine(db, reviewer: (input) async {
      calls.add((input['sources'] as List).cast<Map>());
      return {'action': 'none'};
    });
    expect(await engine.maybeThink(now: now), isTrue);
    expect(calls.single.single['id'], original.id);
    expect(calls.single.single['fresh'], isFalse);
    final prior = await state();
    final seq = prior['cursor']['chat_seq'] as int;
    await excludedBatch(seq);
    await db.insertMessage(ChatMessage(id: 'new', role: 'user',
        content: '刚才一阵风吹落了一片黄叶。', createdAt: now.add(const Duration(minutes: 1))));
    final later = now.add(const Duration(hours: 7));
    expect(await engine.maybeThink(now: later), isFalse);
    final advanced = await state();
    expect(advanced['cursor']['chat_seq'], seq + 240);
    expect(advanced['fingerprint'], prior['fingerprint']);
    expect(advanced['next_at'], prior['next_at']);
    expect(calls, hasLength(1));
    expect(await engine.maybeThink(now: later), isTrue);
    expect(calls, hasLength(2));
    expect(calls.last.map((s) => s['id']), ['chat:new', original.id]);
    expect(calls.last.first['fresh'], isTrue);
    expect((await state())['cursor']['chat_seq'], seq + 241);
  });

  test(
    'an ordinary first batch of excluded material advances to newer eligible experience',
    () async {
      await store.setAutonomyEnabled(true);
      await db.setSetting(
        CreativeAutonomyPolicy.stateKey,
        jsonEncode({
          'schema': 1,
          'ideas': [],
          'cursor': {
            'chat_seq': 0,
            'chat_at': 0,
            'chat_id': '',
            'web_at': 0,
            'web_id': '',
          },
        }),
      );
      await excludedBatch(0);
      await msg('fresh');
      var calls = 0;
      final engine = CreativeInspirationEngine(
        db,
        reviewer: (m) async {
          calls++;
          return choose(m, 'hold');
        },
      );
      expect(await engine.maybeThink(now: now, manual: true), false);
      expect((await state())['cursor']['chat_seq'], 240);
      expect(
        await engine.maybeThink(
          now: now.add(const Duration(hours: 7)),
          manual: true,
        ),
        true,
      );
      expect(calls, 1);
    },
  );
}
