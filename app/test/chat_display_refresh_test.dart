import 'package:flutter/services.dart' show MethodChannel;
import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FrameTiming;
import 'package:flutter/scheduler.dart' show SchedulerBinding;

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/chat_display_trace.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/chat/chat_controller.dart';
import 'package:ai_companion_localfirst/features/chat/chat_timeline_revision.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('audit8 idle timeline and host callbacks', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    final secure = _Audit8ChatPoll();
    final chat = ChatController(db:db, secureConfig:secure, externalRecoveryOrchestrator:true);
    const channel = MethodChannel('ai_companion/system');
    final bridge = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    int clear=0, ack=0, changed=0;
    bridge.setMockMethodCallHandler(channel, (call) async {
      if (call.method=='clearOverlayUnread') clear++;
      if (call.method=='acknowledgeCompanionNotifications') ack++;
      return null;
    });
    addTearDown(() async {
      chat.dispose();
      bridge.setMockMethodCallHandler(channel, null);
      await db.closeForTesting();
    });
    await chat.syncExternalMessages();
    final reads=chat.timelineReads, second=secure.provider, third=secure.third;
    clear=0;ack=0;
    chat.addListener(()=>changed++);
    for (var i=0; i<150; i++) {
      await chat.syncExternalMessages();
      if (!chat.generationActive) await chat.acknowledgeOverlayUnread();
    }
    print('AUD8 31 idle=150 full=${chat.timelineReads-reads} changes=$changed provider=${secure.provider-second} third=${secure.third-third} clear=$clear ack=$ack');
  });
  test(
    'polls and reasoning updates retain history; edit and cancellation invalidate',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      final sql = await db.database;
      final chat = ChatController(db: db, externalRecoveryOrchestrator: true);
      addTearDown(() async {
        chat.dispose();
        await db.closeForTesting();
      });
      for (var i = 0; i < 119; i++) {
        await db.insertMessage(
          ChatMessage(
            id: 'old-$i',
            role: 'assistant',
            content: 'older turn $i',
            createdAt: DateTime(2025).add(Duration(seconds: i)),
          ),
        );
      }
      final job = await db.createGenerationTurn(
        user: ChatMessage(
          id: 'one',
          role: 'user',
          content: 'hello',
          createdAt: DateTime.now(),
        ),
        assistantMessageId: 'reply',
        model: 'fixture',
        reasoningEffort: 'high',
      );
      await chat.syncExternalMessages();
      final history = chat.messages;
      expect(history, hasLength(120));
      var page = 0, bubble = 0;
      chat.addListener(() => page++);
      chat.draftProgress.addListener(() => bubble++);
      for (var i = 0; i < 10; i++) {
        await db.setSetting('other_work', '$i');
        await sql.update(
          'generation_jobs',
          {'partial_reasoning': 'step $i'},
          where: 'id=?',
          whereArgs: [job.id],
        );
        await chat.syncExternalMessages();
      }
      expect(chat.timelineReads, 1);
      expect(chat.messages, same(history));
      expect(chat.streamingReasoning, 'step 9');
      expect(page, 0);
      expect(bubble, 10);
      await sql.insert('message_language_variants', {
        'message_id': 'old-0',
        'language': 'en',
        'content': 'variant',
      });
      await chat.syncExternalMessages();
      expect(chat.messages.first.languageVariants, isNotEmpty);
      await sql.update('messages', {'content': 'edited'}, where: "id='old-1'");
      await chat.syncExternalMessages();
      expect(chat.messages[1].content, 'edited');
      await db.cancelGenerationJobByUser(job.id);
      await chat.syncExternalMessages();
      expect(chat.generationActive, isFalse);
      expect(chat.generationInterruptions, isNotEmpty);
      expect(chat.messages.any((m) => m.id == 'one'), isFalse);
    },
  );

  test(
    'a second SQLite connection invalidates edits, deletes and restores atomically',
    () async {
      final dir = await Directory.systemTemp.createTemp();
      final path = '${dir.path}/fixture.db';
      Future<Database> open() => databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      final reader = await open(), writer = await open();
      addTearDown(() async {
        await writer.close();
        await reader.close();
        await dir.delete(recursive: true);
      });
      final gate = ChatTimelineRevision();
      expect(
        await gate.read(reader),
        isNull,
      ); // missing optional schema: use full reader
      for (final t in [
        'messages',
        'message_attachments',
        'message_language_variants',
        'interrupted_turn_displays',
        'generation_jobs',
        'agent_tool_outcomes',
      ]) {
        await reader.execute('CREATE TABLE $t (status TEXT)');
      }
      final start = await gate.read(reader);
      expect(start, isNotNull);
      await writer.execute("INSERT INTO message_attachments VALUES('pending')");
      final added = await gate.read(reader);
      expect(added, isNot(start));
      await expectLater(
        writer.transaction((txn) async {
          await txn.execute('DELETE FROM message_attachments');
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      expect(await gate.read(reader), added);
      await writer.transaction((txn) async {
        await txn.execute('DELETE FROM message_attachments');
        await txn.execute("INSERT INTO message_attachments VALUES('ready')");
      });
      expect(await gate.read(reader), isNot(added));
    },
  );

  test('display diagnostics are bounded and exclude transcript contents', () {
    final trace = ChatDisplayTrace();
    for (var i = 0; i < 10; i++) {
      trace.begin();
      trace.sync(i, full: true);
      trace.reply();
      trace.tick(48, divider: false);
      trace.tick(48, divider: true);
      trace.tick(48, divider: false);
      trace.close();
    }
    final rows = ChatDisplayTrace.snapshot()['samples'] as List;
    expect(rows, hasLength(6));
    expect(rows.last['glyphTicks'], 2);
    expect(rows.last['maxSyncMs'], 9);
    expect(jsonEncode(rows), isNot(contains('message')));
  });
  test('late timing batches exclude old frames and flag a long build', () {
    final trace = ChatDisplayTrace()..begin();
    final now = DateTime.now().microsecondsSinceEpoch;
    FrameTiming frame(int at, int cost) => FrameTiming(
      vsyncStart: 0,
      buildStart: 100,
      buildFinish: cost + 100,
      rasterStart: cost + 110,
      rasterFinish: cost + 210,
      rasterFinishWallTime: at,
    );
    SchedulerBinding.instance.platformDispatcher.onReportTimings!([
      frame(now - 1000000, 70000),
      frame(now, 33000),
      frame(now, 2000),
    ]);
    trace.close();
    final row = (ChatDisplayTrace.snapshot()['samples'] as List).last;
    expect(row['frames'], 2);
    expect(row['slowFrames'], 1);
    expect(row['maxBuildUs'], 33000);
  });
}

class _Audit8ChatPoll extends SecureConfig {
  _Audit8ChatPoll():super.forTesting(const FlutterSecureStorage());
  int provider=0, third=0;
  @override Future<ChatApiProvider> readChatProvider(){provider++;return super.readChatProvider();}
  @override Future<ThirdChannelConfig> readThirdChannel(){third++;return super.readThirdChannel();}
}
