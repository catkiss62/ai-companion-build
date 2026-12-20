import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/personality/playful_form_state.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/models/chat_segment.dart';
import 'package:ai_companion_localfirst/core/presentation/chat_visuals.dart';
import 'package:ai_companion_localfirst/widgets/chat_portrait_stage.dart';
import 'package:flutter_test/flutter_test.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

void main() {

  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  for (final voice in [false]) {
    test(
      'AUD7 installed preview ${voice ? 'native audio' : 'text'}',
      () async {
        const system = MethodChannel('ai_companion/system');
        const speech = MethodChannel('ai_companion/tts');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final directory = await Directory.systemTemp.createTemp(
          'small-form-presentation-',
        );
        final paths = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _Paths(directory.path);
        FlutterSecureStorage.setMockInitialValues({
          'deepseek_api_key': 'fixture',
        });
        messenger.setMockMethodCallHandler(
          system,
          (call) async =>
              call.method == 'runtimeProcessEpoch' ? 'fixture-process' : null,
        );
        final audioDraining = Completer<void>();
        final audioFinished = Completer<void>();
        final speechCalls = <String>[];
        messenger.setMockMethodCallHandler(speech, (call) async {
          speechCalls.add(call.method);
          switch (call.method) {
            case 'claimPlayback':
              return 1;
            case 'initialize':
            case 'prepareLanguage':
            case 'configureAutoAffinity':
            case 'status':
              return {'available': true, 'initialized': true};
            case 'generate':
              return Uint8List.fromList([1, 2, 3]);
            case 'beginAudioStream':
            case 'enqueueAudio':
              return true;
            case 'finishAudioStream':
              audioDraining.complete();
              await audioFinished.future;
              return true;
            default:
              return null;
          }
        });
        final db = await AppDatabase.createForTesting(databaseFactoryFfi);
        final client = DeepSeekClient(
          streamClientFactory: () => MockClient((_) async {
            final delta = jsonEncode({
              'choices': [
                {
                  'delta': {'content': '<emotion>生气</emotion>\n「我不喜欢你这样做。」'},
                  'finish_reason': 'stop',
                },
              ],
            });
            return http.Response.bytes(
              utf8.encode('data: $delta\n\ndata: [DONE]\n\n'),
              200,
              headers: {'content-type': 'text/event-stream; charset=utf-8'},
            );
          }),
        );
        final chat = ChatController(
          db: db,
          client: client,
          secureConfig: SecureConfig.forTesting(const FlutterSecureStorage()),
          externalRecoveryOrchestrator: true,
        );
        try {
          await db.setSettingsAtomically({
            PlayfulFormState.settingKey: const PlayfulFormState(
              qForm: true,
              heat: 6,
            ).encode(),
            'tts_enabled': voice ? '1' : '0',
            'auto_tts': voice ? '1' : '0',
            'tts_reading_scope': 'full_text',
            'emotion_sound_enabled': '0',
            'auto_memory': '0',
            'daily_continuity_enabled': '0',
          });
          final observed=<String>{};
          var sawDraft=false;
          chat.draftProgress.addListener((){if(chat.streamingContent.trim().isNotEmpty) sawDraft=true;});
          chat.addListener((){
            final msg=chat.latestDialogueMessage;
            if(msg==null||!msg.isAssistant)return;
            final draft=chat.streamingContent;
            final selected=draft.trim().isNotEmpty?ChatVisualResolver.resolve(draft):
                (msg.emotionKey.isNotEmpty?ChatVisualResolver.resolveEmotionKey(msg.emotionKey):ChatVisualResolver.resolve(msg.content));
            observed.add('draft=${draft.isNotEmpty}/final=${msg.emotionKey}/stage=${selected.key}');
          });
          expect(
            await chat.sendText('继续说吧').timeout(const Duration(seconds: 20)),
            isTrue,
          );
          final reply = chat.latestDialogueMessage!;
          print('AUD7 live=mood observed=$observed sawDraft=$sawDraft raw=${ChatVisualResolver.resolve(reply.content).key} explicit=${reply.emotionKey} sameBody=${reply.content.contains("我不喜欢")}');
          final state = await PlayfulFormStore(db).load();
          expect(chat.error, isNull);
          expect(state.qForm, isFalse);
          expect(reply.formContext.form, 'q');
          expect(reply.formContext.afterForm, 'normal');
          if (voice) {
            await audioDraining.future.timeout(
              const Duration(seconds: 5),
              onTimeout: () =>
                  fail('Native speech did not finish queuing: $speechCalls'),
            );
          }
          expect(
            chat.holdsSmallForm(state.manualRevision, presentingText: !voice),
            isTrue,
          );
          chat.smallFormTextPresented(reply.id);
          if (voice) {
            expect(
              chat.holdsSmallForm(state.manualRevision, presentingText: false),
              isTrue,
            );
            final released = Completer<void>();
            chat.addListener(() {
              if (!released.isCompleted &&
                  !chat.holdsSmallForm(
                    state.manualRevision,
                    presentingText: false,
                  )) {
                released.complete();
              }
            });
            audioFinished.complete();
            await released.future.timeout(const Duration(seconds: 5));
          }
          expect(
            chat.holdsSmallForm(state.manualRevision, presentingText: true),
            isFalse,
          );
        } finally {
          if (!audioFinished.isCompleted) audioFinished.complete();
          await chat.stopSpeech();
          chat.dispose();
          await db.setSetting('active_brain', '0');
          // Let the scheduled post-turn drain release its local database work.
          await Future<void>.delayed(const Duration(milliseconds: 200));
          client.close();
          await db.closeForTesting();
          messenger.setMockMethodCallHandler(system, null);
          messenger.setMockMethodCallHandler(speech, null);
          PathProviderPlatform.instance = paths;
          await directory.delete(recursive: true);
        }
      },
    );
  }

  test('persisted semantic segments reconstruct authoritative chat styling', () {
    const segments = <ChatSegment>[
      ChatSegment(kind: ChatSegmentKind.dialogue, text: '一觉睡醒了没？'),
      ChatSegment(kind: ChatSegmentKind.action, text: '尾巴尖轻轻晃了一下'),
      ChatSegment(kind: ChatSegmentKind.dialogue, text: '早啊。'),
    ];
    expect(
      ChatSegmentCodec.displayText(segments),
      '「一觉睡醒了没？」\n\n（尾巴尖轻轻晃了一下）\n\n「早啊。」',
    );
  });

  test('action and following dialogue stay in one visual chunk', () {
    final chunks = ChatVisualResolver.chunks(const [
      ChatSegment(kind: ChatSegmentKind.action, text: '轻轻把耳鳍压低'),
      ChatSegment(kind: ChatSegmentKind.dialogue, text: '才没有一直等你。'),
      ChatSegment(kind: ChatSegmentKind.dialogue, text: '你回来就好。'),
    ]);
    expect(chunks, hasLength(2));
    expect(chunks.first.segments, hasLength(2));
    expect(chunks.first.emotion.key, 'playful');
    expect(
      chunks.first.displayText,
      '（轻轻把耳鳍压低）\n\n「才没有一直等你。」',
    );
  });

  test('streaming transcript keeps action and dialogue in one rail segment', () {
    expect(
      assistantStreamingTranscriptBlocks(
        '耳鳍轻轻压低\n\n「才没有等你。」\n\n尾巴晃了晃\n\n「回来就好。」',
      ),
      [
        '耳鳍轻轻压低\n\n「才没有等你。」',
        '尾巴晃了晃\n\n「回来就好。」',
      ],
    );
  });

  test('quoted mixed reply keeps every unquoted line outside dialogue', () {
    final segments = ChatSegmentCodec.parseAssistantText(
      '轻轻把耳鳍压低\n「才没有一直等你。」\n\n第二点是普通说明。',
    );
    expect(segments, hasLength(3));
    expect(segments[0].kind, ChatSegmentKind.action);
    expect(segments[0].text, '轻轻把耳鳍压低');
    expect(segments[1].kind, ChatSegmentKind.dialogue);
    expect(segments[2].kind, ChatSegmentKind.action);
  });

  test('blank line between action and dialogue keeps action semantics', () {
    const source =
        '她把耳鳍往后压了压，尾尖停在半空。\n\n「你是不是故意的？」';
    final segments = ChatSegmentCodec.parseAssistantText(source);
    expect(segments, hasLength(2));
    expect(segments[0].kind, ChatSegmentKind.action);
    expect(segments[0].text, '她把耳鳍往后压了压，尾尖停在半空。');
    expect(segments[1].kind, ChatSegmentKind.dialogue);
    expect(
      ChatVisualResolver.chunks(segments).single.displayText,
      '（她把耳鳍往后压了压，尾尖停在半空。）\n\n「你是不是故意的？」',
    );
  });

  test('standalone action after earlier dialogue never gains fake quotes', () {
    const source = '''尾巴轻轻摆了一下，凑到你面前。

「那我可先说好，第一天就让我做这个，你有点得寸进尺。」

话是这么说，手却没缩回去。''';
    final segments = ChatSegmentCodec.parseAssistantText(source);
    expect(segments, hasLength(3));
    expect(
      segments.map((item) => item.kind),
      [
        ChatSegmentKind.action,
        ChatSegmentKind.dialogue,
        ChatSegmentKind.action,
      ],
    );
    expect(
      ChatVisualResolver.chunks(segments).last.displayText,
      '（话是这么说，手却没缩回去。）',
    );
  });

  test('all unquoted lines in a mixed reply use the explicit quote boundary', () {
    const source = '''视线落到你手上，呼吸停了一瞬。

「别闹。」

指尖沿着杯沿转了半圈。

「先把话说完。」''';
    final segments = ChatSegmentCodec.parseAssistantText(source);
    expect(
      segments.map((item) => item.kind),
      [
        ChatSegmentKind.action,
        ChatSegmentKind.dialogue,
        ChatSegmentKind.action,
        ChatSegmentKind.dialogue,
      ],
    );
    expect(
      ChatVisualResolver.chunks(segments)
          .expand((chunk) => chunk.segments)
          .where((item) => item.kind == ChatSegmentKind.action)
          .map((item) => item.text),
      ['视线落到你手上，呼吸停了一瞬。', '指尖沿着杯沿转了半圈。'],
    );
  });

  test('stored v03815 dialogue misclassification self-heals from source', () {
    const source =
        '她把耳鳍往后压了压，尾尖停在半空。\n\n「你是不是故意的？」';
    const stale =
        '[{"kind":"dialogue","text":"她把耳鳍往后压了压，尾尖停在半空。"},'
        '{"kind":"dialogue","text":"你是不是故意的？"}]';
    final segments = ChatSegmentCodec.decode(stale, fallbackText: source);
    expect(segments, hasLength(2));
    expect(segments[0].kind, ChatSegmentKind.action);
    expect(segments[1].kind, ChatSegmentKind.dialogue);
    expect(
      ChatVisualResolver.chunks(segments).single.displayText,
      '（她把耳鳍往后压了压，尾尖停在半空。）\n\n「你是不是故意的？」',
    );
  });

  test('stored standalone trailing action self-heals from mixed source', () {
    const source = '「知道了。」\n\n话音落下，尾巴才慢慢松开。';
    const stale =
        '[{"kind":"dialogue","text":"知道了。"},'
        '{"kind":"dialogue","text":"话音落下，尾巴才慢慢松开。"}]';
    final segments = ChatSegmentCodec.decode(stale, fallbackText: source);
    expect(segments, hasLength(2));
    expect(segments.first.kind, ChatSegmentKind.dialogue);
    expect(segments.last.kind, ChatSegmentKind.action);
    expect(
      ChatVisualResolver.chunks(segments).last.displayText,
      '（话音落下，尾巴才慢慢松开。）',
    );
  });

  test('ordinary multiline answer is not mistaken for multiple actions', () {
    final segments = ChatSegmentCodec.parseAssistantText('第一点是这样。\n第二点也成立。');
    expect(segments, hasLength(2));
    expect(segments.every((item) => item.kind == ChatSegmentKind.dialogue), isTrue);
  });

  test('blank-line ordinary prose without quoted dialogue stays dialogue', () {
    final segments = ChatSegmentCodec.parseAssistantText(
      '第一点是这样。\n\n第二点也成立。',
    );
    expect(segments, hasLength(2));
    expect(
      segments.every((item) => item.kind == ChatSegmentKind.dialogue),
      isTrue,
    );
  });

  test('all 19 expressions keep distinct pinned portraits', () {
    final expressions = ChatVisualResolver.values
        .where((item) => item.key != 'normal')
        .toList(growable: false);
    expect(expressions, hasLength(19));
    expect(expressions.map((item) => item.key).toSet(), hasLength(19));
    expect(expressions.map((item) => item.portraitAsset).toSet(), hasLength(19));
    expect(
      ChatVisualResolver.resolveEmotionKey('excited').portraitAsset,
      endsWith('/excited.webp'),
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('disgust').portraitAsset,
      endsWith('/disgust.webp'),
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('afraid').portraitAsset,
      endsWith('/afraid.webp'),
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('nervous').portraitAsset,
      endsWith('/tense.webp'),
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('embarrassed').portraitAsset,
      endsWith('/ashamed.webp'),
    );
  });

  test('large portrait set is the default and keeps 20 aligned asset keys', () {
    expect(chatPortraitSetFromKey(null), ChatPortraitSet.largeWhale);
    expect(chatPortraitSetFromKey('unknown'), ChatPortraitSet.largeWhale);
    expect(chatPortraitSetFromKey('small_whale'), ChatPortraitSet.smallWhale);
    final assets = ChatVisualResolver.values
        .map((item) => item.portraitAssetFor(ChatPortraitSet.largeWhale))
        .toSet();
    expect(assets, hasLength(20));
    expect(assets.every((asset) => asset.endsWith('.webp')), isTrue);
    expect(ChatPortraitSet.smallWhale.effectAnchor.left, .25);
    expect(ChatPortraitSet.smallWhale.effectAnchor.top, 0);
    expect(ChatPortraitSet.smallWhale.effectAnchor.size, .50);
    expect(ChatPortraitSet.largeWhale.effectAnchor.size, .50);
    final normal = ChatVisualResolver.resolveEmotionKey('normal');
    final calm = ChatVisualResolver.resolveEmotionKey('calm');
    expect(normal.key, 'normal');
    expect(normal.soundAsset, isNull);
    expect(normal.portraitAsset, endsWith('/normal.webp'));
    expect(calm.key, 'calm');
    expect(calm.portraitAsset, endsWith('/calm.webp'));
    expect(calm.portraitAsset, isNot(normal.portraitAsset));
  });

  test('enlarged emotion effect remains a width-derived square', () {
    final smallExtent = ChatPortraitStage.effectExtentFor(
      stageWidth: 360,
      anchor: ChatPortraitSet.smallWhale.effectAnchor,
    );
    final largeExtent = ChatPortraitStage.effectExtentFor(
      stageWidth: 360,
      anchor: ChatPortraitSet.largeWhale.effectAnchor,
    );

    expect(smallExtent, 180);
    expect(largeExtent, 180);
    expect(ChatPortraitSet.smallWhale.effectAnchor.left, .25);
    expect(ChatPortraitSet.smallWhale.effectAnchor.top, 0);
    expect(ChatPortraitSet.largeWhale.effectAnchor.left, .25);
    expect(ChatPortraitSet.largeWhale.effectAnchor.top, 0);
  });

  test('reference animation and effect mapping stays exact', () {
    expect(
      ChatVisualResolver.resolveEmotionKey('happy').animation,
      ChatPortraitAnimation.happyBounce,
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('excited').animation,
      ChatPortraitAnimation.happyBounce,
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('angry').animation,
      ChatPortraitAnimation.angryJump,
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('serious').animation,
      ChatPortraitAnimation.seriousThink,
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('affection').animation,
      ChatPortraitAnimation.heartBeat,
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('playful').animation,
      ChatPortraitAnimation.naughtyBounce,
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('embarrassed').animation,
      ChatPortraitAnimation.embarrassedShake,
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('surprised').animation,
      ChatPortraitAnimation.none,
    );
    expect(
      ChatVisualResolver.resolveEmotionKey('affection').effectAsset,
      endsWith('/heart.webp'),
    );
  });
}
