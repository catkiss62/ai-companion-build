import 'dart:async';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/tts/tts_playback_queue.dart';
import 'package:ai_companion_localfirst/core/tts/tts_service.dart';
import 'package:ai_companion_localfirst/core/tts/tts_text_processor.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// Control the number of independent synthesis requests without coupling
// playback failure tests to the text parser's punctuation rules.
class _Units extends TtsTextProcessor {
  const _Units();

  @override
  List<TtsPreparedUnit> processUnits(
    String text, {
    ChatLanguage language = ChatLanguage.chinese,
    Map<String, String> replacements = const {},
    TtsReadingScope scope = TtsReadingScope.dialogueOnly,
    bool pronunciationAliases = true,
  }) =>
      [for (final part in text.split('|'))
        TtsPreparedUnit(text: part, role: TtsSpeechRole.dialogue)];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/tts');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const three = '第一段。|第二段。|第三段。';
  const errorKey = 'last_tts_error';
  late AppDatabase db;
  late TtsService service;
  late TtsPlaybackQueue queue;
  late bool silent;
  late int lease;
  late int reject;
  late int enqueued;
  late int generated;
  late Completer<void> third;
  late Completer<void> first;
  final calls = <String>[];
  Completer<void>? hold;
  String? failure;

  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('tts_enabled', '1');
    await db.setSetting('auto_tts', '1');
    await db.setSetting(errorKey, 'prior');
    silent = false;
    lease = 0;
    reject = -1;
    enqueued = generated = 0;
    first = Completer<void>();
    third = Completer<void>();
    calls.clear();
    hold = null;
    failure = null;
    service = TtsService(db: db, processor: const _Units(), qFormOverride: () async => false);
    queue = TtsPlaybackQueue(service: service);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'claimPlayback':
          return ++lease;
        case 'playbackSnapshot':
          return {'lease': lease};
        case 'isSilentOrVibrate':
          return silent;
        case 'status':
        case 'prepareLanguage':
        case 'configureAutoAffinity':
        case 'initialize':
          return {'available': true, 'initialized': true};
        case 'generate':
          generated++;
          if (generated == 3) third.complete();
          if (generated == 1) {
            first.complete();
            if (hold != null) await hold!.future;
            if (failure != null) {
              throw PlatformException(code: 'tts_generate_failed', message: failure);
            }
          }
          return Uint8List.fromList([1, 2, 3]);
        case 'beginAudioStream':
          return reject != 0;
        case 'enqueueAudio':
          return ++enqueued != reject;
        case 'finishAudioStream':
          return reject != 4;
        default:
          return null;
      }
    });
  });
  tearDown(() async {
    if (hold?.isCompleted == false) hold!.complete();
    await queue.stop();
    messenger.setMockMethodCallHandler(channel, null);
    await db.closeForTesting();
  });

  for (final step in [0, 1, 2, 4]) {
    test('R21 rejection at step $step retires all prefilled segments', () async {
      final lead = Completer<void>();
      reject = step;
      await queue.playText(three, leadIn: lead.future);
      await third.future.timeout(const Duration(seconds: 5));
      final idle = queue.waitUntilIdle();
      lead.complete();
      await idle.timeout(const Duration(seconds: 5));
      expect(queue.state.running, isFalse);
      expect(queue.state.pending, 0);
      expect(queue.playedAny, isFalse);
      expect(queue.playedAll, isFalse);
      expect(enqueued, step == 4 ? 3 : step);
      expect(calls.where((c) => c == 'beginAudioStream'), hasLength(1));
      expect(await db.getSetting(errorKey), contains('tts_playback_not_accepted'));
      reject = -1;
      await queue.playText('下一句。');
      await queue.waitUntilIdle();
      expect(queue.playedAll, isTrue);
      expect(await db.getSetting(errorKey), '');
    });
  }

  for (final strict in [false, true]) {
    test('R21 a partial utterance only counts as a partial delivery (strict $strict)', () async {
      failure = 'test_synthesis_failure';
      expect(await service.speak(three, manual: true, requireComplete: strict), !strict);
      expect(generated, 3);
      expect(enqueued, 2);
      expect(await db.getSetting(errorKey), contains('test_synthesis_failure'));
    });
  }

  test('R21 silent or vibrate prevents automatic speech and preview before frontend work', () async {
    silent = true;
    expect(await service.speak(three), isFalse);
    expect(await service.preview(three), isFalse);
    expect(await service.isSilentOrVibrate(), isTrue);
    expect(calls, isNot(contains('status')));
    expect(calls, isNot(contains('prepareLanguage')));
    expect(generated, 0);
    expect(await db.getSetting(errorKey), 'prior');
    silent = false;
    expect(await service.speak(three, requireComplete: true), isTrue);
    expect(enqueued, 3);
  });

  for (final interrupted in [false, true]) {
    test('R21 ignore old synthesis after replacement or stop ($interrupted)', () async {
      hold = Completer<void>();
      failure = 'late_failure';
      final old = await service.openPlaybackSession(qForm: false);
      final pending = old.generatePrepared('旧录音');
      await first.future;
      if (interrupted) {
        await old.stop();
      } else {
        await TtsService(db: db).openPlaybackSession(qForm: false);
      }
      await db.setSetting(errorKey, 'newer');
      hold!.complete();
      expect(await pending, isNull);
      expect(await db.getSetting(errorKey), 'newer');
    });
  }

  test('R21 a stale native owner is not a synthesis error', () async {
    failure = 'stale_playback_owner';
    expect(await service.preview('旧录音'), isFalse);
    expect(await db.getSetting(errorKey), 'prior');
  });

  test('R21 a stream with only empty results closes when input ends', () async {
    silent = true;
    final drained = Completer<void>();
    final watched = TtsPlaybackQueue(service: service, onStateChanged: (state) {
      if (calls.contains('isSilentOrVibrate') && !drained.isCompleted) drained.complete();
    });
    await watched.beginStream(manual: true);
    watched.addStructuredUnit('第一段。', role: TtsSpeechRole.dialogue);
    await drained.future.timeout(const Duration(seconds: 5));
    watched.endStream();
    await watched.waitUntilIdle().timeout(const Duration(seconds: 5));
    expect(watched.playedAny, isFalse);
    expect(watched.state.running, isFalse);
    expect(generated, 0);
  });

  test('R21 only an active draft can move its playback controls', () async {
    final draft = queue.createIntent(ownerId: 'draft');
    await queue.beginStream(manual: true, ownerId: 'draft', intent: draft);
    queue.bindCommittedOwner(draft, 'committed');
    expect(queue.state.ownerId, 'committed');
    final newer = queue.createIntent(ownerId: 'newer');
    await queue.beginStream(manual: true, ownerId: 'newer', intent: newer);
    queue.bindCommittedOwner(draft, 'outdated');
    expect(queue.state.ownerId, 'newer');
    queue.endStream();
    await queue.waitUntilIdle();
    queue.bindCommittedOwner(newer, 'too-late');
    expect(queue.state.running, isFalse);
  });
}
