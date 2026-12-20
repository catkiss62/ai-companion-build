import 'package:ai_companion_localfirst/core/ai/message_language_variant_service.dart';
import 'package:ai_companion_localfirst/core/models/chat_segment.dart';
import 'package:ai_companion_localfirst/core/tts/tts_structured_stream_parser.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/core/tts/tts_playback_queue.dart';
import 'package:ai_companion_localfirst/core/tts/tts_provider.dart';
import 'package:ai_companion_localfirst/core/tts/tts_queue_service.dart';
import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/tts/genie_fixed_text_segmenter.dart';
import 'package:ai_companion_localfirst/core/tts/tts_voice_profile.dart';
import 'package:ai_companion_localfirst/core/tts/tts_text_processor.dart';
import 'package:ai_companion_localfirst/core/tts/spoken_text_index.dart';

class _PresentedQueueService extends _FakeQueueService implements TtsPresentationQueueService {
  final metadata = <Map<String, Object>>[];
  @override
  Future<void> enqueuePresented(Uint8List wavBytes, {required double speedMultiplier,
    required int textStart, required int textLength, required String fingerprint,
    required String language}) async {
    metadata.add({'start': textStart, 'length': textLength, 'fingerprint': fingerprint, 'language': language});
    await enqueuePlayback(wavBytes, speedMultiplier: speedMultiplier);
  }
}

class _FakeQueueService implements TtsQueueService {
  final prepared = <String>[];
  final generated = <String>[];
  final generatedLanguages = <ChatLanguage>[];
  final generatedVoices = <TtsVoiceMode>[];
  final played = <String>[];
  final playbackSpeedMultipliers = <double>[];
  int playbackBeginCount = 0;
  int playbackFinishCount = 0;
  int stopCount = 0;
  Completer<void>? firstPlaybackGate;
  Completer<void>? firstGenerationGate;
  bool failFirstGeneration = false;
  TtsVoiceMode resolvedVoice = TtsVoiceMode.daily;
  Completer<TtsVoiceMode>? voiceResolutionGate;
  String Function(String text)? prepareTransform;
  List<TtsPreparedUnit>? preparedUnitsOverride;

  @override
  Future<TtsVoiceMode> resolveVoice(TtsEmotionCue? emotion) async {
    final gate = voiceResolutionGate;
    if (gate != null) return gate.future;
    return resolvedVoice;
  }

  @override
  Future<String?> prepareText(
    String visibleText, {
    bool manual = false,
    ChatLanguage language = ChatLanguage.chinese,
  }) async {
    prepared.add(visibleText);
    return prepareTransform?.call(visibleText) ?? visibleText;
  }

  @override
  Future<List<TtsPreparedUnit>> prepareUnits(
    String visibleText, {
    bool manual = false,
    ChatLanguage language = ChatLanguage.chinese,
  }) async {
    prepared.add(visibleText);
    return preparedUnitsOverride ??
        <TtsPreparedUnit>[
          TtsPreparedUnit(
            text: prepareTransform?.call(visibleText) ?? visibleText,
            role: TtsSpeechRole.dialogue,
          ),
        ];
  }

  @override
  Future<TtsPreparedUnit?> prepareUnit(
    String visibleText, {
    required TtsSpeechRole role,
    bool manual = false,
    ChatLanguage language = ChatLanguage.chinese,
  }) async {
    prepared.add(visibleText);
    return TtsPreparedUnit(
      text: prepareTransform?.call(visibleText) ?? visibleText,
      role: role,
    );
  }

  @override
  Future<Uint8List?> generatePrepared(
    String spokenText, {
    TtsEmotionCue? emotion,
    ChatLanguage language = ChatLanguage.chinese,
    TtsVoiceMode voice = TtsVoiceMode.daily,
    int segmentIndex = -1,
  }) async {
    generated.add(spokenText);
    generatedLanguages.add(language);
    generatedVoices.add(voice);
    if (generated.length == 1 && firstGenerationGate != null) {
      await firstGenerationGate!.future;
    }
    if (generated.length == 1 && failFirstGeneration) return null;
    return Uint8List.fromList(utf8.encode('wav:$spokenText'));
  }

