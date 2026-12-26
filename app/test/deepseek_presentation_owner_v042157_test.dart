import 'dart:async';
import 'package:ai_companion_localfirst/widgets/caicai_live2d_stage.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_chat_motion.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_motion_planner.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/tts/spoken_text_index.dart';

class _Planner extends DeepseekMotionPlanner {
  int calls = 0;
  String spoken = '';
  Completer<Map<String, Object?>?>? pending;
  @override
  Future<Map<String, Object?>?> plan({required String user, required String reply,
    required String emotion, required Map<String, dynamic> parameters, String spokenText = '', bool strongExpression = true,
    GenerationCancellationToken? cancellationToken}) async {
    calls++; spoken = spokenText;
    return pending != null ? pending!.future : result;
  }
  Map<String, Object?> get result => {
    'frames': [{'time': 0, 'duration': .5, 'parameters': {'AngleY': 10}}],
    'emotion': 'playful',
    'speech': [
      {'start': 0, 'end': 3, 'emotion': 'shy', 'delivery': 'nod',
        'face': '脸红', 'wink': '吐舌wink', 'action': '扶胸',
        'effects':['脸红','流冷汗'],'comic':'装懂小老师','lean':true},
      {'start': 3, 'end': 6, 'emotion': '', 'delivery': 'hold'},
    ],
  };
}

class _Harness {
  final planner = _Planner();
  bool frozen = false;
  final commands = <(String, Map)>[];
  Map<Object?, Object?> snapshot = {};
  final settings = <String, String>{'tts_reading_scope': 'full_text'};
  late final motion = DeepseekChatMotion(planner: planner,
    pollInterval: const Duration(milliseconds: 3),
    setting: (key) async => settings[key],
    playbackSnapshot: () async => snapshot,
    command: (method, args) async {
      if (method == 'parameters') return jsonEncode({'AngleY': {'min': -30, 'max': 30}});
      if (method == 'claimDeepseekMotion' && frozen) return 'frozen';
      if (method == 'claimDeepseekMotion') {
        claims++;if(notReady>0) {notReady--;return false;}
        return {'execution_id': 'stage', 'epoch': ++epoch};
      }
      commands.add((method, args is Map ? args : {}));
      return true;
    });
  var epoch = 0, claims = 0, notReady = 0;
  Future<void> present({int revision = 0}) => motion.present(id: 'message', user: '你好',
    reply: '前半句，后半句。', emotion: 'normal', revision: revision);
  void audio({int lease = 1, bool audible = true, double position = 1, String? fingerprint}) {
    snapshot = {'lease': lease, 'message_id': 'message', 'phase': 'playing',
      'playing': true, 'audible': audible, 'playhead': 100 + position.toInt(),
      'spoken_language': 'zh', 'spoken_fingerprint': fingerprint ?? SpokenTextIndex.fingerprint('前半句，后半句。'),
      'spoken_position': position};
    motion.playbackChanged(ownerId: 'message', running: true);
  }
  List<Map> get cues => commands.where((c) => c.$1 == 'deepseekSpeechCue').map((c) => c.$2).toList();
}

