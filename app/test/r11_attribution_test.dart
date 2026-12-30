import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/memory_extractor.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/conversation_source_store.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/memory/local_semantic_index.dart';
import 'package:ai_companion_localfirst/core/memory/memory_brain.dart';
import 'package:ai_companion_localfirst/core/memory/memory_revision.dart';
import 'package:ai_companion_localfirst/core/memory/memory_admission_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const claim = '我的书桌是橡木做的';
  const fact = '用户的书桌是橡木做的';
  const feedback = '你也不用跟我说话真的客气';
  final at = DateTime.now().subtract(const Duration(minutes: 2));
  late AppDatabase db;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'test-only'});
    db = await AppDatabase.simulation(databaseFactoryFfi, LocalSemanticIndex(enabled: false));
    await db.setSettingsAtomically({
      'auto_memory': '1', 'personality_learning_enabled': '1',
      'memory_fading_enabled': '0', 'memory_consolidation_enabled': '0',
      'daily_continuity_enabled': '0',
    });
  });
  tearDown(() async {
    await db.close();
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<void> extract(String typed, {
    String? image, bool sticker = false, String reply = '听到了。',
    String? quote = claim, bool roleplay = false, String? correct,
    String content = fact, String kind = 'user_profile',
    String subject = 'user.desk.material', String target = '', String learningQuote = feedback,
    String proposition = '用户偏好更少客气、更自然直接的交流', bool checkInference = false,
    bool checkSpeakers = false, bool? expectRevisionTarget,
  }) async {
    final images = <MessageAttachment>[
      if (image != null) MessageAttachment(id: 'pix', messageId: 'u', kind: 'image',
          originalPath: 'o', thumbnailPath: 't', mimeType: 'image/png', byteSize: 4,
          width: 2, height: 2, createdAt: at, source: sticker ? 'user_sticker:test' : 'gallery',
          visionStatus: 'completed', visionSummary: image),
    ];
    final user = ChatMessage(id: 'u', role: 'user', content: typed, createdAt: at, attachments: images);
    if (images.isEmpty) {
      await db.insertMessage(user);
    } else {
      await db.insertMessageWithAttachments(user, images);
    }
    await db.insertMessage(ChatMessage(id: 'a', role: 'assistant', content: reply,
        worldBookContextJson: roleplay ? '{"roleplay_session_id":"fiction"}' : '',
        createdAt: at.add(const Duration(seconds: 1))));
    final prompts = <String>[];
    Future<http.Response> handler(http.Request request) async {
      prompts.add(utf8.decode(request.bodyBytes));
      final response = {
        'memories': [
          {'kind': kind, 'content': content, 'subject_key': subject,
            if (target.isNotEmpty) 'preference_target': target,
            'importance': .9, 'confidence': .95, 'semantic': 'current_fact',
            'actor': 'user', 'owner': 'user', 'action': correct == null ? 'append' : 'correct',
            if (correct != null) ...{'target_id': correct, 'revision_kind': 'correction'},
            if (quote != null) 'user_evidence_quote': quote},
        ],
        'learning_signals': [
          {'scope': 'user_preference', 'subject_key': 'user.preference.communication.less_formal',
            'proposition': proposition, 'polarity': 'support',
            'evidence_kind': 'explicit_preference', 'evidence_quote': learningQuote, 'confidence': .94},
        ],
      };
      return http.Response.bytes(utf8.encode(jsonEncode({
        'choices': [{'message': {'content': jsonEncode(response)}, 'finish_reason': 'stop'}],
      })), 200, headers: {'content-type': 'application/json; charset=utf-8'});
    }
    final client = DeepSeekClient(client: MockClient(handler),
        jsonClientFactory: () => MockClient(handler), streamClientFactory: () => MockClient(handler),
        runCostRecorder: (e) async {});
    try {
      await MemoryExtractor(db: db, client: client, desireEngine: DesireEngine(db))
          .extractSimulationTurn((await db.messageById('u'))!, (await db.messageById('a'))!);
      expect(prompts, hasLength(roleplay ? 0 : 1));
      if (expectRevisionTarget != null) {
        expect(prompts.single.contains('id=$correct |'), expectRevisionTarget);
      }
      if (checkSpeakers) {
        expect(prompts.single, contains('辨认说话人'));
        expect(prompts.single, contains(typed));
      }
      if (image != null) expect(prompts.single, contains(image));
      if (checkInference) {
        expect(prompts.single, contains('用户可能喜欢香菜'));
        expect(prompts.single, contains('fact_state=unconfirmed'));
        expect(prompts.single, isNot(contains('inference,fact=stable')));
      }
      if (target.isNotEmpty) expect(prompts.single, contains('preference_target'));
    } finally {
      client.close();
    }
  }

  Future<void> check(bool supported, {bool learns = false}) async {
    final matches = (await db.listMemories()).where((m) => m.content == fact);
    expect(matches, hasLength(supported ? 1 : 0));
    if (supported) {
      expect(MemorySourceContext.decode(matches.single.sourceContextJson)['dependency'], 'user_basis');
    }
    final recalled = await db.relevantMemories('我的书桌是橡木做的吗', retrievalMode: 'explicitRecall',
        recordRecall: false, promptAdmission: true);
    expect(recalled.any((m) => m.content == fact), supported);
    final sql = await db.database;
    expect(await sql.query('personality_learning_evidence'), hasLength(learns ? 1 : 0));
  }

  for (final preference in ['喜欢节奏轻快的歌', '喜欢黑色幽默电影', '不喜欢主动降噪耳机',
      '喜欢你推荐的黑色幽默电影']) {
    test('R29.7.15 content preference reaches recall only: $preference', () async {
      final quote = '我$preference';
      await extract(quote, quote: quote, kind: 'preference', subject: 'preference.taste',
          target: 'content', content: '用户$preference', learningQuote: preference,
          proposition: '用户偏好轻快节奏的聊天');
      final memory = (await db.listMemories()).single;
      expect(memory.content, '用户$preference');
      expect(MemoryAdmissionPolicy.forPrompt(memory), isTrue);
      final brain = MemoryBrain(db);
      final context = await brain.buildContext(preference, retrievalMode: 'explicitRecall');
      expect(context.preferences.map((m) => m.id), contains(memory.id));
      final prompt = brain.formatForPrompt(context);
      expect(prompt, contains('相关的个人偏好'));
      expect(prompt, contains(memory.content));
      expect(prompt, isNot(contains('互动偏好/边界')));
      expect(await (await db.database).query('personality_learning_evidence'), isEmpty);
    });
  }

  const report = '群友说：“我喜欢抹茶。”';
  const coffee = '我本人喜欢咖啡';
  const mixed = '$report$coffee。';
  test('R29.7.17 one extraction sees both speakers, only the owner reaches recall', () async {
    await extract(mixed, quote: '$coffee。', kind: 'preference', target: 'content',
        subject: 'preference.drink', content: '用户喜欢咖啡',
        learningQuote: '我喜欢抹茶', checkSpeakers: true);
    expect((await db.messageById('u'))!.content, mixed);
    final memory = (await db.listMemories()).single;
    expect(MemorySourceContext.decode(memory.sourceContextJson)['dependency'], 'user_basis');
    final brain = MemoryBrain(db);
    final context = await brain.buildContext('喜欢咖啡', retrievalMode: 'explicitRecall');
    expect(context.preferences.single.id, memory.id);
    final prompt = brain.formatForPrompt(context);
    expect(prompt, contains('用户喜欢咖啡'));
    expect(prompt, isNot(contains('抹茶')));
    expect(await (await db.database).query('personality_learning_evidence'), isEmpty);
  });

  for (final quote in ['我喜欢抹茶', '喜欢抹茶', '']) {
    test('R29.7.17 no third-party, shortened negative or missing evidence: $quote', () async {
      await extract('${report}我本人不喜欢抹茶。', quote: quote, kind: 'preference', target: 'content',
          subject: 'preference.drink', content: '用户喜欢抹茶', learningQuote: quote);
      expect(await db.listMemories(), isEmpty);
      expect(await (await db.database).query('personality_learning_evidence'), isEmpty);
    });
  }

  test('R29.7.17 a quote cannot match only by joining separate owner clauses', () async {
    const joined = '我喜欢咖啡。我喜欢红茶';
    await extract('我喜欢咖啡。群友说：“$joined。”我喜欢红茶。',
        quote: joined, kind: 'preference', target: 'content', subject: 'preference.drink',
        content: '用户喜欢咖啡和红茶', learningQuote: joined);
    expect(await db.listMemories(), isEmpty);
    expect(await (await db.database).query('personality_learning_evidence'), isEmpty);
  });

  // The mock may propose an ID that the real model never received.
  // Sharing only 喜欢 cannot authorize overwriting an unrelated preference.
  for (final scenario in ['no target', 'third party', 'owner']) {
    test('R29.7.17 only the independent correction can revise a visible preference: $scenario', () async {
      final own = scenario != 'third party';
      final visible = scenario != 'no target';
      final correction = visible ? '我本人喜欢咖啡而非红茶' : coffee;
      await db.insertMemory(kind: 'preference', content: '用户喜欢红茶', subjectKey: 'preference.drink',
          importance: .9, confidence: .95, source: 'fixture', sourceObservedAt: at.subtract(const Duration(days: 1)));
      final old = (await db.listMemories()).single;
      await extract('${report}更正：$correction。', quote: own ? correction : '我喜欢抹茶', kind: 'preference',
          target: 'content', subject: 'preference.drink', content: own ? '用户喜欢咖啡' : '用户喜欢抹茶',
          correct: old.id, expectRevisionTarget: visible, checkSpeakers: true);
      final current = (await db.listMemories()).single;
      expect(current.content, own && visible ? '用户喜欢咖啡' : old.content);
      expect(own && visible ? current.revisionOf : current.id, old.id);
    });
  }

  for (final withdrawn in [false, true]) {
    test('R29.7.17 replay rechecks the owner and original source, withdrawn=$withdrawn', () async {
      final sql = await db.database;
      await db.insertMessage(ChatMessage(id: 'u', role: 'user', content: mixed, createdAt: at));
      await db.insertMessage(ChatMessage(id: 'a', role: 'assistant', content: '原来如此。',
          createdAt: at.add(const Duration(seconds: 1))));
      final sources = {
        'user': (await ConversationSourceStore.captureMaterial(sql, 'u'))!.source.toJson(),
        'assistant': (await ConversationSourceStore.captureMaterial(sql, 'a'))!.source.toJson(),
      };
      if (withdrawn) await sql.delete('messages', where: 'id = ?', whereArgs: ['u']);
      final client = DeepSeekClient(client: MockClient((_) async => throw StateError('unexpected call')));
      try {
        await MemoryExtractor(db: db, client: client, desireEngine: DesireEngine(db))
            .applyMemoryProposals([
          // A pre-target proposal still has to prove who spoke.
          {'kind': 'preference', 'content': '用户喜欢抹茶', 'user_evidence_quote': '我喜欢抹茶'},
          {'kind': 'preference', 'content': '用户喜欢咖啡', 'user_evidence_quote': coffee,
            'preference_target': 'content', 'actor': 'user', 'owner': 'user',
            'importance': .9, 'confidence': .95, 'subject_key': 'preference.drink'},
        ], 'a', userText: mixed, userMessageId: 'u', localSnapshots: {},
            localTimeSources: sources, requireTimeSources: true, knowledgeReferenceActive: false);
        final stored = await db.listMemories();
        expect(stored, hasLength(withdrawn ? 0 : 1));
        if (!withdrawn) expect(stored.single.content, '用户喜欢咖啡');
      } finally {
        client.close();
      }
    });
  }

  test('R29.7.15 existing inference is still unconfirmed at extraction', () async {
    await db.insertMemory(kind: 'preference', content: '用户可能喜欢香菜',
        semanticType: 'inference', factState: 'stable', subjectKey: 'preference.food',
        importance: .8, confidence: .65, source: 'fixture',
        sourceObservedAt: at.subtract(const Duration(days: 1)));
    await extract('我可能喜欢香菜', quote: null, checkInference: true);
  });

  test('R29.7.15 a separate request about speech remains an observation', () async {
    const quote = '我喜欢节奏轻快的歌';
    await extract('$quote。$feedback', quote: quote, kind: 'preference',
        target: 'content', content: '用户喜欢节奏轻快的歌', subject: 'preference.music');
    expect((await db.listMemories()).single.content, '用户喜欢节奏轻快的歌');
    expect(await (await db.database).query('personality_learning_evidence'), hasLength(1));
  });

  test('R29.7.15 an interaction observation cannot bypass the learning path', () async {
    await extract(feedback, quote: feedback, kind: 'preference', subject: 'preference.style',
        target: 'interaction', content: '用户偏好简洁自然');
    expect(await db.listMemories(), isEmpty);
    expect(await (await db.database).query('personality_learning_evidence'), hasLength(1));
  });

  test('R29.7.15 old content remains eligible for correction and expression stays separate', () async {
    await db.insertMemory(kind: 'preference', content: '用户喜欢节奏轻快的歌',
        subjectKey: 'preference.music', importance: .9, confidence: .95,
        source: 'fixture', sourceObservedAt: at.subtract(const Duration(days: 1)));
    final old = (await db.listMemories()).single;
    expect(MemoryAdmissionPolicy.forPrompt(old), isTrue);
    const quote = '我不喜欢节奏轻快的歌';
    await extract(quote, quote: quote, kind: 'preference', subject: 'preference.music',
        target: 'content', content: '用户不喜欢节奏轻快的歌', correct: old.id);
    final current = (await db.listMemories()).single;
    expect(current.content, '用户不喜欢节奏轻快的歌');
    expect(current.revisionOf, old.id);
    expect(MemoryAdmissionPolicy.forPrompt(current), isTrue);
  });

  for (final sticker in [false, true]) {
    test('R11 image is visible to extraction but not personal evidence, sticker=$sticker', () async {
      await extract('看看这张图', image: '画面文字：$claim。$feedback', sticker: sticker);
      await check(false);
    });
  }

  test('R11 external transcript in an image cannot suppress a real caption', () async {
    await extract('$claim。$feedback', image: '群友说：“我家只有松木桌”');
    await check(true, learns: true);
  });
  test('R11 typed confirmation remains independent even with the same words in OCR', () async {
    await extract('对，$claim', image: '画面文字：$claim。$feedback');
    await check(true);
  });
  for (final origin in ['朋友发来一句', '岛上的店主说', '群友说']) {
    test('R11 quoted speech is not a fact or preference of the user: $origin', () async {
      await extract('$origin：“$claim。$feedback”');
      await check(false);
    });
  }
  test('R11 matching words outside reported speech remain valid', () async {
    await extract('朋友说：“$claim。”我也一样，$claim。');
    await check(true);
  });
  test('R11 embedded quoted title does not disqualify a personal preference', () async {
    const title = '我喜欢「小城夏天」';
    const preference = '用户喜欢「小城夏天」';
    await extract(title, quote: title, content: preference, kind: 'preference');
    expect((await db.listMemories()).single.content, preference);
  });
  test('R11 a quotation in a caption cannot be promoted to a personal preference', () async {
    await extract('朋友说：“我喜欢奶茶”', quote: '我喜欢奶茶', content: '用户喜欢奶茶',
        kind: 'preference', image: '一杯奶茶');
    expect(await db.listMemories(), isEmpty);
  });
  test('R11 roleplay bypasses extraction entirely', () async {
    await extract('$claim。$feedback', roleplay: true);
    await check(false);
  });
  for (final reply in ['听到了。', '我猜你家的书桌是橡木做的。']) {
    test('R11 a missing quotation cannot rely on the assistant: $reply', () async {
      await extract('今天好累', reply: reply, quote: null);
      await check(false);
    });
  }
  test('R11 legacy literal owner statement still works without a supplied quote', () async {
    await extract(claim, quote: null);
    await check(true);
  });
  for (final typed in [true, false]) {
    test('R11 a correction still needs independent owner evidence, typed=$typed', () async {
      await db.insertMemory(kind: 'user_profile', content: '用户的书桌是松木做的',
          subjectKey: 'user.desk.material', semanticType: 'current_fact', importance: .9,
          confidence: .95, source: 'fixture', sourceObservedAt: at.subtract(const Duration(days: 1)));
      final original = (await db.listMemories()).single;
      await extract(typed ? claim : '看看这张图', image: '画面文字：$claim', correct: original.id);
      expect((await db.listMemories()).single.content, typed ? fact : original.content);
    });
  }
}