  @override
  Future<void> beginPlayback() async {
    playbackBeginCount++;
  }

  @override
  Future<void> enqueuePlayback(
    Uint8List wavBytes, {
    double speedMultiplier = 1.0,
    int segmentIndex = -1,
  }) async {
    played.add(utf8.decode(wavBytes));
    playbackSpeedMultipliers.add(speedMultiplier);
  }

  @override
  Future<void> finishPlayback() async {
    playbackFinishCount++;
    if (firstPlaybackGate != null) await firstPlaybackGate!.future;
  }

  @override
  Future<void> stop() async {
    stopCount++;
  }
}

Future<void> _turn() => Future<void>.delayed(Duration.zero);


class _AuditQueue7 extends _FakeQueueService {
  _AuditQueue7(this.reject);
  final String reject;
  var attempts=0;
  @override
  Future<void> beginPlayback() async {
    await super.beginPlayback();
    if(reject=='begin') throw StateError('lease');
  }
  @override
  Future<void> enqueuePlayback(Uint8List wavBytes,{double speedMultiplier=1.0, int segmentIndex=-1}) async {
    attempts++;
    if(reject=='first' || (reject=='second' && attempts==2)) throw StateError('lease');
    await super.enqueuePlayback(wavBytes,speedMultiplier:speedMultiplier);
  }
  @override
  Future<void> finishPlayback() async {
    await super.finishPlayback();
    if(reject=='finish') throw StateError('lease');
  }
}

