import 'dart:async';
import 'package:ai_companion_localfirst/widgets/caicai_live2d_stage.dart';
import 'package:ai_companion_localfirst/widgets/caicai_stage_editor.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('DeepSeek waits for the resumed rig before editing the saved head box', (tester) async {
    const channel = MethodChannel('ai_companion/caicai_live2d');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final previews = <List>[];
    var reads = 0;
    var commits = 0;
    var accepts = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      switch (args['method']) {
        case 'readHeadBox':
          if (++reads == 1) return null;
          return [.1, .2, .5, .6];
        case 'previewHeadBox':
          previews.add(args['arguments'] as List);
          if (!accepts) return false;
          return {'headRect': args['arguments']};
        case 'finishEdit':
          commits++;
          return true;
      }
      return false;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      CaicaiLive2DService.acceptProfile({'profile':'caicai','profile_generation':0});
      CaicaiLive2DService.editor.value = null;
    });
    CaicaiLive2DService.acceptProfile({'profile':'deepseek-avatar','profile_generation':7});
    CaicaiLive2DService.editor.value = {'mode':'head'};
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body:
      CaicaiStageEditor(mode: 'head', initial: {'headRect':null}))));
    await tester.pump();
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '确认')).onPressed, isNull);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(reads, 2);
    await tester.dragFrom(const Offset(200,200), const Offset(80,0));
    await tester.pump();
    expect(previews, isNotEmpty);
    // A horizontal drag must preserve the model-specific vertical position.
    expect(previews.last[1], closeTo(.2, 1e-5));
    expect(previews.last[3], closeTo(.6, 1e-5));
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(commits, 0);
    expect(CaicaiLive2DService.editor.value, isNotNull);
    accepts = true;
    await tester.dragFrom(const Offset(200,200), const Offset(60,0));
    await tester.pump();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(commits, 1);
    expect(CaicaiLive2DService.editor.value, isNull);
  });

  for (final save in [false, true]) {
    testWidgets('stage preview finishes transaction with save=$save', (tester) async {
      final calls = <Map>[];
      const channel = MethodChannel('ai_companion/caicai_live2d');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'control') calls.add(call.arguments as Map);
        return true;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        CaicaiLive2DService.editor.value = null;
      });
      CaicaiLive2DService.editor.value = {'mode': 'stage'};
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: CaicaiStageEditor(
        mode: 'stage', initial: {'scale':1.0,'x':0.0,'y':0.0},
      ))));
      await tester.dragFrom(const Offset(200,200),const Offset(80,40));
      await tester.pump();
      expect(calls.any((call) => call['method']=='previewStage'),isTrue);
      await tester.tap(find.text(save ? '确认' : '取消'));
      await tester.pumpAndSettle();
      expect(calls.last, {'method':'finishEdit','arguments':save,'profile':CaicaiLive2DService.activeProfile,'profile_generation':CaicaiLive2DService.profileGeneration});
      expect(CaicaiLive2DService.editor.value,isNull);
    });
  }
  testWidgets('late finish from old avatar does not close the new editor', (tester) async {
    const channel=MethodChannel('ai_companion/caicai_live2d');
    final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final pending=Completer<bool>();
    messenger.setMockMethodCallHandler(channel,(call) async {
      if((call.arguments as Map)['method']=='finishEdit') return pending.future;
      return true;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel,null);
      CaicaiLive2DService.acceptProfile({'profile':'caicai','profile_generation':0});
      CaicaiLive2DService.editor.value=null;
    });
    CaicaiLive2DService.acceptProfile({'profile':'caicai','profile_generation':10});
    CaicaiLive2DService.editor.value={'mode':'stage'};
    await tester.pumpWidget(const MaterialApp(home:Scaffold(body:CaicaiStageEditor(mode:'stage',initial:{}))));
    await tester.tap(find.text('确认'));await tester.pump();
    CaicaiLive2DService.acceptProfile({'profile':'deepseek-avatar','profile_generation':11});
    final next=<String,Object?>{'mode':'stage','state':{'scale':2.0}};
    CaicaiLive2DService.editor.value=next;
    pending.complete(true);await tester.pumpAndSettle();
    expect(identical(CaicaiLive2DService.editor.value,next),isTrue);
  });
  testWidgets('old editor cannot submit cancellation to another avatar', (tester) async {
    const channel=MethodChannel('ai_companion/caicai_live2d');
    final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls=<MethodCall>[];
    messenger.setMockMethodCallHandler(channel,(call) async {calls.add(call);return true;});
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel,null);
      CaicaiLive2DService.acceptProfile({'profile':'caicai','profile_generation':0});
      CaicaiLive2DService.editor.value=null;
    });
    CaicaiLive2DService.acceptProfile({'profile':'caicai','profile_generation':20});
    CaicaiLive2DService.editor.value={'mode':'stage'};
    await tester.pumpWidget(const MaterialApp(home:Scaffold(body:CaicaiStageEditor(mode:'stage',initial:{}))));
    CaicaiLive2DService.acceptProfile({'profile':'deepseek-avatar','profile_generation':21});
    final next=<String,Object?>{'mode':'stage'};CaicaiLive2DService.editor.value=next;
    await tester.tap(find.text('取消'));await tester.pumpAndSettle();
    expect(calls,isEmpty);expect(identical(CaicaiLive2DService.editor.value,next),isTrue);
  });
}
