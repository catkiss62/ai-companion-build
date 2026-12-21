import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/history/room_history_reader.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_nsfw_router.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_room_repository.dart';
import 'package:ai_companion_localfirst/core/immersive/immersive_shared_memory_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/immersive_room.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// Only the existing classification call is simulated. No real provider runs.
class _Classifier implements DeepSeekClient {
  int calls = 0;
  String reply = '{"mode":"daily","climax_event":"none"}';

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #streamChat) return super.noSuchMethod(invocation);
    calls++;
    return Stream<DeepSeekDelta>.value(DeepSeekDelta(content: reply));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late ImmersiveRoomRepository rooms;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    rooms = ImmersiveRoomRepository(db);
  });
  tearDown(() async => db.closeForTesting());

  Future<ImmersiveRoom> create({bool inherit = false, String opening = ''}) =>
      rooms.createRoom(title: '旅行', openingScene: opening, inheritCurrentChat: inherit);

  Future<void> add(int time, String text, {bool assistant = false, bool roleplay = false}) =>
      db.insertMessage(ChatMessage(id: 'm$time', role: assistant ? 'assistant' : 'user',
        content: text, createdAt: DateTime.fromMillisecondsSinceEpoch(time),
        worldBookContextJson: roleplay
            ? const WorldBookTurnContext(roleplaySessionId: 'old-card').encode() : ''));

  test('09-1 everyday phrases reach the normal route; manual controls win', () async {
    final room = await create();
    final client = _Classifier();
    final router = ImmersiveNsfwRouter(client);
    Future<ImmersiveNsfwDecision> decide(ImmersiveRoom target, String text) =>
        router.decide(model: DeepSeekModelProfile.flash, apiKey: 'test',
          endpoint: 'https://fixture.invalid', room: target,
          latestUserText: text, recent: const []);
    for (final text in ['你去吧，我在车站等你', '我只是让你去吧台看看', '爬山累得快不行了',
        '忍住，别笑', '刚才说的“你去吧”是什么意思？', '不是让你释放']) {
      final before = client.calls;
      final decision = await decide(room, text);
      expect(client.calls, before + 1, reason: text);
      expect(decision.active, isFalse);
      expect(decision.climaxEvent, ImmersiveClimaxEvent.none);
    }
    client.reply = 'invalid';
    final fallback = await decide(room, '你去吧');
    expect(fallback.source, 'fallback_previous');
    expect(fallback.active, isFalse);
    client.reply = '{"mode":"nsfw","climax_event":"none"}';
    expect((await decide(room, '转场')).active, isTrue);
    final before = client.calls;
    await rooms.setNsfwManualOverride(room.id, false);
    expect((await decide((await rooms.roomById(room.id))!, '你去吧')).active, isFalse);
    await rooms.setNsfwManualOverride(room.id, true);
    expect((await decide((await rooms.roomById(room.id))!, '等一下')).climaxEvent,
        ImmersiveClimaxEvent.hold);
    expect(client.calls, before);
    for (final indirect in ['我只是引用“你先高潮吧”', '不是让你释放']) {
      expect(ImmersiveNsfwRouter.deterministicClimaxEvent(indirect, nsfwContext: true),
          ImmersiveClimaxEvent.none);
    }
  });

  test('09-2 carry only current ordinary user and assistant turns when selected', () async {
    await add(100, '已重置的对话');
    await db.setSetting('conversation_context_reset_at', '200');
    await add(200, '重置后的开头');
    await add(210, '待撤回');
    await (await db.database).delete('messages', where: 'id = ?', whereArgs: ['m210']);
    await add(220, '旧卡用户输入');
    await add(230, '旧卡剧情', assistant: true, roleplay: true);
    await add(240, '新答复', assistant: true);
    final room = await create(inherit: true);
    expect(room.entryContext, contains('重置后的开头'));
    expect(room.entryContext, contains('新答复'));
    for (final excluded in ['已重置', '待撤回', '旧卡']) {
      expect(room.entryContext, isNot(contains(excluded)));
    }
    expect((await create()).entryContext, isEmpty);
  });

  test('09-2 newest content wins a bounded entry, retaining chronological order', () async {
    for (var i = 1; i <= 6; i++) {
      await add(i, '旧句$i${List.filled(1000, '甲').join()}');
    }
    await add(7, '下一站', assistant: true);
    await add(8, '最后要求');
    final entry = (await create(inherit: true)).entryContext;
    expect(entry.length, lessThanOrEqualTo(3200));
    expect(entry, isNot(contains('旧句1')));
    expect(entry, contains('下一站'));
    expect(entry.indexOf('下一站'), lessThan(entry.indexOf('最后要求')));
    await add(9, '${List.filled(2000, '🌊').join()}末尾约定');
    final tail = await rooms.currentChatEntryContext();
    expect(tail, endsWith('末尾约定'));
    expect(tail.length, lessThanOrEqualTo(3200));
    expect(utf8.decode(utf8.encode(tail)), tail);
  });

  test('09-6 unarchived rooms and retries never report the opening as the ending', () async {
    final room = await create(opening: '山顶');
    final reader = RoomHistoryReader(db);
    Future<String> read([String view = 'summary']) async =>
        (await reader.read({'kind': 'immersive', 'room_id': room.id, 'view': view})).promptData;
    await (await db.database).insert('immersive_messages', {
      'id': 'last', 'room_id': room.id, 'role': 'user', 'content': '乘船到海岛',
      'reasoning_content': '', 'created_at': 1000, 'form_context_json': '',
    });
    expect(await read('transcript'), isNot(contains('乘船到海岛')));
    await rooms.updateRoomDetails(id: room.id, title: '旅行', entryContext: '车站', novelRules: '');
    expect((await rooms.roomById(room.id))!.sceneLedger, isEmpty);
    await rooms.endRoomLocally(room.id);
    final pending = await read();
    expect(pending, contains('归档尚未完成'));
    expect(pending, isNot(contains('山顶')));
    expect(await read('transcript'), contains('乘船到海岛'));
    final key = ImmersiveRoomRepository.archiveKey(room.id);
    final job = jsonDecode((await db.getSetting(key))!) as Map;
    final retry = jsonEncode({...job, 'state': 'retry_pending'});
    await db.setSetting(key, retry);
    expect(await read(), isNot(contains('结束现场')));
    await rooms.endRoom(roomId: room.id, archiveSummary: '乘船出游',
        sceneLedger: '海岛', sharedMemories: ['1. 12月24日约好下次去看海'], expectedArchiveJob: retry);
    expect(await read(), contains('结束现场：海岛'));
    expect((await rooms.roomById(room.id))!.sharedMemorySummary,
        '[沉浸房间经历·虚构] 12月24日约好下次去看海');
  });

  test('09-6 an intermediate location remains labelled as provisional', () async {
    final room = await create(opening: '山顶');
    await rooms.saveRollingState(roomId: room.id, rollingSummary: '下山途中',
        sceneLedger: '半山腰', summarizedMessageCount: 1);
    await rooms.updateRoomDetails(id: room.id, title: '旅行', entryContext: '车站', novelRules: '');
    await rooms.endRoomLocally(room.id);
    final result = await RoomHistoryReader(db).search({'kind': 'immersive'});
    expect(result.promptData, contains('阶段现场（非结局）：半山腰'));
    expect(result.promptData, isNot(contains('结束现场')));
  });

  test('09-10 shared memory removes only explicit list markers', () {
    for (final value in ['12月24日约好下次去看海', '2026.12.24 一起去看海',
        '12:34 在海边相见', '3.5 公里后相见', '12345 号是约定编号', '-5 度时去看海']) {
      for (final marker in ['', '1. ', '2、', '• ']) {
        expect(ImmersiveSharedMemoryPolicy.admit(['$marker$value']).single,
            '[沉浸房间经历·虚构] $value');
      }
    }
  });
}
