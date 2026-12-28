import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const share = '我在鱼缸岛认识的朋友青檀送了我贝壳。';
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
      List<Map<String, Object>> proposals, {String? proactive, bool expectHint = false}) async {
    final at = DateTime.now().subtract(const Duration(minutes: 1));
    final user = ChatMessage(id: 'u', role: 'user', content: text,
        createdAt: at.add(const Duration(seconds: 1)));
    final assistant = ChatMessage(id: 'a', role: 'assistant', content: answer,
        createdAt: at.add(const Duration(seconds: 2)));
    if (proactive != null) {
      await db.insertMessage(ChatMessage(id: 'share', role: 'assistant',
          content: proactive, isProactive: true, createdAt: at));
    }
    await db.insertMessage(user);
    await db.insertMessage(assistant);
    if (proactive != null) {
      await db.createProactiveFeedback(proactiveMessageId: 'share', sentAt: at);
      final feedback = (await db.latestPendingProactiveFeedback())!;
      await db.resolveProactiveFeedback(id: feedback.id, userResponseMessageId: user.id,
          latencySeconds: 1, responseBucket: 'quick', userTextLength: text.length,
          responseQuality: .8);
    }
    final requests = <String>[];
    Future<http.Response> handler(http.Request request) async {
      requests.add(utf8.decode(request.bodyBytes));
      return http.Response.bytes(utf8.encode(jsonEncode({
        'choices': [{
          'message': {'content': jsonEncode({'memories': proposals})},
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
    if (proactive != null) expect(requests.single, contains(proactive));
    expect(requests.single.contains('正文保留鱼缸岛出处'), expectHint);
    final memories = await db.listMemories(kind: 'shared_experience');
    expect(memories, hasLength(proposals.length));
    return memories;
  }

  test('R26.6 an island friend and a home aquarium keep separate tags in one pass', () async {
    const tank = '用户给家里的鱼缸换了滤棉。';
    final rows = await extract('你在鱼缸岛认识的朋友青檀送你贝壳啦？我给家里的鱼缸换了滤棉。', share, [
      {...proposal(share, ['鱼缸', '贝壳', '鱼缸日记']), 'recall_aliases': ['鱼缸', '鱼缸岛']},
      proposal(tank, ['鱼缸', '滤棉']),
    ], expectHint: true);
    final friend = rows.singleWhere((r) => r.content == share);
    expect(friend.tags, unorderedEquals(['鱼缸岛', '贝壳', '鱼缸日记']));
    expect(rows.singleWhere((r) => r.content == tank).tags, unorderedEquals(['鱼缸', '滤棉']));
  });

  test('R26.6 a response to the same proactive gift retains the island origin', () async {
    final row = (await extract('青檀送你的贝壳真漂亮', '我要把这枚贝壳收好。', [
      proposal('朋友青檀送了我贝壳。', ['鱼缸', '贝壳']),
    ], proactive: share, expectHint: true)).single;
    expect(row.content, contains('鱼缸岛'));
    expect(row.content, contains('青檀送了我贝壳'));
    expect(row.tags, unorderedEquals(['鱼缸岛', '贝壳']));
    expect(row.source, startsWith('conversation_turn:a@'));
  });

  test('R26.6 switching to a group member with the same name does not transfer origin', () async {
    const fact = '群友青檀发了一张画。';
    final row = (await extract('说点别的，群友青檀发了一张画。', '我也想看看那张画。', [
      proposal(fact, ['群友', '画画']),
    ], proactive: share)).single;
    expect(row.content, fact);
    expect(row.tags, unorderedEquals(['群友', '画画']));
  });

  test('R26.6 a single-character name and a real tank supply no island evidence', () async {
    const fact = '檀帮用户挑了鱼缸里的水草。';
    final row = (await extract('檀帮我挑了鱼缸里的水草。', '种水草挺有意思的。', [
      proposal(fact, ['鱼缸', '水草']),
    ])).single;
    expect(row.content, fact);
    expect(row.tags, unorderedEquals(['鱼缸', '水草']));
  });
}
