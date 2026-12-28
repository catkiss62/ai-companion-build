import 'dart:convert';

import 'package:ai_companion_localfirst/core/continuity/daily_continuity_engine.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/memory/memory_grounding_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/thought.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  final now = DateTime(2026, 12, 28, 20);
  final past = now.subtract(const Duration(hours: 52));

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    await db.execute(
        'CREATE TABLE messages(id TEXT PRIMARY KEY, role TEXT, created_at INTEGER)');
  });
  tearDown(() async => db.close());

  CompanionThought thought(String source,
          {DateTime? born, DateTime? fed, DateTime? resurfaced}) =>
      CompanionThought(
        id: 'old-idea',
        text: '还等着一起去看展。',
        driveKey: 'attachment',
        kind: 'flit',
        strength: .18,
        source: source,
        bornAt: born ?? past,
        lastFedAt: fed,
        lastResurfacedAt: resurfaced,
        updatedAt: now,
      );

  Future<String> note(CompanionThought item,
          {DateTime? memory, DateTime? game}) =>
      MemoryGroundingPolicy.selectedThoughtTemporalNote(db, item,
          now: now, memoryTime: memory, gameOutcomeTime: game);

  test('maintenance and delayed extraction do not advance an old chat event',
      () async {
    await db.insert('messages', {
      'id': 'reply',
      'role': 'assistant',
      'created_at': past.millisecondsSinceEpoch,
    });
    final result = await note(thought('conversation_turn:reply',
        fed: now.subtract(const Duration(minutes: 1)), resurfaced: now));
    expect(result, contains('last_evidence=2026-12-26 16:00'));
    expect(result, contains('age_days=2'));
    expect(result, contains('不能仅凭它'));
    expect(result, isNot(contains('age_minutes=0')));
    expect(await note(thought('conversation_turn:reply@r0|style:x', fed: now)),
        contains('age_days=2'));
  });

  test('legacy sources fall back to feed time or birth, never a tick', () async {
    final feed = now.subtract(const Duration(hours: 7));
    expect(await note(thought('conversation_turn:missing', fed: feed)),
        contains('age_hours=7'));
    expect(await note(thought('conversation')), contains('age_days=2'));
    final future = now.add(const Duration(minutes: 1));
    expect(await note(thought('conversation', born: future, fed: future)),
        contains('last_evidence=unknown'));
  });

  test('later replacement of a source cannot make the old thought fresh',
      () async {
    await db.insert('messages', {
      'id': 'item',
      'role': 'user',
      'created_at': now.millisecondsSinceEpoch,
    });
    expect(await note(thought('user_message:item', fed: past)),
        contains('age_days=2'));
    final fresh = await note(thought('user_message:item',
        fed: now, resurfaced: now.subtract(const Duration(hours: 2))));
    expect(fresh, contains('age_minutes=0'));
    expect(fresh, isNot(contains('旧念头')));
  });

  test('memory proof, game receipt and web source retain their own clocks',
      () async {
    await db.execute('DROP TABLE messages');
    expect(await note(thought('memory:x')), contains('last_evidence=unknown'));
    expect(await note(thought('memory:x'), memory: past),
        contains('age_days=2; memory_recall=true'));
    expect(await note(thought('mcp/cedar_game:toy'), game: past),
        contains('age_days=2'));
    expect(await note(thought('public_web_candidate:news')),
        contains('age_minutes=0'));
  });

  final wall = DateTime.now();
  final day = DateTime(wall.year, wall.month, wall.day - 2);
  final earlier = day.subtract(const Duration(minutes: 30));
  final tick = day.add(const Duration(hours: 12));
  String dayKey(DateTime value) => value.toIso8601String().substring(0, 10);

  Future<AppDatabase> datedFixture() async {
    final app = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(app.closeForTesting);
    await app.insertMessage(ChatMessage(id: 'reply', role: 'assistant',
        content: '一起去看展吧', createdAt: earlier));
    await app.upsertThought(id: 'old', text: '还等着一起去看展。', kind: 'flit',
        drive: DriveKey.curiosity, strength: .9, source: 'conversation_turn:reply',
        bornAt: earlier, lastFedAt: tick, lastResurfacedAt: tick);
    await (await app.database).update('thoughts',
        {'updated_at': tick.millisecondsSinceEpoch}, where: "id='old'");
    return app;
  }

  test('an overnight maintenance tick cannot crowd out a new midnight fact',
      () async {
    final app = await datedFixture();
    await app.insertMessage(ChatMessage(id: 'today', role: 'user',
        content: '今天看书', createdAt: day));
    await app.upsertThought(id: 'new', text: '今天看书', drive: DriveKey.curiosity,
        kind: 'flit', strength: .4, source: 'conversation_turn:today',
        bornAt: day, lastFedAt: tick);
    await DailyContinuityEngine(app).maybeRefresh(now: tick, force: true);
    final yesterday = (await app.dailyContinuityForDay(dayKey(earlier)))!;
    final today = (await app.dailyContinuityForDay(dayKey(day)))!;
    expect(yesterday.cares.single.id, 'old');
    expect(yesterday.cares.single.updatedAt, earlier);
    expect(today.cares.single.id, 'new');
    expect(today.cares.single.updatedAt, day);
    expect((await app.latestDailyContinuity(limit: 2))
        .map((record) => record.cares.single.id), ['new', 'old']);
    // Ungrouped relationship cards still describe active state.
    expect((await app.currentThoughtsForPresentation()).first.updatedAt, tick);
  });

  test('sealed cards hide wrong-day cares without editing the archived record',
      () async {
    final app = await datedFixture();
    final sql = await app.database;
    final key = dayKey(day);
    final stamp = tick.millisecondsSinceEpoch;
    await sql.insert('daily_continuity', {
      'id': 'sealed', 'local_day': key, 'window_start': day.millisecondsSinceEpoch,
      'window_end': DateTime(day.year, day.month, day.day + 1).millisecondsSinceEpoch,
      'created_at': stamp, 'updated_at': stamp, 'finalized_at': stamp,
      'cares_json': jsonEncode([
        {'id': 'old', 'text': '还等着一起去看展。', 'updated_at': stamp},
      ]),
    });
    expect((await app.latestDailyContinuity()).single.cares, isEmpty);
    expect((await app.phoneContinuityForDay(sql, key, diary: true))!.cares, isEmpty);
    expect((await app.dailyContinuityForDay(key))!.cares.single.id, 'old');
  });
}
