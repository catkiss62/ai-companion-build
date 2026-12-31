import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/history/conversation_history_reader.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:ai_companion_localfirst/core/memory/background_recall_store.dart';
import 'package:ai_companion_localfirst/core/memory/memory_brain.dart';
import 'package:ai_companion_localfirst/core/memory/memory_lifecycle_policy.dart';
import 'package:ai_companion_localfirst/core/memory/valley_memory_origin.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const question = '刚才钓到了什么？';
  const fish = '我钓到了一条鲫鱼，放进背包了。';
  const dinner = '我们一起讨论了晚饭的菜单。';
  late AppDatabase db;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-only'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSettingsAtomically({
      'auto_memory': '1',
      for (final key in ['daily_continuity_enabled', 'memory_fading_enabled',
        'memory_consolidation_enabled', 'relationship_continuity_enabled',
        'personality_learning_enabled', 'post_turn_queue_enabled']) key: '0',
    });
  });
  tearDown(() async {
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });

  Map<String, Object> proposal(String content, List<String> tags) => {
    'kind': 'shared_experience', 'semantic': 'shared_experience',
    'action': 'append', 'importance': .85, 'confidence': .95,
    'content': content, 'tags': tags,
  };

  Future<List<MemoryItem>> extract(String text, String answer,
      List<Map<String, Object>> proposals, {required bool verified, String species = ''}) async {
    final at = DateTime.now().subtract(const Duration(minutes: 1));
    final user = ChatMessage(id: 'u', role: 'user', content: text,
        createdAt: at.add(const Duration(seconds: 1)));
    final assistant = ChatMessage(id: 'a', role: 'assistant', content: answer,
        worldBookContextJson: WorldBookTurnContext(valleyCast: verified).encode(
            verifiedClause: ValleyMemoryOrigin.answerClause(answer, species)),
        createdAt: at.add(const Duration(seconds: 2)));
    await db.insertMessage(user);
    await db.insertMessage(assistant);
    final requests = <String>[];
    Future<http.Response> handler(http.Request request) async {
      requests.add(utf8.decode(request.bodyBytes));
      return http.Response.bytes(utf8.encode(jsonEncode({
        'choices': [{
          'message': {'content': jsonEncode({
            'memories': proposals, ValleyMemoryOrigin.checkpointKey: [1, 0],
          })},
          'finish_reason': 'stop',
        }],
      })), 200, headers: {'content-type': 'application/json; charset=utf-8'});
    }
    final client = DeepSeekClient(client: MockClient(handler),
        jsonClientFactory: () => MockClient(handler),
        streamClientFactory: () => MockClient(handler), runCostRecorder: (e) async {});
    try {
      await MemoryExtractor(db: db, client: client, desireEngine: DesireEngine(db))
          .extractFromTurn(user: user, assistant: assistant);
    } finally {
      client.close();
    }
    expect(requests, hasLength(1));
    expect(requests.single.contains('正文写明拉拉米山谷'),
        verified || text.contains('拉拉米山谷'));
    final memories = await db.listMemories(kind: 'shared_experience');
    expect(memories, hasLength(proposals.length));
    return memories;
  }

  for (final answer in ['「鲫鱼」跑掉了。', '鲫鱼。', '哎，鲫鱼又溜了！']) {
    test('R29.7.18 verified short answer retains just its own source $answer', () async {
      final items = await extract(question, '$answer$dinner',
          [proposal('那一竿遇到了鲫鱼。', ['游戏']), proposal(dinner, ['晚饭'])],
          verified: true, species: '鲫鱼');
      final game = items.singleWhere((m) => m.content.contains('鲫鱼'));
      final meal = items.singleWhere((m) => m.content == dinner);
      expect(ValleyMemoryOrigin.scoped(game), isTrue);
      expect(ValleyMemoryOrigin.scoped(meal), isFalse);
      expect(await db.recallExperienceSources([meal], requireStoredSeed: true), isEmpty);
      final record = (await db.messageById('a'))!;
      expect(record.worldBookContextJson, isNot(contains('鲫鱼')));
      expect(ValleyMemoryOrigin.original(record.content, record.worldBookContextJson), isTrue);
    });
  }

  test('R29.7.18 repeating a species in a meal does not inherit a game source', () {
    const text = '鲫鱼。今天晚饭买了鲫鱼。';
    final origin = ValleyMemoryOrigin.forTurn(question, text, verifiedCast: true,
        clause: ValleyMemoryOrigin.answerClause(text, '鲫鱼'));
    expect(origin.confirmed([
      proposal('今天晚饭买了鲫鱼。', ['晚饭']),
      proposal('鲫鱼。', ['游戏']),
      proposal('那一竿遇到了鲫鱼。', ['游戏']),
    ]), [1, 2]);
  });

  test('R29.7.18 a cast marker alone cannot turn any short answer into a game experience', () {
    const base = WorldBookTurnContext();
    const escaped = '「河豚」跑掉了。';
    final old = base.encode(verifiedValleyCast: true);
    expect(ValleyMemoryOrigin.original(escaped, old), isTrue);
    expect(ValleyMemoryOrigin.original(escaped, ''), isFalse);
    final clue = ValleyMemoryOrigin.answerClause('河豚。晚饭吃鱼。', '河豚');
    final marked = base.encode(verifiedValleyCast: true, verifiedClause: clue);
    expect(ValleyMemoryOrigin.original('河豚。', marked), isTrue);
    expect(ValleyMemoryOrigin.original('河豚。', base.encode(verifiedClause: clue)), isFalse);
    expect(ValleyMemoryOrigin.original('晚饭吃鱼。', marked), isFalse);
    expect(ValleyMemoryOrigin.original('鲤鱼。', marked), isFalse);
    expect(ValleyMemoryOrigin.answerClause('游戏厅的河豚。', '河豚'), isEmpty);
    expect(ValleyMemoryOrigin.original('河豚。', const WorldBookTurnContext(
        roleplaySessionId: 'rp').encode(verifiedValleyCast: true, verifiedClause: clue)), isFalse);
  });

  test('核对过的短答保留来源，混合话题和模型伪造标记不会污染其他记忆', () async {
    final items = await extract('$question$dinner', fish,
        [proposal(fish, ['山谷']), proposal(dinner, ['晚饭'])], verified: true);
    final item = items.singleWhere((m) => m.content.contains('鲫鱼'));
    expect(item.tags, containsAll(['游戏', '拉拉米山谷']));
    expect(item.content, contains('拉拉米山谷'));
    expect(jsonDecode(item.sourceContextJson)[ValleyMemoryOrigin.key], isTrue);
    final other = items.singleWhere((m) => m.content == dinner);
    expect(ValleyMemoryOrigin.scoped(other), isFalse);
    expect(MemoryLifecyclePolicy.eligibleForSpontaneousRecall(item), isFalse);
    expect(BackgroundRecallStore.eligible(item), isFalse);
    for (final query in ['还记得那条鲫鱼吗？', '游戏厅那条鲫鱼']) {
      final recalled = await db.relevantMemories(query, recordRecall: false);
      expect(recalled.any((m) => m.id == item.id), isFalse);
      expect((await db.memoryCandidatesForExtraction(query)).any((m) => m.id == item.id), isFalse);
    }
    final valley = await db.relevantMemories('拉拉米山谷 鲫鱼', recordRecall: false);
    expect(valley.any((m) => m.id == item.id), isTrue);
  });

  test('同轮晚饭记忆保留，只有山谷话题可以补出混合原话', () async {
    final items = await extract('$question$dinner', fish,
        [proposal(fish, ['山谷']), proposal(dinner, ['晚饭'])], verified: true);
    final meal = items.singleWhere((m) => m.content == dinner);
    final brain = MemoryBrain(db);
    final ordinary = await brain.buildContext(dinner);
    expect(ordinary.relevant.map((m) => m.id), contains(meal.id));
    expect(ordinary.experienceSources, isEmpty);
    expect(brain.formatForPrompt(ordinary), isNot(contains('鲫鱼')));

    // The same persisted pair is still eligible when the owner asks about it.
    final valley = await brain.buildContext('拉拉米山谷 $dinner');
    expect(valley.experienceSources.map((m) => m.id), orderedEquals(['u', 'a']));
    expect(brain.formatForPrompt(valley), contains('鲫鱼'));
  });

  test('用户原话写明山谷经历时一并隔离，不留下孤立回复', () async {
    final meal = (await extract('在拉拉米山谷里，$fish$dinner', dinner,
        [proposal(dinner, ['晚饭'])], verified: false)).single;
    expect(await db.recallExperienceSources([meal], requireStoredSeed: true), isEmpty);
    final source = await db.recallExperienceSources([meal],
        requireStoredSeed: true, valleyTopic: true);
    expect(source.map((m) => m.id), orderedEquals(['u', 'a']));
  });

  for (final (mixed, daily) in [
    ('「鲫鱼」跑掉了。$dinner', dinner),
    ('鲫鱼，$dinner', dinner),
    ('鲫鱼又溜了。$dinner', dinner),
    ('我钓到了一条鲫鱼，放进背包了。$dinner', dinner),
    ('我钓到了一条鲫鱼，放进背包了，$dinner', dinner),
    ('我钓到了鲫鱼，今天晚饭买了包子。', '今天晚饭买了包子。'),
    ('我钓到了鲫鱼。放进背包了。$dinner', dinner),
  ]) {
    test('R29.7.15 日期补取保留日常原话，游戏来源在引文外说明 $mixed', () async {
      final now = DateTime(2026, 12, 31, 12);
      final said = DateTime(2026, 12, 30, 18);
      await db.insertMessage(ChatMessage(id:'personal',role:'user',
          content:'我在现实里钓到了一条鲢鱼。',createdAt:said));
      await db.insertMessage(ChatMessage(id:'mixed',role:'assistant',
          content:mixed,createdAt:said.add(const Duration(seconds:1)),
          worldBookContextJson:const WorldBookTurnContext(valleyCast:true).encode(
              verifiedClause:ValleyMemoryOrigin.answerClause(mixed, '鲫鱼'))));
      final reader = ConversationHistoryReader(db);
      Future<String> day(String q) => reader.recallDay(said, query:q, anchor:now);
      const meal = '昨天聊过的晚饭是什么？';
      final current = ChatMessage(id:'owner',role:'user',content:meal,createdAt:now);
      final prompt = await PromptBuilder(db).buildChatPrompt(
          now:now, latestUserText:meal, recent:[current], desire:await db.loadDesire(),
          thoughts:const [], skipPublicWeb:true);
      for (final text in [await day(meal), prompt.messages.map((m) => m['content']).join('\n')]) {
        expect(text, contains(daily));
        expect(text, contains(ValleyMemoryOrigin.historyLabel));
        expect(text, isNot(contains('鲫鱼')));
        expect(text, isNot(contains('放进背包')));
      }
      final real = await day('昨天我说过现实里钓到了什么鱼？');
      expect(real, contains('鲢鱼'));
      expect(real, isNot(contains('鲫鱼')));
      const valley = '昨天说过拉拉米山谷钓鱼的事吗？';
      final game = await day(valley);
      expect(game, contains(mixed));
      expect(game, contains(ValleyMemoryOrigin.historyLabel));
      expect(game.indexOf(ValleyMemoryOrigin.historyLabel), lessThan(game.indexOf('鲫鱼')));
      final overview = await day('昨天聊了什么？');
      expect(overview, contains('鲢鱼'));
      expect(overview, isNot(contains('鲫鱼')));
      expect(overview, isNot(contains('放进背包')));
      expect((await db.messageById('mixed'))!.content, mixed);
      expect(await reader.recallDay(said, query:meal, anchor:now,
          excludedMessageIds:{'mixed'}), isNot(contains(daily)));
    });
  }

  test('普通钓鱼经历仍能补回原话', () async {
    await extract(question, fish, [proposal(fish, ['钓鱼'])], verified: false);
    final context = await MemoryBrain(db).buildContext(fish);
    expect(context.experienceSources.map((m) => m.id), orderedEquals(['u', 'a']));
  });

  test('模型标签不能替代来源，单独钓鱼不认作山谷', () async {
    final item = (await extract(question, fish,
        [proposal(fish, ['游戏', '拉拉米山谷'])], verified: false)).single;
    expect(ValleyMemoryOrigin.scoped(item), isFalse);
    expect(item.sourceContextJson, isNot(contains(ValleyMemoryOrigin.key)));
    expect(item.content, fish);
  });

  test('话题、来源、原文可见性分开核对', () {
    const empty = WorldBookTurnContext();
    expect(empty.encode(), isEmpty);
    final cast = empty.encode(verifiedValleyCast: true);
    expect(WorldBookTurnContext.decode(cast).valleyCast, isTrue);
    final rp = const WorldBookTurnContext(roleplaySessionId: 'rp').encode(verifiedValleyCast: true);
    expect(WorldBookTurnContext.decode(rp).valleyCast, isFalse);
    expect(ValleyMemoryOrigin.original(fish, cast), isTrue);
    expect(ValleyMemoryOrigin.original(dinner, cast), isFalse);
    expect(ValleyMemoryOrigin.original(fish, ''), isFalse);
    expect(ValleyMemoryOrigin.original('在拉拉米山谷里，$fish', ''), isTrue);
    expect(ValleyMemoryOrigin.experience('上次聊过拉拉米山谷'), isFalse);
    expect(ValleyMemoryOrigin.experience('用户接入拉拉米山谷，是小镇经营游戏。'), isFalse);
    expect(ValleyMemoryOrigin.topic('山谷里有一条小河'), isFalse);
    expect(ValleyMemoryOrigin.topic('山谷存档'), isTrue);
    expect(ValleyMemoryOrigin.admits('那条鱼呢', '拉拉米山谷', 'userTurn'), isTrue);
    for (final query in ['游戏厅那条鱼', '鱼缸岛那条鱼', '不聊拉拉米山谷', '去山谷散步']) {
      expect(ValleyMemoryOrigin.admits(query, '拉拉米山谷', 'userTurn'), isFalse);
    }
    expect(ValleyMemoryOrigin.admits('拉拉米山谷', '', 'proactive'), isFalse);
    final tags = ValleyMemoryOrigin.tags(List.generate(15, (i) => 'tag$i'));
    expect(tags, hasLength(12));
    expect(tags.take(2), orderedEquals(['拉拉米山谷', '游戏']));
    final match = ValleyMemoryOrigin.forTurn('拉拉米山谷钓到鲫鱼了吗？', '没查到。', verifiedCast: false);
    expect(match.confirmed([proposal(fish, [])]), isEmpty);
    final mixed = ValleyMemoryOrigin.forTurn('拉拉米山谷有什么收获？', fish, verifiedCast: true);
    expect(mixed.confirmed([proposal('游戏厅里，$fish', []), proposal(fish, []),
        proposal('鱼缸岛上，$fish', [])]), [1]);
  });
}
