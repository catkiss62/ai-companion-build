import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/database/brain_work_fence.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/platform/background_chat_command_server.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request.dart';
import 'package:ai_companion_localfirst/widgets/immersive_lobby_controls.dart';

class _Chat extends ChatController {
  _Chat(AppDatabase db) : super(db: db, externalRecoveryOrchestrator: true);
  @override Future<void> initialize() async {}
}

class _DurableAccept extends _Chat {
  _DurableAccept(super.db);
  final generation = Completer<void>();
  Future<void> Function()? beforeCommit;
  @override Future<bool> sendText(String raw, {String? requestedMessageId,
      NotificationReplyTarget? notificationTarget,
      dynamic userStickerPack, dynamic userSticker, dynamic workContext, SingingRequest? singingRequest,
      void Function()? onAccepted, bool Function()? submissionCancelled}) async {
    await beforeCommit?.call();
    await db.createGenerationTurn(notificationTarget: notificationTarget,
      user: ChatMessage(id: requestedMessageId!, role: 'user',
      content: raw, createdAt: DateTime.now()), assistantMessageId: 'accepted-assistant',
      model: 'deepseek-v4-flash', reasoningEffort: 'high');
    sending = true;
    onAccepted?.call();
    await generation.future;
    sending = false;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('ai_companion/background_commands');
  const codec = StandardMethodCodec();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<Map> send(String id) async {
    final reply = Completer<Map>();
    await messenger.handlePlatformMessage(channel.name,
      codec.encodeMethodCall(MethodCall('sendMessage', {'text': '消息', 'request_id': id})),
      (ByteData? bytes) { reply.complete(codec.decodeEnvelope(bytes!) as Map); });
    return reply.future;
  }

  test('bridge acknowledges the durable turn while full reply remains unfinished', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    final chat = _DurableAccept(db);
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), (_) async => null);
    try {
      BackgroundChatCommandServer(db: db, controller: chat).start();
      final result = await send('accepted-early').timeout(const Duration(seconds: 2));
      expect(result['accepted'], true);
      expect(chat.generation.isCompleted, false);
      expect(await db.messageById('accepted-early'), isNotNull);
      expect((await (await db.database).query('generation_jobs')), hasLength(1));
    } finally {
      chat.generation.complete();
      await Future<void>.delayed(Duration.zero);
      channel.setMethodCallHandler(null);
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), null);
      chat.dispose(); await db.closeForTesting();
    }
  });

  for (final scenario in ['busy_reject', 'existing_idle', 'existing_busy']) {
    final busy = scenario != 'existing_idle';
    final exists = scenario != 'busy_reject';
    test('native bridge reports actual acceptance and stable identity; scenario=$scenario', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final chat = _Chat(db);
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), (_) async => null);
      try {
        if (busy) {
          chat.sending = true;
        }
        if (exists) {
          await db.createGenerationTurn(user: ChatMessage(id: 'stable', role: 'user',
            content: '消息', createdAt: DateTime.now()), assistantMessageId: 'a',
            model: 'deepseek-flash', reasoningEffort: 'high');
        }
        BackgroundChatCommandServer(db: db, controller: chat).start();
        final result = await send('stable');
        expect(result['accepted'], exists);
        expect(result['ok'], exists);
        expect(result['request_id'], 'stable');
        expect(result['generation_active'], true);
        if (!exists) expect(result['error'], isNotEmpty);
        final rows = await (await db.database).query('generation_jobs');
        expect(rows.length, exists ? 1 : 0);
        if (exists) {
          expect((await send('stable'))['accepted'], true);
          expect((await (await db.database).query('generation_jobs')).length, 1);
        }
      } finally {
        channel.setMethodCallHandler(null);
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), null);
        chat.dispose();
        await db.closeForTesting();
      }
    });
  }
  Future<NotificationReplyTarget> issue(AppDatabase db) async {
    await db.insertMessage(ChatMessage(id: 'original', role: 'assistant',
        content: '唯一虚构通知', createdAt: DateTime.now()));
    final scope = (await db.notificationReplyScope('original'))!;
    expect(scope, matches(RegExp(r'^[0-9a-f]{64}$')));
    return (messageId: 'original', scope: scope);
  }

  Future<Map> inline(NotificationReplyTarget? target, {String id = 'inline'}) async {
    final response = Completer<Map>();
    await messenger.handlePlatformMessage(channel.name,
      codec.encodeMethodCall(MethodCall('notificationReply', {
        'text': '通知回复', 'replyId': id,
        if (target != null) ...{'sourceMessageId': target.messageId, 'replyScope': target.scope},
      })),
      (ByteData? bytes) => response.complete(codec.decodeEnvelope(bytes!) as Map));
    return response.future;
  }

  test('R04 bound notification survives freeze and restart but cannot follow a restore', () async {
    final folder = await Directory.systemTemp.createTemp('inline-reply-');
    final path = '${folder.path}/inline.db';
    final first = await AppDatabase.createForTesting(databaseFactoryFfi, path: path);
    addTearDown(() => folder.delete(recursive: true));
    final target = await issue(first);
    final origin = (await first.captureBrainWorkFence())!;
    final freeze = await first.acquireTransferFreeze(purpose: 'backup_export');
    expect(await first.notificationReplyScope(target.messageId), target.scope);
    expect(await first.releaseTransferFreeze(freeze), isTrue);
    await first.closeForTesting();
    final db = await AppDatabase.createForTesting(databaseFactoryFfi, path: path, reopenExisting: true);
    addTearDown(db.closeForTesting);
    expect(await db.notificationReplyScope(target.messageId, origin: origin), target.scope);
    const system = MethodChannel('ai_companion/system');
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(system, (call) async { calls.add(call); return null; });
    addTearDown(() => messenger.setMockMethodCallHandler(system, null));
    Future<void> post() async => AndroidBridge.instance.postCompanionNotification(
      title: '测试', body: '合成通知', messageId: target.messageId,
      replyScope: await db.notificationReplyScope(target.messageId, origin: origin),
    );
    await post();
    expect(calls.single.arguments['replyScope'], target.scope);
    expect(calls.single.arguments['messageId'], target.messageId);
    await db.setSetting('runtime_state_epoch_v1', 'new-install');
    await post();
    expect(calls, hasLength(1));
    expect(await db.notificationReplyScope(target.messageId), isNot(target.scope));
  });

  for (final changed in ['runtime_state_epoch_v1', 'state_lineage_id', 'state_generation',
      'conversation_context_reset_count', 'conversation_context_reset_at', 'delete', 'edit']) {
    test('R04 changed $changed retires retry and final user/job insert', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final chat = _Chat(db)..analyzingImage = true;
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      try {
        final target = await issue(db);
        BackgroundChatCommandServer(db: db, controller: chat).start();
        final busy = await inline(target);
        expect(busy['accepted'], isFalse);
        expect(busy['retired'], isNot(true));
        final sql = await db.database;
        if (changed == 'delete') {
          await sql.delete('messages', where: 'id = ?', whereArgs: [target.messageId]);
        } else if (changed == 'edit') {
          await sql.rawUpdate('UPDATE messages SET source_revision=source_revision+1 WHERE id=?',
              [target.messageId]);
        } else {
          await db.setSetting(changed, '3141592653589');
        }
        expect((await inline(target))['retired'], isTrue);
        await expectLater(db.createGenerationTurn(
          notificationTarget: target, user: ChatMessage(id: 'inline', role: 'user',
            content: '通知回复', createdAt: DateTime.now()), assistantMessageId: 'answer',
          model: 'test', reasoningEffort: 'high'), throwsA(isA<BrainWorkInvalidated>()));
        expect(await db.messageById('inline'), isNull);
        expect(await sql.query('generation_jobs'), isEmpty);
      } finally {
        channel.setMethodCallHandler(null);
        messenger.setMockMethodCallHandler(channel, null);
        chat.dispose();
        await db.closeForTesting();
      }
    });
  }

  for (final race in [false, true]) {
    test('R04 legacy, wrong source and concurrent restore stay out of the new chat; race=$race', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final chat = _DurableAccept(db);
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      try {
        final target = await issue(db);
        BackgroundChatCommandServer(db: db, controller: chat).start();
        expect((await inline(null))['retired'], isTrue);
        expect((await inline((messageId: 'missing', scope: target.scope)))['retired'], isTrue);
        if (race) {
          chat.beforeCommit = () => db.setSetting('runtime_state_epoch_v1', 'after-preflight');
        }
        final result = await inline(target, id: 'notification-reply:fixture');
        expect(result['accepted'], !race);
        expect(result['retired'] == true, race);
        expect(await db.messageById('notification-reply:fixture'), race ? isNull : isNotNull);
        expect((await (await db.database).query('generation_jobs')).length, race ? 0 : 1);
      } finally {
        chat.generation.complete();
        await Future<void>.delayed(Duration.zero);
        channel.setMethodCallHandler(null);
        messenger.setMockMethodCallHandler(channel, null);
        chat.dispose();
        await db.closeForTesting();
      }
    });
  }

  for (final duplicate in [false, true]) {
    test('notification reports real acceptance during image work; duplicate=$duplicate', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final chat = _Chat(db)..analyzingImage = true;
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), (_) async => null);
      try {
        if (duplicate) await db.createGenerationTurn(user: ChatMessage(id: 'inline', role: 'user',
          content: '通知回复', createdAt: DateTime.now()), assistantMessageId: 'inline-a',
          model: 'deepseek-flash', reasoningEffort: 'high');
        BackgroundChatCommandServer(db: db, controller: chat).start();
        final target = await issue(db);
        final result = await inline(target);
        expect(result['accepted'], duplicate);
        expect(result['ok'], duplicate);
        expect((await (await db.database).query('generation_jobs')).length, duplicate ? 1 : 0);
      } finally {
        channel.setMethodCallHandler(null);
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(const MethodChannel('ai_companion/system'), null);
        chat.dispose(); await db.closeForTesting();
      }
    });
  }

  for (final width in [320.0, 360.0, 800.0]) {
    for (final scale in [1.0, 1.5]) {
      testWidgets('lobby controls fit width=$width text scale=$scale', (tester) async {
        tester.view.physicalSize = Size(width, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(MaterialApp(home: MediaQuery(
          data: MediaQueryData(size: Size(width, 800), textScaler: TextScaler.linear(scale)),
          child: Scaffold(body: Align(alignment: Alignment.bottomCenter, child: SizedBox(
            width: width - 32, child: ImmersiveLobbyControls(
              model: TextButton(onPressed: () {}, child: const Row(mainAxisSize: MainAxisSize.min,
                children: [Flexible(child: Text('一个名称很长的模型-v4-flash', maxLines: 1,
                  overflow: TextOverflow.ellipsis)), Icon(Icons.expand_more)])),
              onBackground: () {}, onCreate: () {})))))));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(tester.getTopLeft(find.text('背景图')).dx,
          lessThan(tester.getTopLeft(find.text('一个名称很长的模型-v4-flash')).dx));
        expect(find.text('新建房间'), findsOneWidget);
      });
    }
  }
}