void main() {
  setUp(() {CaicaiLive2DService.activeProfile='deepseek-avatar';CaicaiLive2DService.revision.value=0;});
  tearDown(() {CaicaiLive2DService.activeProfile='caicai';});
  Future<void> tick() => Future<void>.delayed(const Duration(milliseconds: 20));
  test('a frozen stage skips planning and readiness retries', () async {
    final h = _Harness()..frozen = true;
    addTearDown(h.motion.stop);
    await h.present().timeout(const Duration(seconds: 1));
    expect(h.planner.calls, 0);
    expect(h.commands, isEmpty);
  });
  test('opening plays during synthesis and speech needs actual matching audio', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    await h.present();
    expect(h.commands.where((c) => c.$1 == 'deepseekMotionPlan'), hasLength(1));
    await tick(); expect(h.cues, isEmpty);
    h.audio(); await tick();
    expect(h.cues, isNotEmpty); expect(h.cues.first['frames'], isNotEmpty);
    expect(h.cues.first['emotion'], 'shy');
    expect(h.cues.first['face'], '脸红');
    expect(h.cues.first['wink'], '吐舌wink');
    expect(h.cues.first['action'], '扶胸');
    expect(h.cues.first['effects'],['脸红','流冷汗']);expect(h.cues.first['comic'],'装懂小老师');
    expect(h.cues.first['lean'],true);
    expect(h.cues.first['animate'], isTrue);
    expect(h.planner.calls, 1);
  });
  test('mute releases only owned speech, resume skips already used accents', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    await h.present(); h.audio(); await tick();
    h.audio(audible: false); await tick();
    expect(h.commands.where((c) => c.$1 == 'stopDeepseekSpeechMotion'), isNotEmpty);
    h.audio(position: 2); final before = h.cues.length; await tick();
    expect(h.cues.length, greaterThan(before));
    expect(h.cues[before]['frames'], isEmpty);
    expect(h.cues[before]['animate'], isFalse);
    expect(h.cues[before]['lean'],false);
    expect(h.planner.calls, 1);
  });
  test('unmuting in a later hold inherits the skipped planned emotion', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    await h.present(); h.audio(audible: false); await tick();
    expect(h.cues, isEmpty);
    h.audio(position: 4); await tick();
    expect(h.cues, isNotEmpty);
    expect(h.cues.first['cue'], '1:1');
    expect(h.cues.first['emotion'], 'shy');
    expect(h.cues.first['frames'], isEmpty);
    expect(h.planner.calls, 1);
  });
  testWidgets('new lease replays the cue without purchasing another plan', (tester) async {
    final h = _Harness();
    try {
      await h.present();
      h.audio();
      await tester.pump(h.motion.pollInterval);
      expect(h.cues.single['cue'], '1:0');
      final before = h.cues.length;
      h.audio(lease: 2);
      await tester.pump(h.motion.pollInterval);
      final replay = h.cues.skip(before).single;
      expect(replay['cue'], '2:0');
      expect(replay['frames'], isNotEmpty);
      expect(h.planner.calls, 1);
    } finally {
      await h.motion.stop();
    }
  });
  test('changed spoken text or another message cannot borrow the plan', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    await h.present(); h.audio(fingerprint: 'wrong'); await tick();
    expect(h.cues, isEmpty);
    h.audio(); h.snapshot['message_id'] = 'older'; await tick();
    expect(h.cues, isEmpty);
  });
  test('stop during planning prevents late opening and speech resurrection', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    h.planner.pending = Completer();
    final pending = h.present(); await tick();
    await h.motion.stop(); final before = h.commands.length;
    h.audio(); h.planner.pending!.complete(h.planner.result);
    await pending; await tick();
    expect(h.commands.length, before);
  });
  test('a muted track leaves a delayed opening available without speech cues', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    h.planner.pending = Completer();
    final pending = h.present();
    h.audio(audible: false);
    await tick();
    h.planner.pending!.complete(h.planner.result);
    await pending;
    await tick();
    expect(h.commands.where((c) => c.$1 == 'deepseekMotionPlan'), hasLength(1));
    expect(h.cues, isEmpty);
    h.audio(position: 4);
    await tick();
    expect(h.cues.first['cue'], '1:1');
    expect(h.planner.calls, 1);
  });
  test('late plan attaches at audio position instead of replaying its opening', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    h.planner.pending = Completer();
    final pending = h.present(); h.audio(position: 4); await tick();
    h.planner.pending!.complete(h.planner.result); await pending; await tick();
    expect(h.commands.where((c) => c.$1 == 'deepseekMotionPlan'), isEmpty);
    expect(h.cues.first['cue'], '1:1');
    expect(h.cues.first['frames'], isEmpty);
    expect(h.cues.first['emotion'], 'shy');
  });
  test('TTS off preserves immediate plan and omits speech planning context', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    h.settings['auto_tts'] = '0'; await h.present(); h.audio(); await tick();
    expect(h.planner.spoken, ''); expect(h.cues, isEmpty);
    expect(h.commands.where((c) => c.$1 == 'deepseekMotionPlan'), hasLength(1));
  });
  test('same message source revision can receive a fresh presentation owner', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    await h.present(); await h.present(); expect(h.planner.calls, 1);
    await h.present(revision: 1); expect(h.planner.calls, 2);
    expect(h.epoch, 2);
  });
  test('a later chat turn invalidates a delayed motion plan even before an explicit stop notification', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    var current = true; h.planner.pending = Completer();
    final pending = h.motion.present(id:'message',user:'合成用户',reply:'前半句，后半句。',
      emotion:'normal',canContinue:()=>current);
    await tick(); final before = h.commands.length;
    current = false; h.audio();h.planner.pending!.complete(h.planner.result);
    await pending; await tick();
    expect(h.commands.skip(before).every((c)=>c.$1.startsWith('stop')),true);
    expect(h.commands.where((c)=>c.$1=='deepseekMotionPlan'),isEmpty);expect(h.cues,isEmpty);
  });
  test('retired speech cannot reattach an old Live2D owner after a new dialogue turn', () async {
    final h = _Harness(); addTearDown(h.motion.stop);
    await h.present(); await h.motion.stop();final before=h.epoch;
    await h.motion.resume(id:'message',reply:'前半句，后半句。',revision:0,canContinue:()=>false);
    h.audio(); await tick();expect(h.epoch,before);expect(h.cues,isEmpty);
  });
  test('a replaced avatar revision cannot receive a delayed DeepSeek plan', () async {
    final h=_Harness();addTearDown(h.motion.stop);
    h.planner.pending=Completer();final pending=h.present();await tick();
    final before=h.commands.length;CaicaiLive2DService.revision.value++;
    h.planner.pending!.complete(h.planner.result);await pending;await tick();
    expect(h.commands.skip(before).where((c)=>!c.$1.startsWith('stop')),isEmpty);
    expect(h.cues,isEmpty);
  });
  test('DeepSeek JEV disabled still shows its own base emotion without a request', () async {
    final h=_Harness();addTearDown(h.motion.stop);h.settings['deepseek_jev_motion']='0';
    await h.present();expect(h.planner.calls,0);
    expect(h.commands.where((c)=>c.$1=='setDeepseekEmotion'),hasLength(1));
    expect(h.commands.where((c)=>c.$1=='deepseekMotionPlan'),isEmpty);
  });

  test('a fast reply waits for model readiness and only purchases one plan', () async {
    final h=_Harness();addTearDown(h.motion.stop);h.notReady=1;
    final pending=h.present();await tick();expect(h.planner.calls,0);
    await pending;expect(h.claims,2);expect(h.planner.calls,1);
  });
  test('switching avatars during the readiness wait purchases no plan', () async {
    final h=_Harness();addTearDown(h.motion.stop);h.notReady=2;
    final pending=h.present();await tick();CaicaiLive2DService.activeProfile='caicai';
    await pending;expect(h.planner.calls,0);expect(h.claims,1);
  });

  test('a cancelled readiness wait cannot erase a newer reply identity', () async {
    final h=_Harness();addTearDown(h.motion.stop);h.notReady=1;
    final first=h.present();await tick();await h.motion.stop();
    await h.present(revision:1);expect(h.planner.calls,1);
    await first;await h.present(revision:1);expect(h.planner.calls,1);
  });

}
