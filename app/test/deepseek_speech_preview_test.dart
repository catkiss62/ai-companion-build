import 'dart:async';

import 'package:ai_companion_localfirst/widgets/caicai_live2d_stage.dart';
import 'package:ai_companion_localfirst/widgets/deepseek_speech_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const tts = MethodChannel('ai_companion/tts');
  const stage = MethodChannel('ai_companion/caicai_live2d');
  final calls = <MethodCall>[];
  Completer<Uint8List>? waiting;
  int lease = 0;
  final wav = Uint8List.fromList([8, 3, 1]);
  setUp(() {
    lease = 0;
    calls.clear();
    waiting = null;
    CaicaiLive2DService.acceptProfile({
      'profile': 'deepseek-avatar',
      'profile_generation': 1,
    });
    CaicaiLive2DService.editor.value = {'mode': 'speechPreview'};
    messenger.setMockMethodCallHandler(stage, (call) async {
      calls.add(call);
      return true;
    });
    messenger.setMockMethodCallHandler(tts, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'claimPlayback':
          return ++lease;
        case 'generate':
          return waiting == null ? wav : await waiting!.future;
        default:
          return true;
      }
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(tts, null);
    messenger.setMockMethodCallHandler(stage, null);
    CaicaiLive2DService.editor.value = null;
    CaicaiLive2DService.acceptProfile({'profile': 'caicai'});
  });
  List<MethodCall> events(String method) =>
      calls.where((call) => call.method == method).toList();
  Widget preview(bool visible) => MaterialApp(
    home: Scaffold(body: DeepseekSpeechPreview(visible: visible)),
  );
  testWidgets(
    'all three modes reuse one waveform and never edit the saved switch',
    (tester) async {
      await tester.pumpWidget(preview(true));
      for (final mode in ['关', '新版']) {
        await tester.tap(find.text('$mode · 试听'));
        await tester.pumpAndSettle();
        expect(find.text('可以对比另一种效果'), findsOneWidget);
      }
      await tester.tap(find.text('上版 +556'));
      await tester.pumpAndSettle();
      expect(events('claimPlayback').map((e) => e.arguments['message_id']), [
        'deepseek-motion:off',
        'deepseek-motion:on',
        'deepseek-motion:original',
      ]);
      expect(events('generate'), hasLength(1));
      expect(events('enqueueAudio').map((e) => e.arguments['audioData']), [
        wav,
        wav,
        wav,
      ]);
      expect(events('control').map((e) => e.arguments['method']), [
        'prepareDeepseekAudition',
        'prepareDeepseekAudition',
        'prepareDeepseekAudition',
      ]);
      expect(events('control').map((e) => e.arguments['arguments']), [1, 2, 3]);
      expect(events('stop').map((e) => e.arguments['lease']), [1, 2, 3]);
    },
  );
  testWidgets(
    'leaving during synthesis stops only that lease and discards late audio',
    (tester) async {
      waiting = Completer<Uint8List>();
      await tester.pumpWidget(preview(true));
      await tester.tap(find.text('新版 · 试听'));
      await tester.pumpAndSettle();
      expect(events('generate'), hasLength(1));
      await tester.pumpWidget(preview(false));
      waiting!.complete(wav);
      await tester.pumpAndSettle();
      expect(CaicaiLive2DService.editor.value, isNull);
      expect(events('stop').single.arguments['lease'], 1);
      expect(events('beginAudioStream'), isEmpty);
      expect(events('control'), isEmpty);
    },
  );
}
