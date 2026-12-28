import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/turn_context_source.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/desire/thought_lifecycle_engine.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ThoughtLifecycleEngine engine;
  final at = DateTime.now();
  final past = at.subtract(const Duration(days: 3));
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('active_brain', '1');
    await db.setSetting('transfer_lock', '0');
    engine = ThoughtLifecycleEngine(db: db);
  });
  tearDown(() => db.closeForTesting());

  Future<void> seed(
    String id, {
    String? source,
    String? topic,
    DateTime? fed,
    String text = '还想等那本海星图册',
    String state = 'dormant',
  }) => db.upsertThought(
    id: id,
    text: text,
    drive: DriveKey.attachment,
    kind: 'flit',
    strength: 0.18,
    lifecycleState: state,
    source: source ?? 'conversation_turn:$id',
    topicKey: topic ?? id,
    bornAt: fed ?? past,
    lastFedAt: fed ?? past,
  );

  Future<bool> evidence(String continuity, String text) =>
      db.applyPostTurnThoughtEvidenceAtomic(
        sourceMessageId: 'reply-$continuity',
        evidenceKey: continuity,
        text: text,
        drive: DriveKey.attachment,
        incomingStrength: 0.45,
        topicKey: 'book',
        continuity: continuity,
      );

  test(
    'a substitute can settle the dormant original without settling a separate wish',
    () async {
      await seed('book');
      await seed('other', text: '想去河边散步');
      for (var i = 0; i < 8; i++) {
        await seed('current$i', state: 'active', text: '现在的其他话题');
      }
      final current = await db.postTurnThoughtCandidates(limit: 8);
      expect(current, hasLength(8));
      final review = await db.reviewConversationThoughts(
        active: current,
        userText: '换成海星画册送给你了',
        at: at,
      );
      expect(review, hasLength(8));
      expect(review.where((t) => t.isDormant).single.topicKey, 'book');
      expect((await db.thoughtById('book'))!.isSettledConversation, isFalse);
      expect(await evidence('resolved', '双方同意换成画册，已经收到了'), isTrue);
      await engine.applyResponseOutcome(
        thoughtId: 'book',
        outcome: 'engaged',
        resolution: 0.3,
        responseMessageId: 'answer',
      );
      await engine.markResponseReceived(
        thoughtId: 'book',
        responseQuality: 0.9,
        responseMessageId: 'answer',
      );
      await engine.markResponseReceived(
        thoughtId: 'book',
        responseQuality: 0.9,
      );
      await evidence('continued', '又看到一本类似的图册');
      final closed = (await db.thoughtById('book'))!;
      expect(closed.isSettledConversation, isTrue);
      expect(closed.text, '双方同意换成画册，已经收到了');
      expect((await db.thoughtById('other'))!.isSettledConversation, isFalse);
      expect(
        await db.reviewConversationThoughts(
          active: [],
          userText: '海星图册',
          at: DateTime.now(),
        ),
        isEmpty,
      );
      await evidence('revised', '新出了一本续集，又有了新约定');
      expect((await db.thoughtById('book'))!.canDriveIntent, isTrue);
    },
  );

  test(
    'review is bounded and does not read withdrawn, external, anonymous or stale topics',
    () async {
      await seed('withdrawn');
      await db.setSetting('message_source_revision_v1:withdrawn', '2');
      await seed('stale', fed: at.subtract(const Duration(days: 8)));
      await seed('external', source: 'mcp/game:result');
      await seed('anonymous', topic: '');
      await seed('future', fed: at.add(const Duration(minutes: 10)));
      await seed('unrelated', text: '今天去躲雨');
      Future<List<String>> review(String text) async =>
          (await db.reviewConversationThoughts(
            active: [],
            userText: text,
            at: at,
          )).map((t) => t.id).toList();
      expect(await review('海星图册'), isEmpty);
      for (final id in ['a', 'b', 'c']) {
        await seed(id);
      }
      expect(await review('海星图册'), hasLength(2));
      expect(await review(''), isEmpty);
      expect(await review('天气怎么样'), isEmpty);
    },
  );

  test(
    'forced two-day resurfacing skips only settled chat, preserving a diverted subject',
    () async {
      await seed('book');
      await seed('diverted');
      await seed('open');
      await seed('settledByReply');
      await seed('legacy');
      await evidence('resolved', '已经收到');
      await engine.applyResponseOutcome(
        thoughtId: 'diverted',
        outcome: 'redirected',
        resolution: 0.0,
        responseMessageId: 'redirect',
      );
      await engine.applyResponseOutcome(
        thoughtId: 'settledByReply',
        outcome: 'resolved',
        resolution: 1.0,
        responseMessageId: 'resolved',
      );
      await engine.applyResponseOutcome(
        thoughtId: 'legacy',
        outcome: 'resolved',
        resolution: 1.0,
      );
      await (await db.database).update('thoughts', {
        'updated_at': past.millisecondsSinceEpoch,
        'snoozed_until': null,
      });
      await engine.advance(forceForDebug: true);
      for (final id in ['book', 'settledByReply', 'legacy']) {
        final t = (await db.thoughtById(id))!;
        expect(t.isSettledConversation, isTrue, reason: id);
        expect(t.resurfacedCount, 0);
      }
      for (final id in ['diverted', 'open']) {
        expect((await db.thoughtById(id))!.resurfacedCount, 1, reason: id);
      }
    },
  );

  test(
    'a deferral and an external game result keep their own semantics',
    () async {
      await seed('later', state: 'acted');
      await engine.applyResponseOutcome(
        thoughtId: 'later',
        outcome: 'deferred',
        resolution: 0.1,
        responseMessageId: 'wait',
      );
      final later = (await db.thoughtById('later'))!;
      expect(later.isSnoozed, isTrue);
      expect(later.isSettledConversation, isFalse);
      await seed('game', source: 'mcp/game:round', state: 'acted');
      await engine.applyResponseOutcome(
        thoughtId: 'game',
        outcome: 'resolved',
        resolution: 1.0,
        responseMessageId: 'game',
      );
      expect((await db.thoughtById('game'))!.residualStrength, greaterThan(0));
    },
  );

  test(
    'older retries and a stale action cannot overwrite a newer agreement',
    () async {
      Future<TurnContextSource> turn(String key, int hours) async {
        final date = past.add(Duration(hours: hours));
        final user = ChatMessage(
          id: 'user-$key',
          role: 'user',
          content: '新证据',
          createdAt: date,
        );
        final reply = ChatMessage(
          id: 'reply-$key',
          role: 'assistant',
          content: '回应',
          createdAt: date.add(const Duration(seconds: 1)),
        );
        await db.insertMessage(user);
        await db.insertMessage(reply);
        return TurnContextSource(user, reply);
      }

      Future<void> apply(TurnContextSource source, String action) async {
        expect(
          await db.applyPostTurnThoughtEvidenceAtomic(
            evidenceSource: source,
            sourceMessageId: source.assistant!.id,
            evidenceKey: action,
            text: action,
            drive: DriveKey.attachment,
            incomingStrength: 0.4,
            topicKey: 'book',
            continuity: action,
          ),
          isTrue,
        );
      }

      await seed('book', state: 'active');
      final early = await turn('earlier', 1);
      final late = await turn('later', 2);
      final newest = await turn('newest', 3);
      final snapshot = (await db.thoughtById('book'))!;
      await apply(late, 'resolved');
      await apply(early, 'revised');
      await engine.markActed(thought: snapshot, messageId: 'late-action');
      final closed = (await db.thoughtById('book'))!;
      expect(closed.isSettledConversation, isTrue);
      expect(closed.actionCount, 0);
      expect(
        await db.commitProactiveMessageIfCurrent(
          message: ChatMessage(
            id: 'blocked',
            role: 'assistant',
            content: '旧要求',
            createdAt: DateTime.now(),
          ),
          actedThoughtId: 'book',
          evaluationStartedAt: DateTime.now(),
        ),
        'conversation_thought_settled',
      );
      expect(await db.messageById('blocked'), isNull);
      await seed('duplicate', topic: 'book');
      final other = (await db.thoughtById('duplicate'))!;
      expect(
        await db.mergeThoughtRecords(primary: closed, duplicates: [other]),
        isFalse,
      );
      await (await db.database).delete(
        'thoughts',
        where: 'id=?',
        whereArgs: ['duplicate'],
      );
      await apply(newest, 'revised');
      await apply(early, 'resolved');
      await engine.applyResponseOutcome(
        thoughtId: 'book',
        outcome: 'resolved',
        resolution: 1,
        responseMessageId: early.user.id,
      );
      expect((await db.thoughtById('book'))!.canDriveIntent, isTrue);
    },
  );
}
