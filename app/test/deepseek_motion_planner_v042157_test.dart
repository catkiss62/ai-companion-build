import 'dart:async';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/ai/caicai_chat_motion.dart';
import 'package:ai_companion_localfirst/core/ai/caicai_motion_planner.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_chat_motion.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/tts/spoken_text_index.dart';
import 'package:ai_companion_localfirst/widgets/caicai_live2d_stage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_motion_planner.dart';

class _DsPlanner extends DeepseekMotionPlanner {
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

class _DsHarness {
  final planner = _DsPlanner();
  final commands = <(String, Map)>[];
  Map<Object?, Object?> snapshot = {};
  final settings = <String, String>{'tts_reading_scope': 'full_text'};
  late final motion = DeepseekChatMotion(planner: planner,
    pollInterval: const Duration(milliseconds: 3),
    setting: (key) async => settings[key],
    playbackSnapshot: () async => snapshot,
    command: (method, args) async {
      if (method == 'parameters') return jsonEncode({'AngleY': {'min': -30, 'max': 30}});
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


class _CcPlanner extends CaicaiMotionPlanner {
  int calls = 0;
  String spoken = '';
  Completer<Map<String, Object?>?>? pending;
  @override
  Future<Map<String, Object?>?> plan({required String user, required String reply,
    required String emotion, required Map<String, dynamic> parameters, String spokenText = '',
    GenerationCancellationToken? cancellationToken}) async {
    calls++; spoken = spokenText;
    return pending != null ? pending!.future : result;
  }
  Map<String, Object?> get result => {
    'frames': [{'time': 0, 'duration': .5, 'parameters': {'ParamAngleY2': 10}}],
    'emotion': 'playful',
    'speech': [
      {'start': 0, 'end': 3, 'emotion': 'shy', 'delivery': 'nod',
        'face': '1红脸', 'wink': 'wink吐舌', 'action': '2奶茶'},
      {'start': 3, 'end': 6, 'emotion': '', 'delivery': 'hold'},
    ],
  };
}

class _CcHarness {
  final planner = _CcPlanner();
  final commands = <(String, Map)>[];
  Map<Object?, Object?> snapshot = {};
  final settings = <String, String>{'tts_reading_scope': 'full_text'};
  late final motion = CaicaiChatMotion(planner: planner,
    pollInterval: const Duration(milliseconds: 3),
    setting: (key) async => settings[key],
    playbackSnapshot: () async => snapshot,
    command: (method, args) async {
      if (method == 'parameters') return jsonEncode({'ParamAngleY2': {'min': -30, 'max': 30}});
      if (method == 'claimMotion') return {'execution_id': 'stage', 'epoch': ++epoch};
      commands.add((method, args is Map ? args : {}));
      return true;
    });
  var epoch = 0;
  Future<void> present({int revision = 0}) => motion.present(id: 'message', user: '你好',
    reply: '前半句，后半句。', emotion: 'normal', revision: revision);
  void audio({int lease = 1, bool audible = true, double position = 1, String? fingerprint}) {
    snapshot = {'lease': lease, 'message_id': 'message', 'phase': 'playing',
      'playing': true, 'audible': audible, 'playhead': 100 + position.toInt(),
      'spoken_language': 'zh', 'spoken_fingerprint': fingerprint ?? SpokenTextIndex.fingerprint('前半句，后半句。'),
      'spoken_position': position};
    motion.playbackChanged(ownerId: 'message', running: true);
  }
  List<Map> get cues => commands.where((c) => c.$1 == 'speechCue').map((c) => c.$2).toList();
}



void main() {

  for(final sample in ['early','muted','earlyMute','audible','lateNoSegments','idle','other','stopped','matchingAgain','ja','hidden']) {
    testWidgets('AUD7 avatar Ds $sample', (tester) async {
      final old=CaicaiLive2DService.activeProfile;
      CaicaiLive2DService.activeProfile='deepseek-avatar';
      final h=_DsHarness();
      try {
        if(sample=='ja') h.settings['tts_language']='ja';
        h.planner.pending=Completer();
        final action=h.present();
        await tester.pump();
        final early=sample=='early'||sample=='earlyMute';
        final mute=sample=='muted'||sample=='earlyMute'||sample=='matchingAgain';
        if(!early && sample!='idle'){
          h.audio(audible:!mute);
          if(sample=='other') h.snapshot['message_id']='other';
          if(sample=='ja') h.snapshot['spoken_language']='ja';
        }
        await tester.pump(const Duration(milliseconds:15));
        if(sample=='stopped'){
          h.snapshot={'phase':'idle'};
          h.motion.playbackChanged(ownerId:null,running:false);
        }
        if(sample=='hidden') await h.motion.stop();
        final plan=h.planner.result;
        if(sample=='lateNoSegments') plan['speech']=<Object?>[];
        h.planner.pending!.complete(plan);
        await tester.pump();
        await action;
        if(early || sample=='matchingAgain') h.audio(audible:sample!='earlyMute');
        await tester.pump(const Duration(milliseconds:15));
        final opens=h.commands.where((c)=>c.$1=='deepseekMotionPlan').length;
        final states=h.commands.where((c)=>c.$1=='setEmotion'||c.$1=='setDeepseekEmotion').map((c)=>c.$2['emotion']).toList();
        final cues=h.cues.map((e)=>e['cue']).toSet();
        print('AUD7 live=Ds mode=$sample opens=$opens cues=$cues states=$states plans=${h.planner.calls} spans=${h.planner.spoken.isNotEmpty}');
      } finally {
        await h.motion.stop();
        CaicaiLive2DService.activeProfile=old;
      }
    });
  }

  for(final sample in ['early','muted','earlyMute','audible','lateNoSegments','idle','other','stopped','matchingAgain','ja','hidden']) {
    testWidgets('AUD7 avatar Cc $sample', (tester) async {
      final old=CaicaiLive2DService.activeProfile;
      CaicaiLive2DService.activeProfile='caicai';
      final h=_CcHarness();
      try {
        if(sample=='ja') h.settings['tts_language']='ja';
        h.planner.pending=Completer();
        final action=h.present();
        await tester.pump();
        final early=sample=='early'||sample=='earlyMute';
        final mute=sample=='muted'||sample=='earlyMute'||sample=='matchingAgain';
        if(!early && sample!='idle'){
          h.audio(audible:!mute);
          if(sample=='other') h.snapshot['message_id']='other';
          if(sample=='ja') h.snapshot['spoken_language']='ja';
        }
        await tester.pump(const Duration(milliseconds:15));
        if(sample=='stopped'){
          h.snapshot={'phase':'idle'};
          h.motion.playbackChanged(ownerId:null,running:false);
        }
        if(sample=='hidden') await h.motion.stop();
        final plan=h.planner.result;
        if(sample=='lateNoSegments') plan['speech']=<Object?>[];
        h.planner.pending!.complete(plan);
        await tester.pump();
        await action;
        if(early || sample=='matchingAgain') h.audio(audible:sample!='earlyMute');
        await tester.pump(const Duration(milliseconds:15));
        final opens=h.commands.where((c)=>c.$1=='motionPlan').length;
        final states=h.commands.where((c)=>c.$1=='setEmotion'||c.$1=='setDeepseekEmotion').map((c)=>c.$2['emotion']).toList();
        final cues=h.cues.map((e)=>e['cue']).toSet();
        print('AUD7 live=Cc mode=$sample opens=$opens cues=$cues states=$states plans=${h.planner.calls} spans=${h.planner.spoken.isNotEmpty}');
      } finally {
        await h.motion.stop();
        CaicaiLive2DService.activeProfile=old;
      }
    });
  }

  final parameters = <String, dynamic>{for (final id in [
    'AngleX','AngleY','AngleZ','PositionX','PositionY','PositionZ','LeanInput',
    'ParamEyeBallX','ParamEyeBallY','ParamBrowLY','ParamBrowRY','BrowInnerUp',
    'ParamMouthOpenY','REyeSquint','LEyeSquint','TongueOut','MouthPuckerWiden','ParamMouthForm','Mouthpucker','CheeckPuff','MouthX','MouthFunnel',
  ]) id: {'min': id.startsWith('Angle') ? -9 : -30, 'max': 30}};
  test('four beats use real DeepSeek channels and Core bounds', () {
    final p = DeepseekMotionPlanner.buildPlan({
      'f0_head':'左转','lean_use':'yes','lean_moment':'f0','f1_root':'左倾','f2_mouth':'撅嘴',
      'emotion':'crying',
    }, parameters);
    final frames = p['frames'] as List;
    expect(frames, hasLength(4));
    expect((frames[0]['parameters'] as Map)['AngleX'], -9);
    expect(p['lean_at'],0);
    expect((frames[0]['parameters'] as Map).containsKey('LeanInput'),false);
    expect((frames[2]['parameters'] as Map)['ParamMouthForm'], -1);
    expect((frames[2]['parameters'] as Map)['Mouthpucker'], 1);
    expect(p['emotion'], 'sad');
    for (final frame in frames) {
      final keys = (frame['parameters'] as Map).keys;
      expect(keys.any((id) => '$id'.startsWith('Clothes') || '$id'.startsWith('Movement')), isFalse);
    }
  });
  test('tongue cue reaches its full value and keeps clothing out of the plan', () {
    final p=DeepseekMotionPlanner.buildPlan({'f0_mouth':'吐舌'},parameters);
    expect(((p['frames'] as List).first['parameters'] as Map)['TongueOut'],1);
  });
  test('missing gates fail closed while eye style and wink can compose', () {
    expect(DeepseekMotionPlanner.preset({'face':'爱心眼','wink':'吐舌wink'}, '')['face'], '');
    final p = DeepseekMotionPlanner.preset({'face_use':'yes','face':'圈圈眼',
      'wink_use':'yes','wink':'吐舌wink','effect_use':'yes','effect':'脸红','action':'扶胸'}, '');
    expect(p, {'face':'圈圈眼','wink':'吐舌wink','effect':'脸红','effects':['脸红'],'comic':'','action':'扶胸'});
    expect(DeepseekMotionPlanner.preset({'action':'2比耶'}, '')['action'], '');
  });
  test('real speech motion never writes mouth, clothes or morph', () {
    for (final delivery in DeepseekMotionPlanner.deliveries.keys) {
      for (final frame in DeepseekMotionPlanner.speechFrames(delivery, parameters)) {
        expect((frame['parameters'] as Map).keys.every((id) =>
          const ['AngleX','AngleY','AngleZ','PositionY','PositionZ','ParamEyeBallX','BrowInnerUp','LeanInput'].contains(id)), isTrue);
      }
    }
  });
  test('ordinary or incomplete gates cannot lean through old per-beat or speech choices', () {
    for (final gate in [null,'no','invalid']) {
      final a=<String,String>{if(gate!=null)'lean_use':gate,'lean_moment':'f0',
        'f0_lean':'贴近屏幕','f2_lean':'贴近屏幕','speech0_delivery':'lean'};
      final p=DeepseekMotionPlanner.buildPlan(a,parameters);
      expect((p['frames'] as List).every((f)=>!(f['parameters'] as Map).containsKey('LeanInput')),true);
      expect(DeepseekMotionPlanner.speechDelivery(a,0),'hold');
    }
  });
  test('one semantic gate selects an opening interval or a single audio cue', () {
    for (var start=0;start<3;start++) {
      final p=DeepseekMotionPlanner.buildPlan({'lean_use':'yes','lean_moment':'f$start'},parameters);
      final f=p['frames'] as List;
      expect(p['lean_at'],closeTo(start*.95,.0001));
      for(var i=0;i<4;i++) expect(f[i]['parameters'].containsKey('LeanInput'),false);
    }
    final a={'lean_use':'yes','lean_moment':'speech1','speech0_delivery':'lean',
      'speech1_delivery':'nod','speech2_delivery':'lean'};
    final p=DeepseekMotionPlanner.buildPlan(a,parameters);
    expect((p['frames'] as List).every((f)=>!(f['parameters'] as Map).containsKey('LeanInput')),true);
    expect([for(var i=0;i<3;i++) DeepseekMotionPlanner.speechDelivery(a,i)],['hold','nod','hold']);
    expect(DeepseekMotionPlanner.speechDelivery(a,1,supportsLean:false),'nod');
    expect(DeepseekMotionPlanner.speechFrames('lean',parameters),isEmpty); // Posture has its own owner.
  });
  test('reduced rig skips unsupported channels and nonfinite metadata', () {
    final p = DeepseekMotionPlanner.buildPlan({'f0_head':'右转','f0_mouth':'鼓脸'},
      {'AngleX':{'min':double.nan,'max':30}});
    expect(((p['frames'] as List).first as Map)['parameters'], isEmpty);
  });
}
