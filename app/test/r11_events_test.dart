import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/turn_context_source.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/relationship_event.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late Database sql;
  final base = DateTime.now().subtract(const Duration(minutes: 5));
  const shared = '周六一起去看花';
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    sql = await db.database;
  });
  tearDown(() => db.closeForTesting());

  Future<({String id, TurnContextSource source})> turn(int n, {bool joint = true}) async {
    final user = ChatMessage(id: 'u$n', role: 'user', content: shared,
        createdAt: base.add(Duration(seconds: n * 2)));
    final reply = ChatMessage(id: 'a$n', role: 'assistant', content: '我也想去。',
        createdAt: base.add(Duration(seconds: n * 2 + 1)));
    final job = await db.createGenerationTurn(user: user, assistantMessageId: reply.id,
        model: 'deepseek-v4-flash', reasoningEffort: 'high');
    final run = (await db.claimGenerationJob(job.id))!;
    expect(await db.completeGenerationJobIfCurrent(jobId: job.id, runToken: run.runToken,
        assistant: reply), isTrue);
    return (id: job.id, source: TurnContextSource(user, joint ? reply : null));
  }

  Future<void> record(TurnContextSource source, double value) =>
      db.addRelationshipEvent(kind: 'promise', summary: shared, intensity: value,
          valence: -value, sourceMessageId: source.user.id, evidenceSource: source,
          metadata: {'topic_key': source.user.id});

  Future<bool> absorb(RelationshipEvent event) => db.assimilateRelationshipEventAtomic(
      event: event, pulses: {DriveKey.curiosity: .01}, baselineLearning: .02,
      thoughtDrive: DriveKey.curiosity, thoughtText: shared, thoughtStrength: .1);

  for (final joint in [true, false]) {
    test('R11 independent event returns with original strength after withdrawal: joint=$joint', () async {
      final first = await turn(1);
      await record(first.source, .3);
      final old = (await db.pendingRelationshipEvents()).single;
      expect(await absorb(old), isTrue);
      final second = await turn(2, joint: joint);
      await record(second.source, .8);
      // Retries must not overwrite the latest speaker or change either vote.
      await record(second.source, .9);
      await record(first.source, .95);
      expect(await sql.query('relationship_events'), hasLength(2));
      final current = (await db.recentRelationshipEvents()).single;
      expect(current.sourceMessageId, 'u2');
      expect(current.intensity, closeTo(.3 * .75 + .8 * .35, .000001));
      final pending = (await db.pendingRelationshipEvents()).single;
      expect(pending.intensity, .8);
      expect(pending.valence, -.8);
      final backup = jsonDecode(jsonEncode(await db.exportAll())) as Map<String, dynamic>;
      await db.importAll(backup);
      expect((await db.recentRelationshipEvents()).single.id, current.id);
      expect(await db.restartLatestCompletedReply('a2'), isNotNull);
      expect((await db.recentRelationshipEvents()).single.id, joint ? old.id : current.id);
      expect(await db.cancelGenerationJobByUser(second.id), isTrue);
      expect(await absorb(pending), isFalse);
      final restored = (await db.recentRelationshipEvents()).single;
      expect(restored.id, old.id);
      expect(restored.createdAt, old.createdAt);
      expect(restored.sourceMessageId, 'u1');
      expect(restored.metadata, old.metadata);
      expect(restored.intensity, old.intensity);
      expect(restored.valence, old.valence);
      expect(restored.internalizedAt, isNotNull);
      expect(await db.pendingRelationshipEvents(), isEmpty);
      expect(await db.restartLatestCompletedReply('a1'), isNotNull);
      expect(await db.cancelGenerationJobByUser(first.id), isTrue);
      expect(await db.recentRelationshipEvents(), isEmpty);
    });
  }

  for (final assimilate in [false, true]) {
    test('R11 only the current merged event can settle, once: assimilate=$assimilate', () async {
      final first = await turn(1);
      await record(first.source, .4);
      final old = (await db.pendingRelationshipEvents()).single;
      final second = await turn(2);
      await record(second.source, .6);
      expect(await absorb(old), isFalse);
      final merged = (await db.pendingRelationshipEvents()).single;
      expect(merged.intensity, closeTo(.4 * .75 + .6 * .35, .000001));
      if (assimilate) {
        expect(await absorb(merged), isTrue);
        expect(await absorb(merged), isFalse);
      }
      expect(await db.restartLatestCompletedReply('a2'), isNotNull);
      expect(await absorb(merged), isFalse);
      expect((await db.recentRelationshipEvents()).single.id, old.id);
      if (!assimilate) {
        expect((await db.pendingRelationshipEvents()).single.id, old.id);
        expect(await absorb(old), isTrue);
      }
      expect(await db.pendingRelationshipEvents(), isEmpty);
    });
  }

  test('R11 rolling 14-day merge uses the live chain and limits after grouping', () async {
    final now = DateTime.now();
    for (final days in [41, 24, 12, 0]) {
      await db.addRelationshipEvent(kind: 'trust', summary: shared, sourceMessageId: 'outside$days',
          intensity: .4);
      await sql.update('relationship_events',
          {'created_at': now.subtract(Duration(days: days)).millisecondsSinceEpoch},
          where: 'source_message_id = ?', whereArgs: ['outside$days']);
    }
    final events = await db.recentRelationshipEvents(limit: 2);
    expect(events.map((e) => e.sourceMessageId), ['outside0', 'outside41']);
    expect(events.first.intensity, closeTo((.4 * .75 + .4 * .35) * .75 + .4 * .35, .000001));
    expect((await db.relationshipEventsBetween(
        now.subtract(const Duration(days: 40)), now)).isEmpty, isTrue);
    await db.markRelationshipEventInternalized(events.first.id);
    expect((await db.pendingRelationshipEvents()).single.id, events.last.id);
  });
}
