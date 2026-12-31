import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/final_reply_route.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/core/ai/message_language_variant_service.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_archive_worker.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_scene_advance.dart';
import 'package:ai_companion_localfirst/core/models/chat_language_variant.dart';
import 'package:ai_companion_localfirst/core/models/chat_segment.dart';
import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_controller.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_repository.dart';
import 'package:ai_companion_localfirst/core/models/immersive_room.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _barrierTimeout = Duration(seconds: 10);

/// A failed or prematurely completed operation cannot leave the test waiting
/// for a signal it will never emit. Errors from either future still fail the test.
Future<void> _waitForBarrier(
    Future<void> signal, Future<void> operation, String phase) async {
  await Future.any<void>([
    signal,
    operation.then<void>((_) {
      throw StateError('$phase: operation completed before reaching the barrier');
    }),
  ]).timeout(_barrierTimeout);
}

/// Call only after releasing the gate, including from finally. Observe both
/// futures together so one failure cannot skip cleanup of the other operation.
/// A secondary cleanup error must not replace an already propagating body error.
Future<void> _settleBarrierOperations(Future<void> operation,
    {Future<void>? blocker, bool preservePrimaryError = false}) async {
  try {
    await Future.wait<void>([
      if (blocker != null) blocker,
      operation,
    ]).timeout(_barrierTimeout);
  } catch (_) {
    if (!preservePrimaryError) rethrow;
  }
}

class _ReplyClient extends DeepSeekClient {
  _ReplyClient({this.truncate = false, this.fail = false});
  final bool fail;
  final prompts = <List<Map<String, Object?>>>[];
  final bool truncate;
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
    prompts.add([...messages]);
    if (fail) throw StateError('controlled failure before first token');
    yield const DeepSeekDelta(content: '她轻轻点头。');
    if (!truncate) yield const DeepSeekDelta(done: true, finishReason: 'stop');
  }
}

/// Keeps production repository admission/SQLite writes. Only operation timing
/// is controlled; no success result, ownership decision or transaction is faked.
class _ObservedRepository extends ImmersiveRoomRepository {
  _ObservedRepository(super.db, {super.beforeAssistantCommit, super.beforeDraftCommit});
  Future<void> Function()? beforeSubmission;
  Future<void> Function()? afterCommit;
  Future<void> Function()? beforeDraftSubmission;
  final draftSubmitted = Completer<void>();
  final submitted = Completer<void>();
  @override
  Future<ImmersiveMessage> addAssistantReply({
    required String roomId, required ImmersiveMessage sourceUser,
    required GenerationCancellationToken cancellation, required BrainWorkFence workFence,
    required String content,
    String reasoningContent = '', String formContextJson = '', String? expectedDraft,
    String? replacingAssistantId, Map<String, Object?>? modelRoute,
  }) async {
    await beforeSubmission?.call();
    final pending = super.addAssistantReply(roomId: roomId, sourceUser: sourceUser,
      cancellation: cancellation, workFence: workFence, content: content, reasoningContent: reasoningContent,
      formContextJson: formContextJson, expectedDraft: expectedDraft,
      replacingAssistantId: replacingAssistantId, modelRoute: modelRoute);
    submitted.complete();
    final message = await pending;
    await afterCommit?.call();
    return message;
  }
  @override
  Future<void> saveIncompleteReply({required String roomId,
    required ImmersiveMessage sourceUser, required GenerationCancellationToken cancellation,
    required BrainWorkFence workFence, required String rawDraft}) async {
    await beforeDraftSubmission?.call();
    final pending = super.saveIncompleteReply(roomId: roomId, sourceUser: sourceUser,
      cancellation: cancellation, workFence: workFence, rawDraft: rawDraft);
    draftSubmitted.complete();
    await pending;
  }

}

/// Observes the real nested controller calls after the delegate returns but
/// before the owning regenerateLatestReply finally can run.
class _DelegationObservedController extends ImmersiveRoomController {
  _DelegationObservedController({required super.roomId, required super.db,
    required super.client, this.forceEarlyReturn = false});
  final bool forceEarlyReturn;
  String? leaseAtDelegateReturn;
  bool? acquiredBetweenOwners;
  @override
  Future<void> regenerateIncompleteReply({bool leaseAlreadyHeld = false}) async {
    if (forceEarlyReturn) FlutterSecureStorage.setMockInitialValues({});
    await super.regenerateIncompleteReply(leaseAlreadyHeld: leaseAlreadyHeld);
    leaseAtDelegateReturn = await db.getSetting('immersive_room_lease');
    acquiredBetweenOwners = await db.tryAcquireLocalLease('immersive_room_lease');
  }
}

