import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_task.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    '500 MiB gallery source stays in place; copying requires explicit consent',
    () async {
      sqfliteFfiInit();
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final host =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      int? duration = 60000;
      host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        calls.add(call.method);
        if (call.method == 'pickLocal')
          return {
            'uri': 'content://example/video/7',
            'filename': 'VID_20261202.mp4',
            'bytes': 524288000,
            'duration': duration,
          };
        if (call.method == 'copyLocal') return 60000;
        return null;
      });
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        host.setMockMethodCallHandler(WifiVideoClient.channel, null);
      });
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await task.initialize();
      await task.pickLocal((_) async => throw StateError('本地原片无需复制'));
      expect(task.isLocal, isTrue);
      expect(task.localBytes, 524288000);
      expect(calls, isNot(contains('copyLocal')));
      duration = null;
      await task.pickLocal((size) async {
        expect(size, 524288000);
        return false;
      });
      expect(calls, isNot(contains('copyLocal')));
      expect(task.isLocal, isTrue);
      await task.pickLocal((_) async => true);
      expect(calls.where((m) => m == 'copyLocal'), hasLength(1));
      expect(calls, isNot(contains('download')));
    },
  );
  test('display titles preserve filenames and recognize camera timestamps', () {
    expect(SharedVideoTask.filenameTitle('桌宠的尾巴.mp4'), '桌宠的尾巴');
    expect(SharedVideoTask.filenameTitle('VID_20261202_110105.mp4'), isNull);
    expect(SharedVideoTask.filenameTitle('20261202_110105.MOV'), isNull);
  });
  test(
    'shared album record, quiet window and atomic response consumption',
    () async {
      sqfliteFfiInit();
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final records = VideoRecords(db);
      final at = DateTime.now();
      final local = {
        'id': 'camera',
        'source': 'local',
        'at': at.millisecondsSinceEpoch,
        'title': '纸箱里的猫',
        'filename': 'VID_20261202.mp4',
        'seconds': 22,
        'note': '看看它',
        'reply': '猫伸出爪子敲纸箱',
        'followup': true,
      };
      expect(await records.complete('', local, ['敲纸箱'], ['画面']), isTrue);
      expect(await records.complete('', local, [], []), isTrue);
      final direct = (await records.waitingResponse(at, direct: 'camera'))!;
      final sql = await db.database;
      expect(await VideoRecords.responseCurrent(sql, direct), isTrue);
      final next = at.add(const Duration(seconds: 5));
      await db.insertMessage(
        ChatMessage(
          id: 'other',
          role: 'assistant',
          content: '晚饭吃什么？',
          isProactive: true,
          createdAt: next,
        ),
      );
      expect(await VideoRecords.responseCurrent(sql, direct), isFalse);
      expect(await records.waitingResponse(next, direct: 'camera'), isNull);
      expect(
        await records.waitingResponse(next.add(const Duration(minutes: 9))),
        isNull,
      );
      final later = (await records.waitingResponse(
        next.add(const Duration(minutes: 11)),
      ))!;
      String? answered;
      final context = await records.chatContext(
        '相册里的那个视频讲了什么？',
        next,
        onReadCompleted: (key) => answered = key,
      );
      expect(context, contains('纸箱里的猫'));
      expect(context, contains('VID_20261202.mp4'));
      expect(context, isNot(contains('BV号')));
      expect(await records.chatContext('B站的那条视频讲了什么？', next), isEmpty);
      expect(VideoRecords.discussed('看完了', context), isFalse);
      expect(VideoRecords.discussed('它伸出爪子那段太好笑了', context), isTrue);
      expect(await VideoRecords.responseCurrent(sql, later), isTrue);
      await sql.transaction((txn) => VideoRecords.answered(txn, answered!));
      expect(
        await records.waitingResponse(next.add(const Duration(hours: 1))),
        isNull,
      );
      expect((await records.list()).single['title'], '纸箱里的猫');
    },
  );
}
