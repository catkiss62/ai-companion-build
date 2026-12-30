import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/caicai_chat_motion.dart';
import 'package:ai_companion_localfirst/core/ai/caicai_motion_planner.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_chat_motion.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_motion_planner.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/ai/live2d_chat_motion.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/personality/playful_form_state.dart';
import 'package:ai_companion_localfirst/widgets/caicai_live2d_stage.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
  });
  tearDown(() => db.closeForTesting());

  Future<ChatMessage> pair(String id, DateTime at, String text) async {
    final pending = await db.createGenerationTurn(
      user: ChatMessage(id: 'u$id', role: 'user', content: text, createdAt: at),
      assistantMessageId: id, model: 'deepseek-flash', reasoningEffort: 'high');
    final job = (await db.claimGenerationJob(pending.id))!;
    final reply = ChatMessage(id: id, role: 'assistant', content: '「好呀$id」',
        createdAt: at.add(const Duration(seconds: 1)));
    expect(await db.completeGenerationJobIfCurrent(jobId: job.id,
        runToken: job.runToken, assistant: reply), isTrue);
    return reply;
  }

  const marker = '旧私话-SCOPE714';
  for (final profile in ['caicai', 'deepseek-avatar']) {
    test('$profile only sends the current pair, even across a reset during stage loading', () async {
      final previousProfile = CaicaiLive2DService.activeProfile;
      CaicaiLive2DService.activeProfile = profile;
      addTearDown(() { CaicaiLive2DService.activeProfile = previousProfile; });
      final requests = <Map>[];
      Future<void> Function()? duringKeyRead;
      final gateway = JevDecisionGateway(enabledReader: () async => true,
        keyReader: () async {
          await duringKeyRead?.call();
          return 'fixture';
        },
        clientFactory: () => MockClient((request) async {
          requests.add(jsonDecode(request.body) as Map);
          return http.Response('{}', 503);
        }));
      var enabled = true;
      var resetDuringLoad = false;
      var loads = 0;
      Future<String?> setting(String key) async =>
          key.endsWith('_jev_motion') && enabled ? '1' : '0';
      Future<Object?> command(String method, Object? args) async {
        if (method == 'claimDeepseekMotion' || method == 'claimMotion') return {'owner': 1};
        if (method == 'parameters') {
          loads++;
          if (resetDuringLoad) await db.beginFreshConversationContext();
          return '{"ParamAngleX3":{"min":-30,"max":30},"AngleX":{"min":-30,"max":30}}';
        }
        return true;
      }
      final motion = Live2dChatMotion(
        caicai: CaicaiChatMotion(command: command, setting: setting,
            planner: CaicaiMotionPlanner(gateway: gateway)),
        deepseek: DeepseekChatMotion(command: command, setting: setting,
            planner: DeepseekMotionPlanner(gateway: gateway)));
      addTearDown(motion.stop);
      Future<void> show(ChatMessage reply) =>
          motion.present(db: db, message: reply, emotion: 'normal');
      final before = DateTime.now().subtract(const Duration(minutes: 5));
      final old = await pair('old', before, marker);
      await show(old);
      expect(requests.single['state']['user'], marker);
      requests.clear();
      final unpaired = ChatMessage(id: 'unpaired', role: 'assistant',
          content: '「没配对」', createdAt: before.add(const Duration(seconds: 2)));
      await db.insertMessage(unpaired);
      await show(unpaired);
      expect(requests.single['state']['user'], '');
      final proactive = ChatMessage(id: 'active', role: 'assistant', isProactive: true,
          content: '「看，云！」', createdAt: before.add(const Duration(seconds: 3)));
      await db.insertMessage(proactive);
      await show(proactive);
      expect(requests.last['state']['user'], '');
      expect(requests.last['state']['reply'], proactive.content);
      expect(requests, hasLength(2));

      resetDuringLoad = true;
      await show(old);
      resetDuringLoad = false;
      final reset = (await db.conversationContextResetAt())!;
      expect(requests, hasLength(2));
      expect(await db.recentMessagesForPrompt(), isEmpty);
      expect((await db.recentMessages()).any((m) => m.content == marker), isTrue);
      final fresh = ChatMessage(id: 'fresh', role: 'assistant', isProactive: true,
          content: '「新的云！」', createdAt: reset.add(const Duration(seconds: 1)));
      await db.insertMessage(fresh);
      await show(fresh);
      expect(requests, hasLength(3));
      expect(requests.last['state']['user'], '');
      expect(requests.last['state']['reply'], fresh.content);
      final current = await pair('current', reset.add(const Duration(seconds: 2)), '这轮向左看');
      await show(current);
      expect(requests, hasLength(4));
      expect(requests.last['state']['user'], '这轮向左看');
      expect(jsonEncode(requests), isNot(contains(marker)));
      var checked = false;
      duringKeyRead = () async {
        checked = true;
        await db.setSetting('conversation_context_reset_at',
            (current.createdAt.millisecondsSinceEpoch + 1).toString());
      };
      await show(fresh);
      expect(checked, isTrue);
      expect(requests, hasLength(4));
      enabled = false;
      final beforeDisabled = loads;
      await show(current);
      expect(loads, beforeDisabled);
      expect(requests, hasLength(4));
    });
  }

  Future<PromptBuildResult> proactivePrompt(DateTime at, {bool fresh = false}) async =>
      PromptBuilder(db).buildChatPrompt(now: at, latestUserText: '',
        recent: fresh ? const <ChatMessage>[] : await db.recentMessagesForPrompt(),
        desire: await db.loadDesire(), thoughts: const [], skipPublicWeb: true,
        mode: PromptGenerationMode.proactive, freshTopicSourceOnly: fresh);

  test('fresh proactive body has no raw pre-reset marker or current user message', () async {
    await pair('old', DateTime.now().subtract(const Duration(minutes: 5)), marker);
    expect((await db.beginFreshConversationContext()).applied, isTrue);
    final prompt = await proactivePrompt(DateTime.now(), fresh: true);
    final requests = <Map>[];
    final client = DeepSeekClient(streamClientFactory: () => MockClient((request) async {
      requests.add(jsonDecode(request.body) as Map);
      return http.Response('data: {"choices":[{"delta":{"content":"WAIT"},"finish_reason":"stop"}]}\n\n'
          'data: [DONE]\n\n', 200, headers: {'content-type': 'text/event-stream'});
    }));
    addTearDown(client.close);
    await client.streamChat(apiKey: 'fixture', model: DeepSeekModelProfile.flash,
      effort: ReasoningEffort.high, messages: prompt.messages, usageLane: 'proactive').drain<void>();
    final messages = requests.single['messages'] as List;
    expect(messages, isNotEmpty);
    expect(messages.any((m) => m['role'] == 'user'), isFalse);
    expect(jsonEncode(requests), isNot(contains(marker)));
  });

  for (final kindle in [true, false]) {
    test('manual click $kindle is recent only, without consuming it on a prompt or changing form', () async {
      final at = DateTime(2026, 1, 2, 11);
      final form = const PlayfulFormState(locked: true).interact(kindle: kindle, now: at);
      await db.setSetting(PlayfulFormState.settingKey, form.encode());
      final click = kindle ? '刚刚用户点击了界面的“轻弹额头”' : '刚刚用户点击了界面的“温柔安抚”';
      DateTime minute(int n) => at.add(Duration(minutes: n));
      Future<String> prompt(int n, {bool fresh = false}) async {
        final built = await proactivePrompt(minute(n), fresh: fresh);
        final section = built.messages.map((m) => m['content'].toString())
            .firstWhere((s) => s.startsWith('【当前形态】'));
        expect(section, contains(kindle ? '当前是小豆丁形态' : '当前是本体'));
        expect(section, contains('用户锁定了当前形态'));
        return section;
      }
      expect(form.promptForTurn(''), isNot(contains(click)));
      expect(form.promptForTurn('', now: minute(-1), allowProactiveEvent: true),
          isNot(contains(click)));
      expect(form.advance(PlayfulInteraction.serious, 'u', minute(9)).promptForTurn('u'),
          isNot(contains(click)));
      final pending = form.advance(PlayfulInteraction.light, 'u', minute(9));
      expect(pending.promptForTurn('u', now: minute(10)), contains(click));
      expect(pending.advance(PlayfulInteraction.light, 'u', minute(11))
          .promptForTurn('u', now: minute(11)), isNot(contains(click)));
      expect(form.advance(PlayfulInteraction.light, 'u', minute(11)).promptForTurn('u'),
          isNot(contains(click)));
      expect(await prompt(9), contains(click));
      expect(await prompt(10), contains(click));
      expect(await prompt(11), isNot(contains(click)));
      expect(await prompt(9, fresh: true), isNot(contains(click)));
      expect(await prompt(60, fresh: true), isNot(contains(click)));
      await db.insertMessage(ChatMessage(id: 'delivered', role: 'assistant',
          content: '「嗨」', createdAt: minute(9), isProactive: true));
      expect(await prompt(10), isNot(contains(click)));
      expect(await db.getSetting(PlayfulFormState.settingKey), form.encode());
    });
  }
}
