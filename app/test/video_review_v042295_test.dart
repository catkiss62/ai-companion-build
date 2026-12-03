import 'dart:async';
import 'dart:convert';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:ai_companion_localfirst/features/video/shared_video_task.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<Map<String, dynamic>?> _turn(
  AppDatabase db,
  DateTime Function() next,
  String id,
  String text,
  String answer, {
  String? owner,
  bool ambiguous = false,
}) async {
  final user = ChatMessage(
    id: 'u$id',
    role: 'user',
    createdAt: next(),
    content: text,
  );
  final reply = ChatMessage(
    id: 'r$id',
    role: 'assistant',
    createdAt: next(),
    content: answer,
  );
  final created = await db.createGenerationTurn(
    user: user,
    assistantMessageId: reply.id,
    model: 'test',
    reasoningEffort: 'high',
  );
  final job = (await db.claimGenerationJob(created.id))!;
  expect(
    await db.completeGenerationJobIfCurrent(
      jobId: job.id,
      runToken: job.runToken,
      assistant: reply,
      commitVideoTurn: ambiguous
          ? (txn) => VideoRecords.ambiguousTurn(
              txn,
              reply.id,
              reply.createdAt.millisecondsSinceEpoch,
            )
          : owner != null
          ? (txn) => VideoRecords.linkTurn(
              txn,
              owner,
              reply.id,
              reply.createdAt.millisecondsSinceEpoch,
            )
          : null,
    ),
    true,
  );
  return VideoRecords(db).captureDiscussion(user.id, reply.id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late VideoRecords records;
  final base = DateTime.now().subtract(const Duration(hours: 1));
  var ticks = 0;
  DateTime next() => base.add(Duration(seconds: ticks++));
  Map<String, dynamic> header(String id) => {
    'id': id,
    'at': next().millisecondsSinceEpoch,
    'title': '海边故事$id',
    'source': 'local',
    'filename': 'trip.mp4',
    'seconds': 60,
    'note': '',
    'reply': '小船靠近码头',
    'followup': true,
  };
  setUp(() async {
    ticks = 0;
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    records = VideoRecords(db);
  });
  tearDown(() async {
    await db.closeForTesting();
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WifiVideoClient.channel, null);
  });
  test(
    'unbound corrections cannot create conflicting live notes',
    () async {
      final h = header('A');
      await records.pending('', {...h, 'phase': 'running'});
      expect(await records.complete('', h, ['船在码头'], ['岸边']), isTrue);
      const oldNote = '用户说同行的是姐姐。', newNote = '用户纠正同行的是妹妹。';
      final a = await _turn(db, next, '1', '和我同行的是姐姐', '记得，是姐姐。', owner: 'A');
      await records.saveDiscussion({
        'video_id': 'A',
        'kind': 'shared_memory',
        'text': oldNote,
        'user_quote': '同行的是姐姐',
      }, a);
      final b = await _turn(
        db,
        next,
        '2',
        '我记错了，同行的是妹妹',
        '明白，是妹妹。',
        owner: 'A',
      );
      expect(
        b!['notes'],
        equals([
          {'id': 'r1', 'text': oldNote},
        ]),
      );
      await records.saveDiscussion({
        'video_id': 'A',
        'kind': 'correction',
        'text': newNote,
        'user_quote': '同行的是妹妹',
      }, b);
      expect(await records.dialogueNotes('A'), [oldNote]);
      final recalled = await records.chatContext('同行的是谁？', next(), handle: 'A');
      expect(recalled, allOf(contains(oldNote), isNot(contains(newNote))));
      final c = await _turn(db, next, '3', '我再确认，同行的是妹妹', '是妹妹。', owner: 'A');
      await records.saveDiscussion({
        'video_id': 'A',
        'kind': 'correction',
        'text': '用户再次确认同行的是妹妹。',
        'user_quote': '同行的是妹妹',
        'replaces': 'r1',
      }, c);
      expect(await records.dialogueNotes('A'), isNot(contains(oldNote)));
    },
  );
  test(
    'a later ordinary recall of A stays with A after newer B was answered',
    () async {
      final sql = await db.database;
      final a = header('A'), b = header('B');
      for (final h in [a, b]) {
        await records.pending('', {...h, 'phase': 'running'});
        expect(await records.complete('', h, ['码头'], ['']), isTrue);
      }
      final at = next();
      await db.insertMessage(
        ChatMessage(
          id: 'b_final',
          role: 'assistant',
          createdAt: at,
          content: 'B 的海边。',
        ),
      );
      await VideoRecords.linkTurn(
        sql,
        'B',
        'b_final',
        at.millisecondsSinceEpoch,
      );
      await VideoRecords.answered(sql, VideoRecords.responseKey(b));
      expect(
        await records.waitingResponse(
          at.add(const Duration(minutes: 11)),
          direct: 'A',
        ),
        isNull,
      );
      expect(
        await records.waitingResponse(at.add(const Duration(minutes: 9))),
        isNull,
      );
      final due = await records.waitingResponse(
        at.add(const Duration(minutes: 11)),
      );
      expect(due, isNotNull);
      expect(due!['id'], 'A');
      expect(due['title'], '海边故事A');
      expect(await VideoRecords.responseCurrent(sql, due), isTrue);
    },
  );
  test(
    'a grounded paraphrase consumes delivery and a promise does not',
    () async {
      final h = {...header('A'), 'reply': '小猫不停地拍打纸箱'};
      await records.pending('', {...h, 'phase': 'running'});
      expect(await records.complete('', h, [], []), isTrue);
      String? key;
      final context = await records.chatContext(
        '海边故事A看完了吗？',
        next(),
        handle: 'A',
        onReadCompleted: (k) => key = k,
      );
      expect(key, VideoRecords.responseKey(h));
      expect(VideoRecords.discussed('我待会儿再仔细看那个小猫不停地干什么。', context), isFalse);
      expect(
        VideoRecords.discussed(
          '那只猫用爪子敲盒子，好可爱。<video_discussed>{"id":"A","quote":"拍打纸箱","reply_quote":"那只猫用爪子敲盒子"}</video_discussed>',
          context,
        ),
        isTrue,
      );
    },
  );
  test(
    'a cold waiting restore schedules a receipt without downloading',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final h = header('A');
      final manifest = <String, dynamic>{
        ...h,
        'bv': 'BVabc',
        'cid': 42,
        'number': 1,
        'part': '第一集',
        'at': h['at'],
        'phase': 'waiting',
        'link': 'BVabc',
        'mobile': false,
        'uniform': false,
        'checkpoint': {},
        'followup': true,
      };
      final calls = <String>[], timers = <Duration>[];
      final begin = Completer<String>();
      final host =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'loadJob':
            return jsonEncode(manifest);
          case 'network':
            return false;
          case 'begin':
            return begin.future;
          default:
            return null;
        }
      });
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await runZoned(
        () async {
          await task.initialize();
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(calls, contains('network'));
          expect(task.phase, 'waiting');
          expect(
            (await records.waitingResponse(next(), direct: 'A'))?['receipt'],
            true,
          );
          expect(timers, contains(const Duration(seconds: 3)));
          final reading = task.resume();
          while (!calls.contains('begin')) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          expect(timers, contains(const Duration(seconds: 3)));
          await task.cancel();
          begin.complete('late');
          await reading;
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, delay, callback) {
            if (StackTrace.current.toString().contains('VideoShareReplyQueue'))
              timers.add(delay);
            return parent.createTimer(zone, delay, callback);
          },
        ),
      );
    },
  );
  test(
    'restarting in the middle of cancel keeps a stale SQL reading card after native cleanup',
    () async {
      final h = header('A');
      await records.pending('', {...h, 'phase': 'running'});
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final calls = <String>[];
      final mutable = <String, dynamic>{
        ...h,
        'mobile': false,
        'uniform': false,
        'at': h['at'],
        'phase': 'canceled',
      };
      final host =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      host.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        calls.add(call.method);
        return call.method == 'loadJob' ? jsonEncode(mutable) : null;
      });
      final task = SharedVideoTask(database: db);
      addTearDown(task.dispose);
      await task.initialize();
      expect(task.phase, 'idle');
      expect(calls, contains('clearJob'));
      final q = await records.chatContext('你能看到视频吗？', next());
      expect(q, isEmpty);
      await records.pending('', h, clear: true);
      expect(await records.chatContext('你能看到视频吗？', next()), isEmpty);
    },
  );
}
