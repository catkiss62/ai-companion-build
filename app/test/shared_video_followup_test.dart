import 'shared_video_source_test.dart' as auditEntry5;
import 'persona_defaults_v590_test.dart' as auditEntry4;
import 'rule_layer_migration_v590_test.dart' as auditEntry3;
import 'shared_wish_upgrade_test.dart' as auditEntry2;
import 'wish_review_material_cost_test.dart' as auditEntry1;
import 'work_delivery_workspace_test.dart' as auditEntry0;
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
  group('batch8 work_delivery_workspace',auditEntry0.main);
  group('batch8 wish_review_material_cost',auditEntry1.main);
  group('batch8 shared_wish_upgrade',auditEntry2.main);
  group('batch8 rule_layer_migration_v590',auditEntry3.main);
  group('batch8 persona_defaults_v590',auditEntry4.main);
  group('batch8 shared_video_source',auditEntry5.main);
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
  test('send, receipt, status, finish and revisit stay on the exact share', () async {
    sqfliteFfiInit();
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(db.closeForTesting);
    final sql = await db.database;
    final records = VideoRecords(db);
    final now = DateTime.now();
    final at = now.millisecondsSinceEpoch;
    final h = {'id':'one','at':at,'title':'纸箱里的狸花猫','source':'local',
      'filename':'猫.mp4','seconds':90,'note':'注意最后那一下','followup':true};
    await records.pending('',{...h,'phase':'running'});
    final offer=(await records.waitingResponse(now,direct:'one'))!;
    expect(offer['receipt'],true);
    expect(await records.chatContext('能看到视频吗？',now),contains('正在阅读'));
    expect(await records.chatContext('你看到我的手机屏幕吗？',now),isEmpty);
    final ackAt=now.add(const Duration(seconds:3));
    await db.insertMessage(ChatMessage(id:'ack',role:'assistant',content:'行，我留意结尾。',createdAt:ackAt));
    await VideoRecords.linkTurn(sql,'one','ack',ackAt.millisecondsSinceEpoch,receipt:true);
    expect(await records.waitingResponse(ackAt,direct:'one'),isNull);
    expect(await records.complete('',{...h,'reply':'狸花猫跳上了纸箱，落地时纸箱翻倒'},['它靠近纸箱','落地时纸箱翻倒'],['','画面中箱底朝上']),isTrue);
    expect(await VideoRecords.responseCurrent(sql,offer),isFalse);
    final finalOffer=(await records.waitingResponse(ackAt,direct:'one'))!;
    expect(finalOffer['receipt'],isNull);
    expect(await VideoRecords.responseCurrent(sql,finalOffer),isTrue);
    final ending=await records.chatContext('最后那里呢？',ackAt,previousMessageId:'ack');
    expect(ending,contains('箱底朝上'));
    expect(VideoRecords.discussed('我会注意最后那一下',ending),isFalse);
    expect(VideoRecords.discussed('箱子整个倒过来了<video_discussed>{"id":"one","quote":"纸箱翻倒","reply_quote":"箱子整个倒过来了"}</video_discussed>',ending),isTrue);
    expect(await records.chatContext('晚饭吃什么',ackAt,previousMessageId:'ack'),isEmpty);
    final nextDay=now.add(const Duration(days:1));
    expect(await records.chatContext('能看到视频吗？',nextDay),isEmpty);
    final relevant=await records.search('又想起那只狸花猫',forThought:true);
    expect(relevant.single['id'],'one');
    expect(await records.search('午饭想吃什么',forThought:true),isEmpty);
    expect(await records.chatContext('最后',nextDay,handle:'one'),contains('箱底朝上'));
    expect(await records.chatContext('最后',nextDay,handle:'missing'),isEmpty);
    final h2={...h,'id':'two','title':'刚分享的海边','at':at+5000,'phase':'running'};
    await records.pending('',h2);
    expect(await VideoRecords.responseCurrent(sql,finalOffer),isFalse);
    expect(await records.waitingResponse(nextDay,direct:'one'),isNull);
    expect(await records.recentFact(now.add(const Duration(seconds:6)),ackAt),contains('刚分享的海边'));
    await records.remove('one','');
    expect(await records.chatContext('最后',nextDay,handle:'one'),isEmpty);
  });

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
      expect(VideoRecords.discussed('它拍箱子那一下真好笑<video_discussed>{"id":"camera","quote":"伸出爪子","reply_quote":"它拍箱子那一下真好笑"}</video_discussed>', context), isTrue);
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
