import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/final_reply_route.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/ai/message_language_variant_service.dart';
import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/models/chat_segment.dart';
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_controller.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_repository.dart';
import 'package:ai_companion_localfirst/core/models/immersive_room.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/tts/tts_playback_queue.dart';
import 'package:ai_companion_localfirst/core/tts/tts_provider.dart';
import 'package:ai_companion_localfirst/core/tts/tts_queue_service.dart';
import 'package:ai_companion_localfirst/core/tts/tts_text_processor.dart';
import 'package:ai_companion_localfirst/core/tts/tts_voice_profile.dart';

class _ReplyClient extends DeepSeekClient {
  @override
  Stream<DeepSeekDelta> streamChat({
    required String apiKey, required DeepSeekModelProfile model,
    required ReasoningEffort effort, required List<Map<String, Object?>> messages,
    String endpoint = DeepSeekClient.defaultEndpoint, ChatApiProvider? requestProvider,
    String? modelName, bool thinking = true, int? maxTokens,
    List<Map<String, Object?>> tools = const [], String? toolChoice,
    GenerationCancellationToken? cancellationToken,
    Duration requestTimeout = const Duration(seconds: 120),
    String usageLane = 'unclassified', String usageExecutionId = '',
    bool useLatestUsageReport = false,
    FinalReplyRoute? finalReplyRoute, SecureConfig? thirdChannelSecure,
    GenerationCancellationToken? thirdCancellationToken,
    Future<bool> Function()? thirdChannelCurrent,
    Future<bool> Function()? sourceCurrent,
    FirstChannelRole firstChannelRole = FirstChannelRole.first,
    FirstChannelSession? firstChannelSession,
  }) async* {
    if (sourceCurrent != null) await requireCurrentSource(sourceCurrent);
    yield const DeepSeekDelta(content: '「一起出去走走吧。」');
    yield const DeepSeekDelta(done: true, finishReason: 'stop');
  }
}

class _Translation implements MessageLanguageVariantGateway {
  final started = Completer<void>();
  Completer<void>? gate;
  int calls = 0;
  bool fail = false;

  @override
  Future<List<ChatSegment>> translate({
    required DeepSeekModelProfile model, required String apiKey, required String endpoint,
    required List<ChatSegment> source, required ChatLanguage target,
  }) async {
    calls++;
    if (!started.isCompleted) started.complete();
    await gate?.future;
    if (fail) throw StateError('translation unavailable');
    return [for (final item in source)
      ChatSegment(kind: item.kind, text: 'Would you like to go for a walk?')];
  }
}

class _Voice implements TtsQueueService {
  final finish = Completer<void>();
  final release = Completer<void>();
  final generated = <ChatLanguage>[];
  final requests = <bool>[];

  @override
  Future<TtsVoiceMode> resolveVoice(TtsEmotionCue? emotion) async => TtsVoiceMode.daily;

  @override
  Future<String?> prepareText(String visibleText, {
    bool manual = false, ChatLanguage language = ChatLanguage.chinese,
  }) async => visibleText;

  @override
  Future<List<TtsPreparedUnit>> prepareUnits(String visibleText, {
    bool manual = false, ChatLanguage language = ChatLanguage.chinese,
  }) async {
    requests.add(manual);
    return [TtsPreparedUnit(
      text: visibleText.replaceAll(RegExp('[「」“”]'), ''),
      role: TtsSpeechRole.dialogue,
    )];
  }

  @override
  Future<TtsPreparedUnit?> prepareUnit(String visibleText, {
    required TtsSpeechRole role, bool manual = false,
    ChatLanguage language = ChatLanguage.chinese,
  }) async {
    requests.add(manual);
    return TtsPreparedUnit(text: visibleText, role: role);
  }

  @override
  Future<Uint8List?> generatePrepared(String spokenText, {
    TtsEmotionCue? emotion, ChatLanguage language = ChatLanguage.chinese,
    TtsVoiceMode voice = TtsVoiceMode.daily, int segmentIndex = -1,
  }) async {
    generated.add(language);
    return Uint8List.fromList([1, 2, 3]);
  }

