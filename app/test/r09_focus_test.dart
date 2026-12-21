import 'package:ai_companion_localfirst/core/ai/dialogue_expression_plan.dart';
import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/dialogue_expression_telemetry.dart';
import 'package:ai_companion_localfirst/core/memory/local_semantic_index.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/reference/reference_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('08-3 non-requests do not force a task or a riddle', () {
    DialogueExpressionPlan focus(String text) =>
        DialogueExpressionPlan.select(latestUserText: text);
    for (final text in [
      '我为什么会这么喜欢你',
      '先不猜谜语了，来聊聊今天的事吧',
      '他原话是“给我出个谜语”，我笑了',
      '他说「排查数据库报错」，我只想聊聊天',
    ]) {
      expect(focus(text).mode, DialogueResponseMode.casual, reason: text);
    }
    expect(focus('我们来玩猜谜吧').mode, DialogueResponseMode.challenge);
    expect(focus('他说「先不玩了」，给我出个谜语').mode, DialogueResponseMode.challenge);
    expect(focus('帮我排查数据库报错').mode, DialogueResponseMode.task);
    expect(focus('他说“我胸痛而且呼吸困难”，该怎么办？').mode,
        DialogueResponseMode.sensitive);
  });

  test('08-3 image observations reach the model but not the response hint', () async {
    final db = await AppDatabase.simulation(
        databaseFactoryFfi, LocalSemanticIndex(enabled: false));
    addTearDown(db.closeForTesting);
    final now = DateTime.now();
    final user = ChatMessage(
      id: 'user', role: 'user', createdAt: now, content: '看看这只猫可爱吗',
      attachments: [MessageAttachment(
        id: 'image', messageId: 'user', kind: 'image', createdAt: now,
        originalPath: '', thumbnailPath: '', mimeType: 'image/png', source: 'gallery',
        width: 8, height: 8, byteSize: 100, visionStatus: 'completed',
        visionSummary: '猫猫，右下角有设置按钮',
      )],
    );
    final built = await PromptBuilder(db).buildChatPrompt(
      latestUserText: user.promptContent, responseUserText: user.content,
      recent: [user], thoughts: const [], desire: await db.loadDesire(),
      now: now, freshTopicSourceOnly: true, skipPublicWeb: true,
    );
    expect((await DialogueExpressionTelemetry.snapshot(db))['lastMode'], 'casual');
    final current = built.messages.lastWhere((m) => m['role'] == 'user');
    expect(current['content'], contains('右下角有设置按钮'));
    expect(current['content'], contains(user.content));
  });

  group('08-4 world-book behavior activation', () {
    late AppDatabase db;
    setUp(() async {
      db = await AppDatabase.createForTesting(databaseFactoryFfi);
      await (await db.database).delete('reference_documents');
    });
    tearDown(() => db.closeForTesting());
    Future<Set<String>> selected(String query) async {
      final bundle = await ReferenceLibrary(db).behaviorForPrompt(
        query: query, turnKey: 'isolated', scope: 'chat',
      );
      return bundle.documents.map((d) => d.id).toSet();
    }
    Future<String> add(List<String> aliases, {String name = '共同名称',
        String mode = 'keyword', String scope = 'all', int probability = 100,
        bool manual = false}) => db.upsertReferenceDocument(
      name: name, kind: 'behavior', entryType: 'behavior', aliases: aliases,
      rawContent: '正文私有标记', scope: scope, activationMode: mode,
      activationProbability: probability, manualActive: manual,
    );

    test('explicit aliases persist as whole terms independent of display name', () async {
      final dessert = await add(['生日蛋糕', '糕点']);
      final pet = await add(['猫']);
      final api = await add(['API']);
      expect(await selected('今天买了蛋糕'), isEmpty);
      expect(await selected('共同名称 正文私有标记'), isEmpty);
      expect(await selected('今天买了生日蛋糕'), {dessert});
      expect(await selected('今天遇到猫，买了糕点'), {pet, dessert});
      expect(await selected('猫'), {pet});
      expect(await selected('看一下api文档'), {api});
      expect(await selected('rapid'), isEmpty);
    });

    test('title fallback, scope, probability and manual activation remain separate', () async {
      final legacy = await add([], name: '彗星话题');
      final always = await add(['无关'], mode: 'always');
      final on = await add(['无关'], mode: 'manual', manual: true);
      await add(['猫'], mode: 'manual');
      await add(['猫'], scope: 'immersive');
      await add(['猫'], probability: 0);
      expect(await selected('彗星和猫'), {legacy, always, on});
      await db.setSetting('reference_library_enabled', '0');
      expect(await selected('彗星和猫'), isEmpty);
    });
  });
}
