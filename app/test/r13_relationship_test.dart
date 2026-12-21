import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/turn_context_source.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/memory/local_semantic_index.dart';
import 'package:ai_companion_localfirst/core/memory/personality_learning_prompt_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/personality_learning.dart';
import 'package:ai_companion_localfirst/core/relationship/relationship_assimilator.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final at = DateTime.now().subtract(const Duration(minutes: 2));

  for (final newer in [15, 16, 40]) {
    test('R13 explicit correction reaches old preference behind $newer newer ones', () async {
      FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-only'});
      final db = await AppDatabase.simulation(databaseFactoryFfi, LocalSemanticIndex(enabled: false));
      addTearDown(() async {
        await db.close();
        FlutterSecureStorage.setMockInitialValues({});
      });
      await db.setSettingsAtomically({
        'auto_memory': '1', 'personality_learning_enabled': '1',
        'memory_fading_enabled': '0', 'memory_consolidation_enabled': '0',
        'daily_continuity_enabled': '0',
      });
      const subject = 'user.preference.communication.less_formal';
      const prop = '用户偏好更少客气、更自然直接的交流';
      const quote = '我不是说永远不要客气';
      String? target;
      for (var i = -2; i < newer; i++) {
        expect(await db.applyPersonalityLearningProposal(
          proposal: PersonalityLearningProposal(
            scope: PersonalityLearningScope.userPreference,
            subjectKey: i < 0 ? subject : 'user.preference.communication.topic_$i',
            proposition: i < 0 ? prop : '用户倾向第$i种表达',
            polarity: PersonalityLearningPolarity.support,
            evidenceKind: PersonalityLearningEvidenceKind.explicitPreference,
            evidenceText: i < 0 ? '你也不用跟我说话真的客气' : '第$i种表达',
            confidence: .99, targetCandidateId: i == -1 ? target : null),
          context: const PersonalityLearningContext.ordinary(),
          sourceMessageId: 'seed-$i', assistantMessageId: '',
          observedAt: at.subtract(Duration(minutes: 60 - i)),
        ), isTrue);
        if (i == -2) {
          target = (await db.personalityLearningCandidatesForExtraction(contextKey: 'ordinary')).single.id;
        }
      }
      Future<bool> selected() async => PersonalityLearningPromptPolicy.select(
        candidates: await db.establishedPersonalityLearningCandidates(),
        query: '我喜欢交流少些客气吗',
      ).candidates.any((c) => c.id == target);
      expect(await selected(), isTrue);
      final prompts = <String>[];
      Future<http.Response> handler(http.Request request) async {
        final body = utf8.decode(request.bodyBytes);
        prompts.add(body);
        final result = {'memories': [], 'learning_signals': [
          {'target_id': body.contains(target!) ? target : '', 'scope': 'user_preference',
            'subject_key': subject, 'proposition': prop, 'polarity': 'contradict',
            'evidence_kind': 'explicit_correction', 'evidence_quote': quote, 'confidence': .94},
        ]};
        return http.Response.bytes(utf8.encode(jsonEncode({
          'choices': [{'message': {'content': jsonEncode(result)}, 'finish_reason': 'stop'}],
        })), 200, headers: {'content-type': 'application/json; charset=utf-8'});
      }
      final client = DeepSeekClient(client: MockClient(handler),
          jsonClientFactory: () => MockClient(handler), streamClientFactory: () => MockClient(handler),
          runCostRecorder: (e) async {});
      addTearDown(client.close);
      await db.insertMessage(ChatMessage(id: 'u', role: 'user', content: '$quote，只是别用客服腔', createdAt: at));
      await db.insertMessage(ChatMessage(id: 'a', role: 'assistant', content: '听到了。',
          createdAt: at.add(const Duration(seconds: 1))));
      await MemoryExtractor(db: db, client: client, desireEngine: DesireEngine(db))
          .extractSimulationTurn((await db.messageById('u'))!, (await db.messageById('a'))!);
      expect(prompts.single, contains(target!));
      expect(RegExp(r'\| scope=user_preference \| subject_key=').allMatches(prompts.single), hasLength(16));
      final after = await db.personalityLearningCandidatesForExtraction(contextKey: 'ordinary', limit: 100);
      expect(after.singleWhere((c) => c.id == target).blockedByConflict, isTrue);
      expect(await selected(), isFalse);
    });
  }

  group('R13 relationship projections', () {
    const topic = 'user.agreement.movie';
    const old = '我们约好周六一起看电影';
    const revised = '我们把看电影的时间改到了周日';
    late AppDatabase db;
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      await db.setSettingsAtomically({'relationship_continuity_enabled': '1'});
    });
    tearDown(() => db.closeForTesting());
    Future<int> add(String summary, String id, {TurnContextSource? source, String kind = 'promise'}) async {
      await db.addRelationshipEvent(kind: kind, summary: summary, sourceMessageId: id, evidenceSource: source,
          metadata: const {'topic_key': topic}, intensity: .7);
      return RelationshipAssimilator(db: db).assimilatePending();
    }

    test('changed promise replaces old wording, repeated evidence still feeds, retry does not', () async {
      expect(await add(old, 'sat'), 1);
      expect(await add(old, 'sat2'), 1);
      expect((await db.thoughtsByTopic(topic)).single.fedCount, 2);
      expect(await add(revised, 'sun'), 1);
      expect(await add(revised, 'sun'), 0);
      final thought = (await db.thoughtsByTopic(topic)).single;
      expect(thought.fedCount, 1);
      expect(thought.text, contains('周日'));
      expect(thought.text, isNot(contains('周六')));
      expect((await db.currentThoughtsForPresentation()).single.id, thought.id);
      expect(await add('只在有空时出门', 'rule', kind: 'boundary'), 1);
      expect((await db.thoughtsByTopic(topic)).singleWhere((t) => t.id == thought.id).fedCount, 1);
    });

    test('one conversation and its relationship event do not feed the same plan twice', () async {
      await db.insertMessage(ChatMessage(id: 'u', role: 'user', content: revised, createdAt: at));
      await db.insertMessage(ChatMessage(id: 'a', role: 'assistant', content: '记下了。',
          createdAt: at.add(const Duration(seconds: 1))));
      final source = TurnContextSource((await db.messageById('u'))!, (await db.messageById('a'))!);
      expect(await db.applyPostTurnThoughtEvidenceAtomic(
          sourceMessageId: 'a', evidenceSource: source, evidenceKey: 'test-movie',
          drive: DriveKey.duty, text: revised, topicKey: topic, incomingStrength: .3), isTrue);
      expect(await add(revised, 'u', source: source), 1);
      final current = (await db.thoughtsByTopic(topic)).single;
      expect(current.source, 'conversation_turn:a');
      expect(current.fedCount, 1);
      expect(await db.pendingRelationshipEvents(), isEmpty);
    });

    test('current source wins over a late older turn and owns the new wording alone', () async {
      Future<TurnContextSource> source(String id, String content, int seconds) async {
        final user = ChatMessage(id: id, role: 'user', content: content,
            createdAt: at.add(Duration(seconds: seconds)));
        await db.insertMessage(user);
        return TurnContextSource((await db.messageById(id))!, null);
      }
      final first = await source('first', old, 1);
      final late = await source('late', '改到周五', 2);
      final last = await source('last', revised, 3);
      expect(await add(old, 'first', source: first), 1);
      expect(await add(revised, 'last', source: last), 1);
      await add('改到周五', 'late', source: late);
      final sql = await db.database;
      final current = (await db.thoughtsByTopic(topic)).single;
      expect(current.text, contains('周日'));
      expect(current.fedCount, 1);
      expect(await db.pendingRelationshipEvents(), isEmpty);
      final links = await sql.query('derived_source_links',
          where: "owner_kind='thought' AND owner_id=?", whereArgs: [current.id]);
      expect(links.single['source_id'], 'last');
      await sql.update('derived_source_links', {'valid': 0}, where: 'source_id=?', whereArgs: ['last']);
      expect(await db.currentThoughtsForPresentation(), isEmpty);
    });
  });
}