void main() {

  for(final count in [1,3]){
    for(final fault in ['normal','stop','noAudio','begin','first','second','finish']){
      test('AUD7 tts lease control $count $fault',()async{
        final f=_AuditQueue7(fault)
          ..failFirstGeneration=fault=='noAudio'
          ..preparedUnitsOverride=List.generate(count, (i)=>TtsPreparedUnit(text:'第$i段。',role:TtsSpeechRole.dialogue));
        final q=TtsPlaybackQueue(service:f);
        final gate=Completer<void>();
        await q.playText('对照',leadIn:gate.future,ownerId:'first');
        await _turn();
        if(fault=='stop')await q.stop();
        gate.complete();
        final idle=await q.waitUntilIdle().then((_)=>true).timeout(const Duration(milliseconds:120),onTimeout:()=>false);
        print('AUD7 tts queue=$count/$fault generated=${f.generated.length} begin=${f.playbackBeginCount} attempts=${f.attempts} accepted=${f.played.length} finished=${f.playbackFinishCount} idle=$idle phase=${q.state.phase.name} pending=${q.state.pending} played=${q.playedAny} owner=${q.state.ownerId}');
        await q.stop();
      });
    }
  }
  test('AUD7 tts roles, prepared wording, translation acceptance',(){
    for(final s in ['「我说“等一下”，你听清了吗？」','「我说等一下，你听清了吗？」','她笑了。\n「好啊！」','她笑了。「好啊！」','（她笑了）「好啊！」','她笑了。','她等了（整整一夜）\n「晚安」','「那我说“早安”好了。」\n「还有明天。」']){
      final p=TtsStructuredStreamParser();
      final live=[for(final c in s.split(''))...p.add(c),...p.finish()];
      final replay=const TtsTextProcessor().processUnits(s);
      String dialogue(List<TtsPreparedUnit> us)=>us.where((u)=>u.role==TtsSpeechRole.dialogue).map((u)=>u.text).join();
      print('AUD7 tts roles=${s.replaceAll("\n","|")} live=${dialogue(live)} replay=${dialogue(replay)} units=${live.map((u)=>[u.role.name,u.text]).toList()}');
    }
    for(final value in <Object>['我今天去书店了。','明日','おかえり。','Today is fine.','你好，我刚才看到了你呀。',{'value':'hello'},['Hello'],42,'']){
      final result=<String>[];
      for(final language in [ChatLanguage.japanese,ChatLanguage.english]){
        try {
          final segments=MessageLanguageVariantDecoder.decode({'segments':[{'text':value}]}, ChatSegmentCodec.parseAssistantText('「我今天去书店了。」'),language);
          final variant=ChatLanguageVariant(messageId:'A',language:language,content:ChatSegmentCodec.displayText(segments),segments:segments);
          result.add('${language.key}=${MessageLanguageVariantDecoder.isPlausibleVariant(variant,language)}/${const TtsTextProcessor().process(variant.content,language:language)}');
        } catch(_){result.add('${language.key}=rejected');}
      }
      print('AUD7 tts translation=$value $result');
    }
  });

  test('presentation offsets retain failed speech and use actual prepared text', () async {
    final fake = _PresentedQueueService()
      ..failFirstGeneration = true
      ..preparedUnitsOverride = const [
        TtsPreparedUnit(text: '失败段。', role: TtsSpeechRole.dialogue),
        TtsPreparedUnit(text: '成功段。', role: TtsSpeechRole.dialogue),
      ];
    final queue = TtsPlaybackQueue(service: fake);
    await queue.playText('替换之前的原始文字');
    await queue.waitUntilIdle();
    expect(fake.metadata, hasLength(1));
    expect(fake.metadata.single['start'], 3);
    expect(fake.metadata.single['length'], 3);
    expect(fake.metadata.single['fingerprint'], SpokenTextIndex.fingerprint('失败段。成功段。'));
    expect(fake.playbackBeginCount, 1); expect(fake.playbackFinishCount, 1);
  });
  test('A2 generates later sentences while the first sentence is playing', () async {
    final fake = _FakeQueueService()..firstPlaybackGate = Completer<void>();
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    const text = '第一句要有足够长度来验证播放时生成后续固定分段。'
        '第二句同样保持自然长度以免和前一句打包在一起。'
        '第三句继续验证所有后段会提前完成语音生成。';
    final chunks = GenieFixedTextSegmenter.splitFirstImmediate(
      text,
      ChatLanguage.chinese,
    );
    expect(chunks, hasLength(3));
    await queue.playText(text, manual: true);
    await _turn();
    await _turn();

    expect(fake.played, chunks.map((chunk) => 'wav:$chunk').toList());
    expect(fake.generated, chunks);

    fake.firstPlaybackGate!.complete();
    await queue.waitUntilIdle();
    expect(fake.played, chunks.map((chunk) => 'wav:$chunk').toList());
    expect(fake.playbackBeginCount, 1);
    expect(fake.playbackFinishCount, 1);
    expect(queue.playedAny, isTrue);
  });

  test('playedAny stays false when synthesis returns no audio', () async {
    final fake = _FakeQueueService()..failFirstGeneration = true;
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    await queue.playText('这句合成失败。', manual: true);
    await queue.waitUntilIdle();

    expect(fake.played, isEmpty);
    expect(queue.playedAny, isFalse);
  });

  test('stop invalidates generated/queued audio that has not played', () async {
    final fake = _FakeQueueService()..firstPlaybackGate = Completer<void>();
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    const text = '第一句要有足够长度来验证停止后不能继续播放。'
        '第二句也保持自然长度并应当在停止后彻底失效。';
    final chunks = GenieFixedTextSegmenter.splitFirstImmediate(
      text,
      ChatLanguage.chinese,
    );
    expect(chunks, hasLength(2));
    await queue.playText(text, manual: true);
    await _turn();
    expect(fake.played, isNotEmpty);
    final submittedBeforeStop = List<String>.of(fake.played);

    await queue.stop();
    fake.firstPlaybackGate!.complete();
    await _turn();

    expect(fake.played, submittedBeforeStop);
    expect(queue.state.running, isFalse);
    expect(fake.stopCount, greaterThanOrEqualTo(2));
  });

  test('one generation failure does not poison later speech', () async {
    final fake = _FakeQueueService()..failFirstGeneration = true;
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    const text = '第一句要有足够长度并故意让本段语音生成失败。'
        '第二句也保持自然长度且仍应当独立生成并正常播放。';
    final chunks = GenieFixedTextSegmenter.splitFirstImmediate(
      text,
      ChatLanguage.chinese,
    );
    expect(chunks, hasLength(2));
    await queue.playText(text, manual: true);
    await queue.waitUntilIdle();

    expect(fake.generated, chunks);
    expect(fake.played, ['wav:${chunks.last}']);
  });

  test('stream chunks preserve A2 sentence order', () async {
    final fake = _FakeQueueService();
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    await queue.beginStream(manual: false);
    queue.addDelta('先说第一句。再说');
    queue.addDelta('第二句！');
    queue.endStream();
    await queue.waitUntilIdle();

    expect(fake.generated, ['先说第一句。', '再说第二句！']);
    expect(fake.played, ['wav:先说第一句。', 'wav:再说第二句！']);
  });

  test('first stream unit starts immediately and queued short units coalesce', () async {
    final fake = _FakeQueueService()
      ..firstGenerationGate = Completer<void>();
    final queue = TtsPlaybackQueue(service: fake);

    await queue.beginStream(manual: false);
    queue.addDelta('第一句。');
    await _turn();
    expect(fake.generated, ['第一句。']);

    queue.addDelta('第二句。第三句。');
    queue.endStream();
    fake.firstGenerationGate!.complete();
    await queue.waitUntilIdle();

    expect(fake.generated, ['第一句。', '第二句。第三句。']);
    expect(fake.played, ['wav:第一句。', 'wav:第二句。第三句。']);
  });

  test('ending an open stream wakes a playback pump waiting for more text', () async {
    final fake = _FakeQueueService();
    final queue = TtsPlaybackQueue(service: fake);

    await queue.beginStream(manual: false);
    queue.addDelta('只有一句。');
    await _turn();
    await _turn();
    expect(fake.played, ['wav:只有一句。']);

    queue.endStream();
    await queue.waitUntilIdle();
    expect(queue.state, same(TtsQueueState.idle));
    expect(fake.playbackFinishCount, 1);
  });

  test('streaming text is capped again after speech replacement', () async {
    final fake = _FakeQueueService()
      ..prepareTransform = (text) => List<String>.filled(60, '鲸').join();
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    await queue.beginStream(manual: true);
    queue.addDelta('短句。');
    queue.endStream();
    await queue.waitUntilIdle();

    expect(fake.generated.length, greaterThan(1));
    expect(fake.generated.every((chunk) => chunk.length <= 54), isTrue);
    expect(fake.generated.join(), List<String>.filled(60, '鲸').join());
  });

  test('reports synthesizing, playing, and idle for the owning message', () async {
    final fake = _FakeQueueService()
      ..firstGenerationGate = Completer<void>()
      ..firstPlaybackGate = Completer<void>();
    final states = <TtsQueueState>[];
    final queue = TtsPlaybackQueue(
      service: fake,
      onStateChanged: states.add,
    );

    await queue.playText('正在准备。', ownerId: 'assistant-1');
    expect(queue.state.phase, TtsPlaybackPhase.synthesizing);
    expect(queue.state.ownerId, 'assistant-1');

    fake.firstGenerationGate!.complete();
    await _turn();
    await _turn();
    expect(queue.state.phase, TtsPlaybackPhase.playing);
    expect(queue.state.ownerId, 'assistant-1');

    fake.firstPlaybackGate!.complete();
    await queue.waitUntilIdle();
    expect(queue.state, same(TtsQueueState.idle));
    expect(
      states.map((state) => state.phase),
      containsAllInOrder(<TtsPlaybackPhase>[
        TtsPlaybackPhase.synthesizing,
        TtsPlaybackPhase.playing,
        TtsPlaybackPhase.idle,
      ]),
    );
  });

  test('auto streaming announces synthesis before the first audio chunk', () async {
    final queue = TtsPlaybackQueue(
      service: _FakeQueueService(),
    );

    await queue.beginStream(manual: false, ownerId: 'assistant-stream');

    expect(queue.state.phase, TtsPlaybackPhase.synthesizing);
    expect(queue.state.ownerId, 'assistant-stream');
    await queue.stop();
    expect(queue.state.phase, TtsPlaybackPhase.idle);
  });

  test('lead-in audio and TTS synthesis run in parallel', () async {
    final cue = Completer<void>();
    final fake = _FakeQueueService();
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    await queue.playText(
      '情绪音效之后说话。',
      manual: true,
      leadIn: cue.future,
    );
    await _turn();
    await _turn();

    expect(fake.generated, ['情绪音效之后说话。']);
    expect(fake.played, isEmpty);

    cue.complete();
    await queue.waitUntilIdle();
    expect(fake.played, ['wav:情绪音效之后说话。']);
  });

  test('a finished lead-in adds no wait after slow synthesis', () async {
    final cue = Completer<void>()..complete();
    final generation = Completer<void>();
    final fake = _FakeQueueService()..firstGenerationGate = generation;
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    await queue.playText(
      '合成完成立即播放。',
      manual: true,
      leadIn: cue.future,
    );
    await _turn();
    expect(fake.played, isEmpty);

    generation.complete();
    await queue.waitUntilIdle();
    expect(fake.played, ['wav:合成完成立即播放。']);
  });

  test('language and resolved voice stay locked for the full session', () async {
    final fake = _FakeQueueService()..resolvedVoice = TtsVoiceMode.cute;
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    await queue.playText(
      '最初の文。次の文。',
      language: ChatLanguage.japanese,
    );
    await queue.waitUntilIdle();

    expect(
      fake.generatedLanguages,
      everyElement(ChatLanguage.japanese),
    );
    expect(fake.generatedVoices, everyElement(TtsVoiceMode.cute));
  });

  test('gentle voice uses a relative 1.2 playback multiplier', () async {
    final fake = _FakeQueueService()..resolvedVoice = TtsVoiceMode.gentle;
    final queue = TtsPlaybackQueue(service: fake);

    await queue.playText('温柔地说。');
    await queue.waitUntilIdle();

    expect(fake.generatedVoices, [TtsVoiceMode.gentle]);
    expect(fake.playbackSpeedMultipliers, [1.2]);
  });

  test('full text narrates gently and keeps selected dialogue voice', () async {
    final fake = _FakeQueueService()
      ..resolvedVoice = TtsVoiceMode.cute
      ..preparedUnitsOverride = const <TtsPreparedUnit>[
        TtsPreparedUnit(
          text: '她把尾巴收好。',
          role: TtsSpeechRole.narration,
        ),
        TtsPreparedUnit(
          text: '才没有等你。',
          role: TtsSpeechRole.dialogue,
        ),
      ];
    final queue = TtsPlaybackQueue(service: fake);

    await queue.playText('ignored');
    await queue.waitUntilIdle();

    expect(fake.generatedVoices, [TtsVoiceMode.gentle, TtsVoiceMode.cute]);
    expect(fake.playbackSpeedMultipliers, [1.2, 1.0]);
  });

  test('stop during voice resolution prevents an old session from reviving', () async {
    final gate = Completer<TtsVoiceMode>();
    final fake = _FakeQueueService()..voiceResolutionGate = gate;
    final queue = TtsPlaybackQueue(
      service: fake,
    );

    final pending = queue.playText('这条旧请求不能复活。');
    await _turn();
    await queue.stop();
    gate.complete(TtsVoiceMode.daily);
    await pending;

    expect(fake.generated, isEmpty);
    expect(queue.state, same(TtsQueueState.idle));
  });

}