  @override
  Future<void> beginPlayback() async {}
  @override
  Future<void> enqueuePlayback(Uint8List bytes, {double speedMultiplier = 1.0,
      int segmentIndex = -1}) async {}
  @override
  Future<void> finishPlayback() async {
    if (!finish.isCompleted) finish.complete();
    await release.future;
  }
  @override
  Future<void> stop() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const timeout = Duration(seconds: 12);
  late AppDatabase db;
  late ImmersiveRoomRepository repository;
  late ImmersiveRoom room;
  late ImmersiveRoomController controller;
  late _Voice voice;
  late _Translation translation;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'fixture-key'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    repository = ImmersiveRoomRepository(db);
    room = await repository.createRoom(title: '朗读测试', openingScene: '', inheritCurrentChat: false);
    await repository.setNsfwManualOverride(room.id, false);
    voice = _Voice();
    translation = _Translation();
    controller = ImmersiveRoomController(roomId: room.id, db: db,
        client: _ReplyClient(), languageVariantGateway: translation, playbackService: voice);
  });

  tearDown(() async {
    if (!voice.release.isCompleted) voice.release.complete();
    await controller.stopSpeech();
    controller.dispose();
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<void> open(String path, ChatLanguage language, {bool auto = true}) async {
    await db.setSetting('tts_enabled', '1');
    await db.setSetting('auto_tts', auto ? '1' : '0');
    await db.setSetting('tts_language', language.key);
    if (path != 'send') {
      final user = await repository.addMessage(roomId: room.id, role: 'user', content: '原始请求');
      if (path == 'latest') {
        final answer = await repository.addMessage(roomId: room.id, role: 'assistant', content: '旧回复。');
        final sql = await db.database;
        await sql.update('immersive_messages', {'created_at': 2}, where: 'id=?', whereArgs: [user.id]);
        await sql.update('immersive_messages', {'created_at': 3}, where: 'id=?', whereArgs: [answer.id]);
      } else {
        await db.setSetting('immersive_pending_reply_${Uri.encodeComponent(room.id)}', jsonEncode({
          'room_id': room.id, 'user_message_id': user.id, 'content': '「旧草稿。」',
          'reasoning': '', 'created_at': 5,
        }));
      }
    }
    await controller.initialize();
  }

  Future<void> commit(String path) => switch (path) {
    'send' => controller.send('一起散步吗？'),
    'redo' => controller.regenerateIncompleteReply(),
    'latest' => controller.regenerateLatestReply(controller.messages.last),
    _ => controller.confirmIncompleteReply(),
  };

  for (final path in ['send', 'latest', 'redo', 'keep']) {
    for (final language in [ChatLanguage.chinese, ChatLanguage.english]) {
      test('R21 $path $language owns one automatic read on the committed bubble', () async {
        await open(path, language);
        var streamed = false;
        controller.addListener(() {
          if (controller.ttsState.ownerId?.startsWith('stream:') == true) streamed = true;
        });
        await commit(path);
        expect(controller.error, isNull);
        expect(controller.incompleteReplyDraft, isNull);
        final reply = controller.messages.last;
        expect(reply.isAssistant, isTrue);
        expect(translation.calls, language == ChatLanguage.english ? 1 : 0);
        if (language == ChatLanguage.english) {
          expect(reply.contentFor(language), contains('walk'));
          expect((await repository.messagesForRoom(room.id)).last.contentFor(language), contains('walk'));
        }
        await voice.finish.future.timeout(timeout);
        expect(streamed, path != 'keep' && language == ChatLanguage.chinese);
        expect(voice.generated, [language]);
        expect(voice.requests, isNotEmpty);
        expect(voice.requests, everyElement(isFalse));
        expect(controller.ttsState.ownerId, reply.id);
        expect(controller.ttsPhaseForMessage(reply.id), TtsPlaybackPhase.playing);
        expect(controller.ttsPhaseForMessage(controller.messages.first.id), TtsPlaybackPhase.idle);
        await controller.stopSpeech();
        expect(controller.ttsPhaseForMessage(reply.id), TtsPlaybackPhase.idle);
      });
    }
    test('R21 $path still renders selected text without autoplay', () async {
      await open(path, ChatLanguage.english, auto: false);
      await commit(path);
      expect(controller.error, isNull);
      expect(controller.messages.last.contentFor(ChatLanguage.english), contains('walk'));
      expect(translation.calls, 1);
      expect(voice.generated, isEmpty);
    });
  }

  test('R21 confirming an already translated draft retains its selection without retranslation', () async {
    await open('keep', ChatLanguage.english, auto: false);
    void stopPreview() {
      if (controller.incompleteReplyDraft?.languageVariants[ChatLanguage.english] != null) {
        controller.removeListener(stopPreview);
        unawaited(controller.stopSpeech());
      }
    }
    controller.addListener(stopPreview);
    await controller.speakMessage(controller.incompleteReplyDraft!, language: ChatLanguage.english);
    await controller.confirmIncompleteReply();
    final reply = (await repository.messagesForRoom(room.id)).last;
    expect(reply.languageVariants[ChatLanguage.english]?.messageId, reply.id);
    expect(translation.calls, 1);
    expect(voice.generated, isEmpty);
  });

  test('R21 stop during a replacement translation cannot trigger delayed autoplay', () async {
    await open('latest', ChatLanguage.english);
    translation.gate = Completer<void>();
    final operation = commit('latest');
    await translation.started.future.timeout(timeout);
    await controller.stopSpeech();
    translation.gate!.complete();
    await operation;
    expect(controller.error, isNull);
    expect(controller.messages.last.contentFor(ChatLanguage.english), contains('walk'));
    expect(voice.generated, isEmpty);
    expect(controller.ttsState.phase, TtsPlaybackPhase.idle);
  });

  test('R21 translation failure keeps the new turn and reads the source only once', () async {
    await open('redo', ChatLanguage.english);
    translation.fail = true;
    await commit('redo');
    expect(controller.error, isNull);
    expect(controller.notice, contains('外语版本生成失败'));
    expect(controller.incompleteReplyDraft, isNull);
    expect(controller.messages.last.languageVariants, isEmpty);
    await voice.finish.future.timeout(timeout);
    expect(voice.generated, [ChatLanguage.chinese]);
  });
}
