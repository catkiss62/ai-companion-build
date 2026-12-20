import 'dart:async';
import 'package:ai_companion_localfirst/core/tts/tts_service.dart';
import 'package:ai_companion_localfirst/core/tts/native_tts_provider.dart';
import 'package:ai_companion_localfirst/core/tts/tts_playback_queue.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/singing/singing_playback.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/tts/tts_playback_tuning.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const voice7 = MethodChannel('ai_companion/tts');
  final msg7 = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  for (final mode in ['normal','silent','vibrate','zero','autoOff','disabled','manual','broken','interrupt','oldAfterNew','brokenAfterStop','segmentTwo']) {
    test('AUD7 native TTS bridge $mode', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(() => db.closeForTesting());
      await db.setSetting('tts_enabled', mode=='disabled'?'0':'1');
      await db.setSetting('auto_tts',mode=='autoOff'||mode=='manual'?'0':'1');
      await db.setSetting('tts_reading_scope','full_text');
      await db.setSetting('tts_volume',mode=='zero'?'0':'1.0');
      await db.setSetting('last_tts_error','');
      var current = 0;
      final calls = <String>[];
      final entered = Completer<void>(), gate = Completer<void>();
      final deferred = ['interrupt','oldAfterNew','brokenAfterStop'].contains(mode);
      msg7.setMockMethodCallHandler(voice7, (call) async {
        final args = call.arguments as Map;
        final lease = args['lease'];
        calls.add(call.method);
        if(call.method=='claimPlayback')return ++current;
        if(call.method=='stop'){if(lease==current)current++;return null;}
        if(['status','configureAutoAffinity','prepareLanguage','initialize'].contains(call.method))return {'available':true,'initialized':true,'autoAffinityEnabled':args['enabled']==true};
        if(call.method=='generate'){
          if(deferred && lease==1){
            if(!entered.isCompleted)entered.complete();
            await gate.future;
          }
          if(lease!=current)throw PlatformException(code:'tts_generate_failed',message:'stale_playback_owner');
          if(mode=='broken'||mode=='segmentTwo'&&args['segmentIndex']==1)throw PlatformException(code:'tts_generate_failed',message:'fixture_failure');
          return Uint8List.fromList([1,2,3]);
        }
        if(call.method=='beginAudioStream')return mode!='silent'&&mode!='vibrate';
        if(call.method=='enqueueAudio'||call.method=='finishAudioStream')return true;
        return null;
      });
      addTearDown(()=>msg7.setMockMethodCallHandler(voice7,null));
      final service=TtsService(db:db);
      final queue=TtsPlaybackQueue(service:service);
      final sample=mode=='segmentTwo'?'「晚安啦。」「明天见。」':'「明天见。」';
      await queue.playText(sample,formForPlayback:false,manual:mode=='manual',ownerId:'old');
      String? prior;
      if(deferred){
        await Future.any<void>([entered.future,Future<void>.delayed(const Duration(seconds:1))]);
        await queue.stop();
        if(mode=='oldAfterNew'){
          await queue.playText('「早上好。」',formForPlayback:false,manual:false,ownerId:'new');
          await queue.waitUntilIdle().timeout(const Duration(seconds:2),onTimeout:(){});
        }
        if(mode=='brokenAfterStop')await db.setSetting('last_tts_error','newer_fixture_error');
        prior = await db.getSetting('last_tts_error');
        gate.complete();
      }
      var timeout=false;
      await queue.waitUntilIdle().timeout(const Duration(seconds:2),onTimeout:(){timeout=true;});
      await Future<void>.delayed(const Duration(milliseconds:80));
      final err=await db.getSetting('last_tts_error')??'';
      final status=err.isEmpty?'none':err.contains('stale_playback_owner')?'stale':err.contains('fixture_failure')?'failure':err.contains('newer_fixture_error')?'newer':'other';
      print('AUD7 native mode=$mode entered=${entered.isCompleted} timeout=$timeout played=${queue.playedAny} prior=${prior==null?"na":prior.isEmpty?"none":"set"} error=$status actions=${calls.join(",")}');
      await queue.stop();
    });
  }
  testWidgets('AUD7 native opening home recording after voice start',(tester)async{
    const song7=MethodChannel('ai_companion/singing_playback');
    final calls=<String>[];
    msg7.setMockMethodCallHandler(voice7,(call)async{
      calls.add('tts.${call.method}');
      if(call.method=='claimPlayback')return 7;
      if(call.method=='playbackSnapshot')return {'phase':'playing','lease':7};
      if(call.method=='beginAudioStream'||call.method=='enqueueAudio'||call.method=='finishAudioStream')return true;
      return null;
    });
    msg7.setMockMethodCallHandler(song7,(call)async{
      calls.add('song.${call.method}');
      return {'playing':true,'duration':90000,'position':600};
    });
    addTearDown((){
      msg7.setMockMethodCallHandler(song7,null);
      msg7.setMockMethodCallHandler(voice7,null);
    });
    await tester.pumpWidget(MaterialApp(home:Builder(builder:(context)=>TextButton(
      onPressed:()=>playSingingRecord(context,'测试录音','/test.wav'),child:const Text('听歌')))));
    final voice=await NativeTtsProvider.instance.claimPlayback(ownerId:'voice');
    await voice.beginAudioStream();
    await voice.enqueueAudio(Uint8List.fromList([1,2,3]),speedMultiplier:1.0);
    await tester.tap(find.text('听歌'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds:220));
    await tester.tap(find.text('关闭'));
    await tester.pump();
    await tester.pumpAndSettle();
    print('AUD7 native recording actions=${calls.join(",")}');
    await voice.stop();
  });

  test('speech speed keeps the supported pitch-preserving range', () {
    expect(TtsPlaybackTuning.speedFromSetting(null), 1.0);
    expect(TtsPlaybackTuning.speedFromSetting('0.25'), 0.5);
    expect(TtsPlaybackTuning.speedFromSetting('1.35'), 1.35);
    expect(TtsPlaybackTuning.speedFromSetting('3'), 2.0);
  });

  test('speech volume permits boost up to two hundred percent', () {
    expect(TtsPlaybackTuning.volumeFromSetting(null), 1.0);
    expect(TtsPlaybackTuning.volumeFromSetting('-1'), 0.0);
    expect(TtsPlaybackTuning.volumeFromSetting('1.5'), 1.5);
    expect(TtsPlaybackTuning.volumeFromSetting('3'), 2.0);
  });

  test('custom pitch clamps independently and converts semitones to ratio', () {
    expect(TtsPlaybackTuning.pitchSemitonesFromSetting('-8'), -4.0);
    expect(TtsPlaybackTuning.pitchSemitonesFromSetting('8'), 4.0);
    expect(TtsPlaybackTuning.pitchRatioForSemitones(0.0), 1.0);
    expect(TtsPlaybackTuning.pitchRatioForForm(0, qForm: true), 1.0);
    expect(TtsPlaybackTuning.pitchRatioForForm(0, qForm: false),
        closeTo(0.9438743, 0.000001));
    // The UI bounds the saved value; the adult offset can reach -5.
    expect(TtsPlaybackTuning.pitchRatioForForm(-4, qForm: false),
        closeTo(0.7491535, 0.000001));
    expect(
      TtsPlaybackTuning.pitchRatioForSemitones(-2.0),
      closeTo(0.8908987, 0.000001),
    );
    expect(
      TtsPlaybackTuning.pitchRatioForSemitones(4.0),
      closeTo(1.2599210, 0.000001),
    );
  });
}