class _DelayedTranslation implements MessageLanguageVariantGateway {
  final started = Completer<void>();
  final resume = Completer<void>();
  @override
  Future<List<ChatSegment>> translate({
    required DeepSeekModelProfile model, required String apiKey, required String endpoint,
    required List<ChatSegment> source, required ChatLanguage target,
  }) async {
    started.complete();
    await resume.future.timeout(_barrierTimeout);
    return [for (final segment in source) ChatSegment(kind: segment.kind, text: 'This is the old text.')];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ImmersiveRoomRepository repository;
  late ImmersiveRoom room;
  final controllers = <ImmersiveRoomController>[];
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({'deepseek_api_key': 'fixture-key'});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    await db.setSetting('tts_enabled', '0');
    repository = ImmersiveRoomRepository(db);
    room = await repository.createRoom(title: 'Stop 事务测试', openingScene: '', inheritCurrentChat: false);
    await repository.setNsfwManualOverride(room.id, false);
  });
  tearDown(() async {
    for (final controller in controllers) { controller.dispose(); }
    controllers.clear();
    await db.closeForTesting();
    FlutterSecureStorage.setMockInitialValues({});
  });
  String draftKey() => 'immersive_pending_reply_${Uri.encodeComponent(room.id)}';
  Future<void> roomMarker() async {
    await (await db.database).update('immersive_rooms', {'updated_at': 42},
      where: 'id = ?', whereArgs: [room.id]);
  }
  Future<ImmersiveMessage> seedDraft({bool withSource = true}) async {
    final user = await repository.addMessage(roomId: room.id, role: 'user', content: '原始请求');
    await db.setSetting(draftKey(), jsonEncode({
      'room_id': room.id, 'user_message_id': user.id, 'content': '可见截断草稿。',
      'reasoning': '', 'created_at': 5,
      if (withSource) 'source_user': {
        'id': user.id, 'room_id': user.roomId, 'role': 'user', 'content': user.content,
        'reasoning_content': user.reasoningContent, 'form_context_json': user.formContextJson,
        'created_at': user.createdAt.millisecondsSinceEpoch,
      },
    }));
    return user;
  }
  Future<ImmersiveRoomController> controllerFor(_ObservedRepository observed,
      {bool truncate = false}) async {
    final controller = ImmersiveRoomController(roomId: room.id, db: db,
      client: _ReplyClient(truncate: truncate), roomRepository: observed);
    controllers.add(controller);
    await controller.initialize();
    return controller;
  }
  Future<void> start(ImmersiveRoomController controller, String path) => switch (path) {
    'send' => controller.send('新的用户请求'),
    'regenerate' => controller.regenerateIncompleteReply(),
    'regenerateLatest' => controller.regenerateLatestReply(controller.messages.last),
    _ => controller.confirmIncompleteReply(),
  };
  Future<void> seedExisting(String path) async {
    if (path == 'send') return;
    if (path != 'regenerateLatest') {
      await seedDraft();
      return;
    }
    final user = await repository.addMessage(roomId: room.id, role: 'user', content: '已完成回复的用户请求');
    final assistant = await repository.addMessage(roomId: room.id, role: 'assistant', content: '即将被重新生成的回复。');
    final sql = await db.database;
    // Explicit chronology avoids timestamp ties in the legacy regeneration query.
    await sql.update('immersive_messages', {'created_at': 2}, where: 'id = ?', whereArgs: [user.id]);
    await sql.update('immersive_messages', {'created_at': 3}, where: 'id = ?', whereArgs: [assistant.id]);
  }

  Future<ImmersiveRoomController> setupRoom(_ReplyClient client,
      {MessageLanguageVariantGateway? gateway}) async {
    final controller = ImmersiveRoomController(roomId: room.id, db: db,
        client: client, languageVariantGateway: gateway);
    controllers.add(controller);
    await controller.initialize();
    return controller;
  }

  for (final advance in [false, true]) {
    test('R09 room replay keeps event provenance and omits the old answer: $advance', () async {
      final client = _ReplyClient();
      final controller = await setupRoom(client);
      var accepted = 0;
      if (advance) {
        await controller.advanceScene();
      } else {
        await controller.send('请继续。', onAccepted: () => accepted++);
      }
      expect(accepted, advance ? 0 : 1);
      final before = await repository.messagesForRoom(room.id);
      expect(before, hasLength(2), reason: controller.error);
      final old = before.last;
      final model = 'immersive_message_model_v1:${room.id}:${old.id}';
      expect(await db.getSetting(model), isNotEmpty);
      await repository.setNsfwManualOverride(room.id, false);
      await controller.regenerateLatestReply(old);
      final after = await repository.messagesForRoom(room.id);
      expect(after, hasLength(2), reason: controller.error);
      expect(after.first.id, before.first.id);
      expect(after.last.id, isNot(old.id), reason: controller.error);
      expect(await db.getSetting(model), isNull);
      expect(client.prompts, hasLength(2));
      for (final prompt in client.prompts) {
        expect(prompt.last['content'], advance ? ImmersiveSceneAdvance.instruction : '请继续。');
        expect(prompt.any((item) => item['role'] == 'assistant' &&
            item['content'].toString().contains(old.content)), isFalse);
      }
      for (final transcript in [ImmersiveArchiveWorker.transcript(after),
          ...ImmersiveArchiveWorker.transcriptBatches(after)]) {
        expect(transcript.contains('界面操作'), advance);
        expect(transcript.contains('用户输入'), !advance);
      }
    });
  }

  test('R10.5 failed regeneration keeps the question only and retires the original art, translation and model', () async {
    await seedExisting('regenerateLatest');
    final original = (await repository.messagesForRoom(room.id)).last;
    final keys = [
      '${ImmersiveRoomRepository.artPrefix(room.id)}${original.id}:1',
      '${ImmersiveRoomRepository.mediaPrefix(room.id)}${original.id}:1',
      'immersive_message_model_v1:${room.id}:${original.id}',
    ];
    for (final key in keys) { await db.setSetting(key, '{}'); }
    await (await db.database).update('immersive_messages', {'en_content': 'Original answer.'},
        where: 'id = ?', whereArgs: [original.id]);
    final client = _ReplyClient(fail: true);
    final controller = await setupRoom(client);
    List<String>? visibleAtStart;
    controller.addListener(() {
      if (controller.sending && client.prompts.isEmpty) {
        visibleAtStart ??= controller.messages.map((m) => m.id).toList();
      }
    });
    await controller.regenerateLatestReply(controller.messages.last);
    expect(client.prompts, isNotEmpty);
    expect(controller.error, isNotNull);
    expect(controller.canSubmit, isTrue);
    expect(controller.incompleteReplyDraft, isNull);
    final saved = await repository.messagesForRoom(room.id);
    expect(saved.single.isUser, isTrue);
    expect(visibleAtStart, [saved.single.id]);
    expect(controller.messages.single.id, saved.single.id);
    expect(await repository.messageById(original.id), isNull);
    for (final key in keys) { expect(await db.getSetting(key), isNull); }
    expect(await repository.interruptionsForRoom(room.id), isEmpty);
  });

  test('R10.5 only the new truncated reply is confirmable after reopen', () async {
    await seedExisting('regenerateLatest');
    final controller = await setupRoom(_ReplyClient(truncate: true));
    final prior = controller.messages.last;
    await controller.regenerateLatestReply(prior);
    expect(controller.incompleteReplyDraft, isNotNull, reason: controller.error);
    expect(await repository.messageById(prior.id), isNull);
    expect((jsonDecode((await db.getSetting(draftKey()))!) as Map).containsKey('replaces'), isFalse);
    final reopened = await setupRoom(_ReplyClient());
    expect(reopened.canSubmit, isFalse);
    var accepted = false;
    await reopened.send('不能丢的输入', onAccepted: () { accepted = true; });
    expect(accepted, isFalse);
    expect((await repository.messagesForRoom(room.id)).single.isUser, isTrue);
    await reopened.confirmIncompleteReply();
    expect(await repository.messageById(prior.id), isNull, reason: reopened.error);
    final messages = await repository.messagesForRoom(room.id);
    expect(messages.where((m) => m.isAssistant).single.content, '她轻轻点头。');
    expect(reopened.canSubmit, isTrue);
  });

  Future<ImmersiveMessage> seedLegacyReplacement() async {
    await seedExisting('regenerateLatest');
    final pair = await repository.messagesForRoom(room.id);
    final user = pair.first;
    await db.setSetting(draftKey(), jsonEncode({
      'room_id': room.id, 'user_message_id': user.id, 'content': '升级前的截断稿。',
      'replaces': pair.last.id, 'created_at': 5,
      'source_user': {
        'id': user.id, 'room_id': user.roomId, 'role': 'user', 'content': user.content,
        'reasoning_content': user.reasoningContent, 'form_context_json': user.formContextJson,
        'created_at': user.createdAt.millisecondsSinceEpoch,
      },
    }));
    return pair.last;
  }

  for (final confirm in [false, true]) {
    test('R10.5 +615 replacement draft remains actionable after upgrade: confirm=$confirm', () async {
      final old = await seedLegacyReplacement();
      final client = _ReplyClient();
      final controller = await setupRoom(client);
      expect(controller.incompleteReplyDraft, isNotNull);
      if (confirm) {
        await controller.confirmIncompleteReply();
      } else {
        await controller.regenerateIncompleteReply();
      }
      expect(await repository.messageById(old.id), isNull, reason: controller.error);
      expect((await repository.messagesForRoom(room.id)).last.content,
          confirm ? '升级前的截断稿。' : '她轻轻点头。');
      expect(client.prompts, hasLength(confirm ? 0 : 1));
      expect(await db.getSetting(draftKey()), '');
      expect(controller.canSubmit, isTrue);
    });
  }

  for (final change in ['newDraft', 'changedUser', 'missingOriginal', 'restore', 'summarized']) {
    test('R10.5 a stale redo cannot retire a different reply or pending draft: $change', () async {
      final old = await seedLegacyReplacement();
      final client = _ReplyClient();
      final first = await setupRoom(client);
      final draft = first.incompleteReplyDraft!;
      final sql = await db.database;
      if (change == 'newDraft') {
        final row = jsonDecode((await db.getSetting(draftKey()))!) as Map;
        row['content'] = '同一条消息的新截断稿';
        await db.setSetting(draftKey(), jsonEncode(row));
      } else if (change == 'changedUser') {
        await sql.update('immersive_messages', {'content': '已修改'},
            where: "room_id = ? AND role = 'user'", whereArgs: [room.id]);
      } else if (change == 'missingOriginal') {
        await sql.delete('immersive_messages', where: 'id = ?', whereArgs: [old.id]);
      } else if (change == 'summarized') {
        await sql.update('immersive_rooms', {'summarized_message_count': 2},
            where: 'id = ?', whereArgs: [room.id]);
      } else {
        await db.setSetting('runtime_state_epoch_v1', 'after-restore');
      }
      final raw = await db.getSetting(draftKey());
      await first.regenerateIncompleteReply();
      expect(client.prompts, isEmpty);
      expect(await db.getSetting(draftKey()), raw);
      expect(first.incompleteReplyDraft, same(draft));
      if (change != 'missingOriginal') expect(await repository.messageById(old.id), isNotNull);
    });
  }

  test('R09 another room surface cannot submit over a pending draft', () async {
    final controller = await setupRoom(_ReplyClient());
    final user = await seedDraft();
    bool accepted = false;
    await controller.send('待发文字', onAccepted: () { accepted = true; });
    expect(accepted, isFalse);
    expect((await repository.messagesForRoom(room.id)).single.id, user.id);
    expect(await db.getSetting(draftKey()), isNotEmpty);
  });

  for (final mode in ['stop', 'confirm', 'redo', 'newDraft', 'external', 'current']) {
    test('R09 late draft translation respects playback and source: $mode', () async {
      await seedDraft();
      final gateway = _DelayedTranslation();
      final controller = await setupRoom(_ReplyClient(truncate: mode == 'newDraft'), gateway: gateway);
      final original = controller.incompleteReplyDraft!;
      final reading = controller.speakMessage(original, language: ChatLanguage.english);
      await _waitForBarrier(gateway.started.future, reading, 'translation');
      if (mode == 'current') {
        // Stop once the eligible translation is projected, before real audio.
        void stopAfterProjection() {
          if (controller.incompleteReplyDraft?.languageVariants.containsKey(ChatLanguage.english) == true) {
            controller.removeListener(stopAfterProjection);
            unawaited(controller.stopSpeech());
          }
        }
        controller.addListener(stopAfterProjection);
      } else if (mode == 'external') {
        await db.setSetting(draftKey(), 'another draft now owns this row');
      } else if (mode == 'confirm') {
        await controller.confirmIncompleteReply();
      } else if (mode == 'redo' || mode == 'newDraft') {
        await controller.regenerateIncompleteReply();
      } else {
        await controller.stopSpeech();
      }
      gateway.resume.complete();
      await reading.timeout(_barrierTimeout);
      if (mode == 'current') {
        expect(controller.incompleteReplyDraft!.languageVariants[ChatLanguage.english], isNotNull);
      } else if (mode == 'stop' || mode == 'external') {
        expect(controller.incompleteReplyDraft, same(original));
      } else if (mode == 'newDraft') {
        expect(controller.incompleteReplyDraft!.id, original.id);
        expect(controller.incompleteReplyDraft!.content, '她轻轻点头。');
        await controller.confirmIncompleteReply();
        expect((await repository.messagesForRoom(room.id)).last.content, '她轻轻点头。');
      } else {
        expect(controller.incompleteReplyDraft, isNull, reason: controller.error);
        expect(controller.canSubmit, isTrue);
      }
    });
  }

  for (final path in ['send', 'regenerate', 'regenerateLatest', 'confirm']) {
    for (final cut in ['queued', 'afterWrites']) {
      test('$path: Stop at $cut rolls back assistant, room timestamp and draft consumption', () async {
        // An unrelated earlier accepted fact must survive this turn's Stop.
        final prior = await repository.addMessage(roomId: room.id, role: 'assistant', content: '已经发生的房间事实。');
        await (await db.database).update('immersive_messages', {'created_at': 1},
          where: 'id = ?', whereArgs: [prior.id]);
        await seedExisting(path);
        final before = await repository.messagesForRoom(room.id);
        final initialDraft = await db.getSetting(draftKey());
        final entered = Completer<void>();
        final release = Completer<void>();
        Future<void>? blocking;
        final observed = _ObservedRepository(db, beforeAssistantCommit: cut == 'afterWrites'
          ? (txn) async {
              final tentative = await txn.query('immersive_messages', where: "room_id = ? AND role = 'assistant'", whereArgs: [room.id]);
              expect(tentative, hasLength(2));
              if (path == 'confirm') {
                expect((await txn.query('settings', where: 'key = ?', whereArgs: [draftKey()])).single['value'], '');
              }
              entered.complete();
              await release.future.timeout(_barrierTimeout);
            }
          : null);
        observed.beforeSubmission = () async {
          if (cut == 'queued') {
            final sql = await db.database;
            blocking = sql.transaction((txn) async {
              await txn.update('immersive_rooms', {'updated_at': 42}, where: 'id = ?', whereArgs: [room.id]);
              entered.complete();
              await release.future.timeout(_barrierTimeout);
            });
            await _waitForBarrier(entered.future, blocking!, 'SQLite predecessor');
          } else {
            await roomMarker();
          }
        };
        final controller = await controllerFor(observed);
        final pending = start(controller, path);
        var bodyFailed = false;
        try {
          await _waitForBarrier(observed.submitted.future, pending, 'assistant submission');
          await _waitForBarrier(entered.future, pending, 'transaction writes');
          await controller.stop().timeout(_barrierTimeout); // synchronously signals; DB queue is still held
          release.complete();
          await _settleBarrierOperations(pending, blocker: blocking);
          final messages = await repository.messagesForRoom(room.id);
          expect(messages.where((message) => message.isAssistant).map((message) => message.id),
              [prior.id]);
          expect((await repository.roomById(room.id))!.updatedAt.millisecondsSinceEpoch, 42);
          if (path == 'regenerateLatest') {
            expect(messages.single.id, prior.id);
            final edit = (await repository.interruptionsForRoom(room.id)).single;
            expect(edit.sourceMessageId, before[1].id);
            expect(edit.userContent, before[1].content);
            expect(controller.interruptions.single.userContent, edit.userContent);
            expect(controller.messages.single.id, prior.id);
            expect(await db.getSetting(draftKey()), initialDraft);
          } else if (path == 'confirm') {
            expect(await db.getSetting(draftKey()), initialDraft);
            expect(controller.incompleteReplyDraft, isNotNull);
            expect(messages.where((message) => message.isUser), hasLength(1));
            expect(await repository.interruptionsForRoom(room.id), isEmpty);
          } else {
            expect(messages.where((message) => message.isUser), isEmpty);
            expect(await repository.interruptionsForRoom(room.id), hasLength(1));
            expect(await db.getSetting(draftKey()) ?? '', '');
          }
          expect(controller.error, isNull);
        } catch (_) {
          bodyFailed = true;
          rethrow;
        } finally {
          if (!release.isCompleted) release.complete();
          await _settleBarrierOperations(pending, blocker: blocking,
            preservePrimaryError: bodyFailed);
        }
      });
    }
    test('$path: a committed reply survives Stop before the controller receives it', () async {
      await seedExisting(path);
      final committed = Completer<void>();
      final release = Completer<void>();
      final observed = _ObservedRepository(db)..afterCommit = () async {
        committed.complete();
        await release.future.timeout(_barrierTimeout);
      };
      final controller = await controllerFor(observed);
      final pending = start(controller, path);
      var bodyFailed = false;
      try {
        await _waitForBarrier(committed.future, pending, 'assistant committed');
        await controller.stop().timeout(_barrierTimeout);
        release.complete();
        await _settleBarrierOperations(pending);
        final messages = await repository.messagesForRoom(room.id);
        expect(messages.where((message) => message.isUser), hasLength(1));
        expect(messages.where((message) => message.isAssistant), hasLength(1));
        expect(await repository.interruptionsForRoom(room.id), isEmpty);
        expect(await db.getSetting(draftKey()) ?? '', '');
        expect(controller.error, isNull);
      } catch (_) {
        bodyFailed = true;
        rethrow;
      } finally {
        if (!release.isCompleted) release.complete();
        await _settleBarrierOperations(pending,
          preservePrimaryError: bodyFailed);
      }
    });
  }

  for (final change in ['sourceContent', 'sourceDeleted', 'endedRoom', 'restoredSameRoomId', 'draftReplaced']) {
    test('confirmation refuses $change after admission without half-consuming the draft', () async {
      final source = await seedDraft();
      final originalDraft = await db.getSetting(draftKey());
      final observed = _ObservedRepository(db)..beforeSubmission = () async {
        await roomMarker();
        final sql = await db.database;
        switch (change) {
          case 'sourceContent':
            await sql.update('immersive_messages', {'content': '改过的同 ID 来源'}, where: 'id = ?', whereArgs: [source.id]);
            break;
          case 'sourceDeleted':
            await sql.delete('immersive_messages', where: 'id = ?', whereArgs: [source.id]);
            break;
          case 'endedRoom':
            await sql.update('immersive_rooms', {'status': 'ended'}, where: 'id = ?', whereArgs: [room.id]);
            break;
          case 'restoredSameRoomId':
            // Same room/user rows are present, but restoration changed identity.
            await db.setSetting('runtime_state_epoch_v1', 'restored-epoch');
            break;
          case 'draftReplaced':
            await db.setSetting(draftKey(), 'new-draft-owned-by-another-operation');
            break;
        }
      };
      final controller = await controllerFor(observed);
      await controller.confirmIncompleteReply();
      expect((await repository.messagesForRoom(room.id)).where((message) => message.isAssistant), isEmpty);
      expect((await repository.roomById(room.id))!.updatedAt.millisecondsSinceEpoch, 42);
      expect(await db.getSetting(draftKey()), change == 'draftReplaced' ? 'new-draft-owned-by-another-operation' : originalDraft);
      expect(controller.incompleteReplyDraft, isNotNull);
      expect(controller.error, isNotNull);
    });
  }

  for (final earlyReturn in [false, true]) {
    test('latest regeneration ${earlyReturn ? 'early return' : 'completion'} retains its lease until the owning call returns', () async {
      await seedExisting('regenerateLatest');
      final controller = _DelegationObservedController(roomId: room.id, db: db,
        client: _ReplyClient(), forceEarlyReturn: earlyReturn);
      controllers.add(controller);
      await controller.initialize();
      await controller.regenerateLatestReply(controller.messages.last);
      expect(controller.leaseAtDelegateReturn, isNotNull);
      expect(controller.leaseAtDelegateReturn, isNot('0'));
      expect(controller.acquiredBetweenOwners, isFalse);
      expect(await db.getSetting('immersive_room_lease'), '0');
      expect(await db.tryAcquireLocalLease('immersive_room_lease'), isTrue);
      final nextFence = await db.captureBrainWorkFence(leaseKey: 'immersive_room_lease');
      expect(nextFence, isNotNull);
      expect(await nextFence!.matches(await db.database), isTrue);
      await db.releaseLocalLease('immersive_room_lease');
    });
  }

  for (final path in ['send', 'regenerate']) {
    for (final relay in [false, true]) {
      for (final cut in ['queued', 'afterWrites']) {
        test('$path ${relay ? 'relay' : 'internal'} truncated catch: late Stop at draft $cut cannot save a new confirmable reply', () async {
          if (path == 'regenerate') await seedDraft();
          await db.setSetting('immersive_model_source_v1', relay ? 'second' : 'first');
          FlutterSecureStorage.setMockInitialValues({
            'deepseek_api_key': 'fixture-key',
            if (relay) 'aiwangyou_final_reply_model': 'gemini-fixture',
            if (relay) 'chat_api_provider': 'aiwangyou_gemini',
            if (relay) 'aiwangyou_gemini_api_key': 'fixture-relay-key',
          });
          final entered = Completer<void>();
          final release = Completer<void>();
          Future<void>? blocking;
          final observed = _ObservedRepository(db, beforeDraftCommit: cut == 'afterWrites'
            ? (txn) async {
                expect((await txn.query('settings', where: 'key = ?', whereArgs: [draftKey()])).single['value'], isNotEmpty);
                entered.complete();
                await release.future.timeout(_barrierTimeout);
              }
            : null);
          observed.beforeDraftSubmission = () async {
            if (cut == 'queued') {
              blocking = (await db.database).transaction((txn) async {
                entered.complete();
                await release.future.timeout(_barrierTimeout);
              });
              await _waitForBarrier(entered.future, blocking!, 'SQLite predecessor');
            }
          };
          final controller = ImmersiveRoomController(roomId: room.id, db: db,
            client: _ReplyClient(truncate: true), roomRepository: observed);
          controllers.add(controller);
          await controller.initialize();
          final pending = start(controller, path);
          var bodyFailed = false;
          try {
            await _waitForBarrier(observed.draftSubmitted.future, pending, 'draft submission');
            await _waitForBarrier(entered.future, pending, 'transaction writes');
            await controller.stop().timeout(_barrierTimeout);
            release.complete();
            await _settleBarrierOperations(pending, blocker: blocking);
            expect(await db.getSetting(draftKey()) ?? '', '');
            expect(controller.incompleteReplyDraft, isNull);
            expect(await repository.messagesForRoom(room.id), isEmpty);
            expect(await repository.interruptionsForRoom(room.id), hasLength(1));
            expect(controller.error, isNull);
          } catch (_) {
            bodyFailed = true;
            rethrow;
          } finally {
            if (!release.isCompleted) release.complete();
            await _settleBarrierOperations(pending, blocker: blocking,
              preservePrimaryError: bodyFailed);
          }
        });
      }
    }
    for (final change in ['sourceContent', 'endedRoom', 'restoredSameRoomId']) {
      test('$path rejects $change without converting the rejected assistant into a draft', () async {
        if (path == 'regenerate') await seedDraft();
        final observed = _ObservedRepository(db)..beforeSubmission = () async {
          if (change == 'sourceContent') {
            await (await db.database).update('immersive_messages', {'content': '新来源'},
              where: "room_id = ? AND role = 'user'", whereArgs: [room.id]);
          } else if (change == 'endedRoom') {
            await (await db.database).update('immersive_rooms', {'status': 'ended'},
              where: 'id = ?', whereArgs: [room.id]);
          } else {
            await db.setSetting('runtime_state_epoch_v1', 'restored-epoch');
          }
        };
        final controller = await controllerFor(observed);
        await start(controller, path);
        expect((await repository.messagesForRoom(room.id)).where((message) => message.isAssistant), isEmpty);
        expect(await db.getSetting(draftKey()) ?? '', '');
        expect(controller.incompleteReplyDraft, isNull);
        expect(controller.error, isNotNull);
      });
    }
  }

  for (final path in ['send', 'regenerate']) {
    for (final phase in ['assistant', 'draft']) {
      for (final change in ['sourceContent', 'endedRoom', 'newUser', 'newAssistant']) {
        test('$path $phase: Stop cannot clean a $change source that changed ahead in the SQLite queue', () async {
          await seedExisting(path);
          final entered = Completer<void>();
          final release = Completer<void>();
          Future<void>? blocking;
          final observed = _ObservedRepository(db);
          var expectedMessages = <Map<String, Object?>>[];
          Future<void> holdChangedSource() async {
            blocking = (await db.database).transaction((txn) async {
              if (change == 'sourceContent') {
                await txn.update('immersive_messages', {'content': '同 ID 的新来源'},
                  where: "room_id = ? AND role = 'user'", whereArgs: [room.id]);
              } else if (change == 'endedRoom') {
                await txn.update('immersive_rooms', {'status': 'ended'},
                  where: 'id = ?', whereArgs: [room.id]);
              } else {
                await txn.insert('immersive_messages', {
                  'id': 'independent-next-message', 'room_id': room.id,
                  'role': change == 'newUser' ? 'user' : 'assistant',
                  'content': '后来独立落地的消息，不属于旧生成任务',
                  'created_at': DateTime.now().millisecondsSinceEpoch + 1000,
                });
              }
              await txn.update('immersive_rooms', {'updated_at': 42},
                where: 'id = ?', whereArgs: [room.id]);
              expectedMessages = await txn.query('immersive_messages',
                where: 'room_id = ?', whereArgs: [room.id], orderBy: 'id ASC');
              entered.complete();
              await release.future.timeout(_barrierTimeout);
            });
            await _waitForBarrier(entered.future, blocking!, 'SQLite predecessor');
          }
          if (phase == 'assistant') {
            observed.beforeSubmission = holdChangedSource;
          } else {
            observed.beforeDraftSubmission = holdChangedSource;
          }
          final controller = await controllerFor(observed, truncate: phase == 'draft');
          final pending = start(controller, path);
          var bodyFailed = false;
          try {
            await _waitForBarrier(
              phase == 'assistant' ? observed.submitted.future : observed.draftSubmitted.future,
              pending, '$phase submission');
            await controller.stop().timeout(_barrierTimeout);
            release.complete();
            await _settleBarrierOperations(pending, blocker: blocking);
            expect(await (await db.database).query('immersive_messages',
              where: 'room_id = ?', whereArgs: [room.id], orderBy: 'id ASC'), expectedMessages);
            expect(await repository.interruptionsForRoom(room.id), isEmpty);
            expect((await repository.roomById(room.id))!.updatedAt.millisecondsSinceEpoch, 42);
            expect(await db.getSetting(draftKey()) ?? '', '');
            expect(controller.incompleteReplyDraft, isNull);
            expect(controller.error, isNotNull);
          } catch (_) {
            bodyFailed = true;
            rethrow;
          } finally {
            if (!release.isCompleted) release.complete();
            await _settleBarrierOperations(pending, blocker: blocking,
              preservePrimaryError: bodyFailed);
          }
        });
      }
    }
  }

  for (final path in ['send', 'regenerate', 'confirm']) {
    for (final phase in ['assistant', if (path != 'confirm') 'draft']) {
      for (final change in ['replaced', 'expired']) {
        test('$path $phase rejects a $change lease while queued without touching its source or consuming a draft', () async {
          await seedExisting(path);
          final initialDraft = await db.getSetting(draftKey());
          final entered = Completer<void>();
          final release = Completer<void>();
          Future<void>? blocking;
          final observed = _ObservedRepository(db);
          Future<void> holdChangedLease() async {
            blocking = (await db.database).transaction((txn) async {
              final held = await BrainWorkFence.value(txn, 'immersive_room_lease');
              final replacement = change == 'expired'
                  ? '${held.substring(0, held.lastIndexOf('|'))}|1'
                  : 'different-owner|${DateTime.now().millisecondsSinceEpoch + 600000}';
              await txn.update('settings', {'value': replacement},
                where: 'key = ?', whereArgs: ['immersive_room_lease']);
              await txn.update('immersive_rooms', {'updated_at': 42},
                where: 'id = ?', whereArgs: [room.id]);
              entered.complete();
              await release.future.timeout(_barrierTimeout);
            });
            await _waitForBarrier(entered.future, blocking!, 'SQLite predecessor');
          }
          if (phase == 'assistant') {
            observed.beforeSubmission = holdChangedLease;
          } else {
            observed.beforeDraftSubmission = holdChangedLease;
          }
          final controller = await controllerFor(observed, truncate: phase == 'draft');
          final pending = start(controller, path);
          var bodyFailed = false;
          try {
            await _waitForBarrier(
              phase == 'assistant' ? observed.submitted.future : observed.draftSubmitted.future,
              pending, '$phase submission');
            release.complete();
            await _settleBarrierOperations(pending, blocker: blocking);
            final messages = await repository.messagesForRoom(room.id);
            expect(messages.where((message) => message.isUser), hasLength(1));
            expect(messages.where((message) => message.isAssistant), isEmpty);
            expect(await repository.interruptionsForRoom(room.id), isEmpty);
            expect((await repository.roomById(room.id))!.updatedAt.millisecondsSinceEpoch, 42);
            expect(await db.getSetting(draftKey()) ?? '', path == 'confirm' ? initialDraft : '');
            expect(controller.incompleteReplyDraft, path == 'confirm' ? isNotNull : isNull);
            expect(controller.error, isNotNull);
          } catch (_) {
            bodyFailed = true;
            rethrow;
          } finally {
            if (!release.isCompleted) release.complete();
            await _settleBarrierOperations(pending, blocker: blocking,
              preservePrimaryError: bodyFailed);
          }
        });
      }
    }
  }

  test('new truncated draft persists its original source across reopen, not a fresh edited user', () async {
    final generating = ImmersiveRoomController(roomId: room.id, db: db, client: _ReplyClient(truncate: true));
    controllers.add(generating);
    await generating.initialize();
    await generating.send('原请求');
    final raw = (await db.getSetting(draftKey()))!;
    final saved = jsonDecode(raw) as Map;
    final source = saved['source_user'] as Map;
    expect(source['content'], '原请求');
    await (await db.database).update('immersive_messages', {'content': '后来改写'},
      where: 'id = ?', whereArgs: [source['id']]);
    final reopened = await controllerFor(_ObservedRepository(db));
    await reopened.confirmIncompleteReply();
    expect((await repository.messagesForRoom(room.id)).where((message) => message.isAssistant), isEmpty);
    expect(await db.getSetting(draftKey()), raw);
    expect(reopened.error, isNotNull);
  });

  test('legacy visible draft confirmation captures only the source at load time', () async {
    final source = await seedDraft(withSource: false);
    await (await db.database).update('immersive_messages', {'content': '载入前的当前内容'},
      where: 'id = ?', whereArgs: [source.id]);
    final controller = await controllerFor(_ObservedRepository(db));
    await controller.confirmIncompleteReply();
    expect(controller.error, isNull);
    expect((await repository.messagesForRoom(room.id)).last.content, '可见截断草稿。');
    expect(await db.getSetting(draftKey()), '');
  });
}
