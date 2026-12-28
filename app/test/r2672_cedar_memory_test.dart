import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/memory/cedar_memory_scope.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('a short game follow-up can be temporary without repeating the title', () {
    for (final text in [
      '这次看看能换什么', '可以，去街机厅瞅瞅有哪些奖品能兑换吧', '下次去查余额',
    ]) {
      expect(CedarMemoryScope.temporaryAdvice(text), isTrue, reason: text);
    }
    for (final text in [
      '以后每次玩街机厅都要先看看奖柜', '我更喜欢玩街机厅，今天也可以去玩',
      '规则记错了，筹码不能用来兑换，只有兑换额度可以换奖品',
      '今天我在街机厅抽到了一个音乐盒', '这次我们一起玩了街机厅的小游戏',
      '可以再去鱼缸岛看看鲸币够不够', '不用一直玩同一个游戏',
    ]) {
      expect(CedarMemoryScope.temporaryAdvice(text), isFalse, reason: text);
    }
    expect(CedarMemoryScope.hint('今晚21点去逛街吧', '好', gameShare: false), isEmpty);
    expect(CedarMemoryScope.hint('去看看吧', '好', gameShare: true), isNotEmpty);
  });

  test('a game tag alone cannot turn separate personal evidence into advice', () {
    const text = '这次可以去看看兑换。平时我更喜欢玩解谜游戏。';
    bool blocked(String quote, String content) => CedarMemoryScope.blocksPersonalClaim(
      userText: text, quote: quote, content: content, tags: ['游戏厅'],
    );
    expect(blocked('兑换', '用户每局都要求查兑换'), isTrue);
    expect(blocked('玩解谜游戏', '用户喜欢玩解谜游戏'), isFalse);
    expect(blocked('兑换', '用户住在城南'), isFalse);
    expect(CedarMemoryScope.blocksPersonalClaim(
      userText: '今天去街机厅查一下吧', quote: '查一下', content: '用户总要查余额', tags: [],
    ), isTrue);
    expect(CedarMemoryScope.blocksPersonalClaim(
      userText: '今天去银行查一下吧', quote: '查一下', content: '用户总要查余额', tags: [],
    ), isFalse);
    expect(CedarMemoryScope.blocksPersonalClaim(
      userText: '这次看看能换什么。', quote: '', content: '用户总关心街机厅奖柜', tags: [],
    ), isTrue);
  });

  test('one extraction keeps preferences and a real event, not temporary advice', () async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-only'});
    addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    await db.setSettingsAtomically({
      'auto_memory': '1',
      for (final key in ['daily_continuity_enabled', 'memory_fading_enabled',
        'memory_consolidation_enabled', 'relationship_continuity_enabled',
        'personality_learning_enabled', 'post_turn_queue_enabled']) key: '0',
    });
    const advice = '这次去街机厅看看可以兑换什么';
    const experience = '我们第一次在游戏厅一起通关了迷宫';
    final now = DateTime.now().subtract(const Duration(minutes: 1));
    final user = ChatMessage(
      id: 'u', role: 'user', createdAt: now,
      content: '$advice。我平时喜欢玩街机厅的解谜游戏。我喜欢喝拿铁。$experience。',
    );
    final assistant = ChatMessage(id: 'a', role: 'assistant',
        createdAt: now.add(const Duration(seconds: 1)), content: '等我去街机厅看看。');
    await db.insertMessage(user);
    await db.insertMessage(assistant);

    Map<String, Object> proposal(String content, String quote, String kind) => {
      'action': 'append', 'kind': kind, 'content': content,
      'semantic': kind == 'shared_experience' ? kind : 'current_fact',
      'importance': .85, 'confidence': .95, 'user_evidence_quote': quote,
    };
    final requests = <String>[];
    Future<http.Response> handler(http.Request request) async {
      requests.add(utf8.decode(request.bodyBytes));
      final response = jsonEncode({'memories': [
        proposal('用户总要查询街机厅奖柜', '可以兑换什么', 'preference'),
        proposal('用户每次玩街机厅必先兑奖', advice, 'user_profile'),
        proposal('用户喜欢玩街机厅的解谜游戏', '玩街机厅的解谜游戏', 'preference'),
        proposal('用户喜欢喝拿铁', '我喜欢喝拿铁', 'preference'),
        proposal(experience, experience, 'shared_experience'),
      ]});
      return http.Response.bytes(utf8.encode(jsonEncode({
        'choices': [{'message': {'content': response}, 'finish_reason': 'stop'}],
      })), 200, headers: {'content-type': 'application/json; charset=utf-8'});
    }
    final client = DeepSeekClient(client: MockClient(handler),
        jsonClientFactory: () => MockClient(handler),
        streamClientFactory: () => MockClient(handler), runCostRecorder: (e) async {});
    addTearDown(client.close);
    await MemoryExtractor(db: db, client: client, desireEngine: DesireEngine(db))
        .extractFromTurn(user: user, assistant: assistant);
    expect(requests, hasLength(1));
    expect(requests.single, contains('单次查奖'));
    expect((await db.listMemories()).map((m) => m.content),
        unorderedEquals(['用户喜欢玩街机厅的解谜游戏', '用户喜欢喝拿铁', experience]));
    expect((await db.messageById('u'))?.content, user.content);
  });
}
