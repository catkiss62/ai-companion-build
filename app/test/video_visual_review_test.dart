import 'dart:convert';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/video/video_reader.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:ai_companion_localfirst/features/video/video_review_time.dart';
import 'package:ai_companion_localfirst/features/video/video_visual_review.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('reads spoken Chinese, clock times and fractional seconds', () {
    expect(videoPositionMs('我说的是第一分二十六秒'), 86000);
    expect(videoPositionMs('再看第二十六秒'), 26000);
    expect(videoPositionMs('画面在 00：26.50'), 26500);
    expect(requestsVideoReview('准确地说应该是26秒'), isTrue);
    expect(requestsVideoReview('等我26秒看看'), isFalse);
    expect(requestsVideoReview('分别看两个视频第26秒'), isFalse);
    expect(requestsVideoReview('再看一眼'), isFalse);
    expect(requestsVideoReview('我们明天 08:30 看日出吧'), isFalse);
    expect(requestsVideoReview('我刚看了24秒广告'), isFalse);
    expect(requestsVideoReview('我挺喜欢24秒出现的鲸鱼'), isFalse);
    expect(requestsVideoReview('24秒的时候，你能看到吗'), isTrue);
    expect(requestsVideoReview('看第24秒'), isTrue);
    expect(requestsVideoReview('看 00:24'), isTrue);
    for (final correction in [
      '不是第24秒，而是第26秒', '不是24秒，我说的是26秒',
      '不是24秒，我指的是26秒', '不是24秒，应该是26秒',
      '不是00:24，是二十六秒', '24秒，更正为00:26',
    ]) {
      expect(videoPositionMs(correction), 26000, reason: correction);
      expect(videoReviewTimes(correction).reviewAt, 26000, reason: correction);
    }
    expect(videoReviewTimes('倒计时不是24秒，我说的是26秒').reviewAt, isNull);
    expect(videoReviewTimes('分别看两个视频，不是24秒，我指的是26秒').reviewAt, isNull);
    expect(VideoVisualReview.window(0, 600), [0]);
    expect(VideoVisualReview.window(2500, 2800), [1850, 2500]);
  });
  test('re-associating a device file never relies on filename alone', () {
    final h = {'filename': 'trip.mp4', 'seconds': 32};
    expect(
      VideoVisualReview.matchesLocalFile(h, 33000, 100, 'trip.mp4'),
      isFalse,
    );
    expect(
      VideoVisualReview.matchesLocalFile(h, 32005, 100, 'other.mp4'),
      isFalse,
    );
    expect(
      VideoVisualReview.matchesLocalFile(h, 32005, 100, 'trip.mp4'),
      isTrue,
    );
    final newer = {...h, 'bytes': 200, 'durationMs': 32005};
    expect(
      VideoVisualReview.matchesLocalFile(newer, 32005, 201, 'trip.mp4'),
      isFalse,
    );
    expect(
      VideoVisualReview.matchesLocalFile(newer, 32005, 200, 'renamed.mp4'),
      isTrue,
    );
  });

  late AppDatabase db;
  late Map<String, dynamic> h;
  late VideoRecords records;
  final channel =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final at = DateTime.now().subtract(const Duration(minutes: 1));
  setUp(() async {
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    h = {
      'id': 'share-one',
      'at': at.millisecondsSinceEpoch,
      'source': 'local',
      'title': '甲片',
      'filename': 'a.mp4',
      'seconds': 32,
      'note': '',
      'reply': '旧笔记',
      'followup': false,
    };
    records = VideoRecords(db);
    expect(await records.complete('', h, ['之前的文字'], ['来自首读']), isTrue);
  });
  tearDown(() async {
    channel.setMockMethodCallHandler(WifiVideoClient.channel, null);
    VideoVisualReview.invalidate();
    await db.closeForTesting();
  });
  test(
    'standalone seconds need a bound chat or a named or newly shared video',
    () async {
      final selections = <(String, int)>[];
      Future<void> read(
        String query, {
        String previous = '',
        DateTime? previousAt,
        String message = '',
      }) async {
        await records.chatContext(
          query,
          DateTime.now(),
          previousMessageId: message,
          previousAt: previousAt,
          previousUser: previous,
          onReviewTarget: (h, ms, _) => selections.add((h['id'] as String, ms)),
        );
      }

      await read('准确地说应该是26秒');
      expect(selections, isEmpty);
      await read('甲片的第24秒画面是什么');
      await (await db.database).transaction(
        (sql) => VideoRecords.linkTurn(
          sql,
          h['id'],
          'answer',
          DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await read('不是24秒，我说的是26秒', message: 'answer');
      expect(selections, [('share-one', 24000), ('share-one', 26000)]);
      await records.pending('', {
        ...h,
        'id': 'new',
        'at': DateTime.now().millisecondsSinceEpoch,
        'phase': 'running',
      });
      await read('准确地说应该是26秒', message: 'answer');
      expect(selections.length, 2);
    },
  );
  test(
    'asks the first lane once with fresh centre and two neighbour images',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        'deepseek_api_key': 'fixture',
      });
      final times = <int>[], calls = <String>[];
      int requests = 0;
      channel.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        calls.add(call.method);
        final args = Map.from(call.arguments as Map);
        switch (call.method) {
          case 'cachedVideoFrame':
            times.add(args['atMs']);
            return Uint8List.fromList([1, 2, 3]);
          case 'beginReview':
            expect(args['mobile'], isFalse);
            return 'review-session';
          case 'request':
            requests++;
            final body = jsonDecode(utf8.decode(args['body']));
            final user = body['messages'][1]['content'] as List;
            expect(user.where((part) => part['type'] == 'image_url').length, 3);
            expect(user.toString(), contains('26000 毫秒'));
            return {
              'status': 200,
              'location': '',
              'body': Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'choices': [
                      {
                        'finish_reason': 'stop',
                        'message': {
                          'content': jsonEncode({
                            'recognized': true,
                            'summary': 'Q版角色端托盘',
                          }),
                        },
                      },
                    ],
                  }),
                ),
              ),
            };
          default:
            return null;
        }
      });
      final result = await VideoVisualReview(db).read(
        header: h,
        scope: '',
        timeMs: 26000,
        question: '26秒有什么？',
        current: () async => true,
      );
      expect(result.observation, 'Q版角色端托盘');
      expect(result.recognized, isTrue);
      expect(times, [25350, 26000, 26650]);
      expect(requests, 1);
      expect(calls, isNot(contains('saveJob')));
      expect(calls, isNot(contains('download')));
    },
  );
  test(
    'lost source and restored scope never substitute the old notes as new images',
    () async {
      final calls = <String>[];
      channel.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        calls.add(call.method);
        return null;
      });
      final review = VideoVisualReview(db);
      final expired = await review.read(
        header: h,
        scope: '',
        timeMs: 26000,
        question: '第26秒呢',
        current: () async => true,
      );
      expect(expired.recognized, isNull);
      expect(expired.prompt, contains('重新选择原片'));
      final stale = await review.read(
        header: h,
        scope: 'other-save',
        timeMs: 26000,
        question: '26秒呢',
        current: () async => true,
      );
      expect(stale.recognized, isNull);
      expect(calls, List.filled(3, 'cachedVideoFrame'));
    },
  );

  test(
    'lost gallery grants can be reselected and reused by two follow-up seconds',
    () async {
      final calls = <String>[], times = <int>[];
      channel.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        calls.add(call.method);
        final a = Map.from(call.arguments as Map);
        switch (call.method) {
          case 'pickLocal':
            return {
              'uri': 'content://fixture/video',
              'filename': 'a.mp4',
              'bytes': 120,
              'duration': 32100,
            };
          case 'beginReview':
            expect(a['localUri'], 'content://fixture/video');
            return 'gallery-session';
          case 'duration':
            return 32100;
          case 'reviewFrame':
            times.add(a['atMs']);
            return null;
          default:
            return null;
        }
      });
      final review = VideoVisualReview(db);
      expect(
        await review.selectLocal(
          h,
          '',
          confirm: (name, size, copy) async => true,
        ),
        contains('已临时关联'),
      );
      for (final time in [24000, 26000]) {
        final r = await review.read(
          header: h,
          scope: '',
          timeMs: time,
          question: '再看第几秒',
          current: () async => true,
        );
        expect(r.recognized, isNull);
        expect(r.observation, contains('解码'));
      }
      expect(calls.where((v) => v == 'pickLocal').length, 1);
      expect(calls.where((v) => v == 'beginReview').length, 2);
      expect(times, [23350, 24000, 24650, 25350, 26000, 26650]);
      expect(calls, isNot(contains('saveJob')));
      VideoVisualReview.invalidate();
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'Bilibili fetch uses the archived BV and CID and aborts a changed partition',
    () async {
      final bili = {
        ...h,
        'id': 'remote',
        'source': 'bili',
        'bv': 'BV1abcDefGhi',
        'number': 2,
        'cid': 91,
        'part': '下集',
        'reviewMobile': true,
      };
      expect(await records.complete('', bili, ['旧资料'], []), isTrue);
      final calls = <String>[];
      channel.setMockMethodCallHandler(WifiVideoClient.channel, (call) async {
        calls.add(call.method);
        final args = Map.from(call.arguments as Map);
        switch (call.method) {
          case 'beginReview':
            expect(args['mobile'], true);
            return 'bili-session';
          case 'downloadPlan':
            return {'html5': false};
          case 'request':
            final url = Uri.parse(args['url']);
            expect(url.queryParameters['bvid'], bili['bv']);
            expect(url.queryParameters['cid'], '91');
            return {
              'status': 200,
              'location': '',
              'body': Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'code': 0,
                    'data': {'cid': 92},
                  }),
                ),
              ),
            };
          default:
            return null;
        }
      });
      final r = await VideoVisualReview(db).read(
        header: bili,
        scope: '',
        timeMs: 26000,
        question: '26秒呢',
        current: () async => true,
      );
      expect(r.recognized, isNull);
      expect(r.observation, contains('分 P'));
      expect(calls.where((v) => v == 'request').length, 1);
      expect(calls, isNot(contains('download')));
      expect(calls, isNot(contains('saveJob')));
    },
  );
  test(
    'the current title overrides the previous video; multiple titles never pick one automatically',
    () async {
      await records.complete(
        '',
        {
          ...h,
          'id': 'remote-b',
          'title': '乙片',
          'at': at.add(const Duration(seconds: 1)).millisecondsSinceEpoch,
        },
        ['另一条'],
        [],
      );
      final ids = <String>[];
      var ambiguous = false;
      Future<void> ask(String text) async {
        await records.chatContext(
          text,
          DateTime.now(),
          previousUser: '这条视频甲片里都有什么',
          onSelected: ids.add,
          onReviewTarget: (header, ms, _) => ids.add('look:${header['id']}'),
          onAmbiguous: () => ambiguous = true,
        );
      }

      await ask('再看《乙片》第26秒');
      expect(ids, ['remote-b', 'look:remote-b']);
      ids.clear();
      await records.complete(
        '',
        {
          ...h,
          'id': 'clip',
          'title': 'clip2',
          'at': at.add(const Duration(seconds: 2)).millisecondsSinceEpoch,
        },
        ['相册'],
        [],
      );
      await ask('再看 clip2.mp4 第24秒');
      expect(ids, ['clip', 'look:clip']);
      ids.clear();
      await ask('看看甲片和乙片第26秒的画面');
      expect(ids, isEmpty);
      expect(ambiguous, isTrue);
      ambiguous = false;
      await ask('再看《另一部不存在的视频》第24秒');
      expect(ids, isEmpty);
      expect(ambiguous, isTrue);
    },
  );
  test(
    'a BV shared with two parts needs a bound share or an explicit part',
    () async {
      final b = {
        ...h,
        'source': 'bili',
        'title': '同一稿件',
        'bv': 'BV1abcDefGhi',
        'part': '标题',
      };
      for (final i in [1, 2]) {
        await records.complete(
          '',
          {
            ...b,
            'id': 'b$i',
            'cid': 90 + i,
            'number': i,
            'at': at.add(Duration(seconds: i)).millisecondsSinceEpoch,
          },
          ['资料'],
          [],
        );
      }
      Future<String?> read(String query, {String message = ''}) async {
        String? id;
        await records.chatContext(
          query,
          DateTime.now(),
          previousMessageId: message,
          onReviewTarget: (h, _, _) => id = h['id'],
        );
        return id;
      }

      expect(await read('再看 BV1abcDefGhi 第26秒'), isNull);
      expect(await read('再看 BV1abcDefGhi P1 第26秒'), 'b1');
      await (await db.database).transaction(
        (sql) => VideoRecords.linkTurn(
          sql,
          'b1',
          'previous',
          DateTime.now().millisecondsSinceEpoch,
        ),
      );
      expect(await read('再看 BV1abcDefGhi 第26秒', message: 'previous'), 'b1');
    },
  );

  test('audit8 review after source expiry without any real transfer', () async {
    for(final mobile in [true,false]) {
      final id = mobile ? 'remote-all' : 'remote-wifi';
      final yesterday = at.subtract(const Duration(hours:26)).millisecondsSinceEpoch;
      await records.complete('',{
        ...h, 'id':id,'source':'bili','bv':'BV1abcDefGhi','number':2,'cid':91,
        'part':'demo', 'at':yesterday, if(mobile) 'reviewMobile':true,
      }, ['fixture'], [], completedAt:yesterday);
      final saved=(await records.list()).singleWhere((row)=>row['id']==id);
      final drafts=<String>{};
      final flags=<bool>[];
      int downloads=0,clear=0,frames=0;
      channel.setMockMethodCallHandler(WifiVideoClient.channel,(call) async {
        final arg=call.arguments is Map ? Map.from(call.arguments as Map) : {};
        switch(call.method){
          case 'beginReview':
            drafts.add(arg['job'] as String);
            flags.add(arg['mobile']==true);
            if(arg['mobile']!=true) throw PlatformException(code:'network');
            return 'review-fixture';
          case 'downloadPlan':return {'html5':true};
          case 'request':return {'status':200,'location':'','body':Uint8List.fromList(utf8.encode(jsonEncode({
            'code':0,'data':{'cid':91,'durl':[{'url':'https://media.bilivideo.com/p2','size':16777216}]}
          })))};
          case 'download': downloads++;return {'bytes':16777216};
          case 'duration': return 32000;
          case 'reviewFrame':frames++; return null;
          case 'clearJob':clear++; return null;
          default: return null;
        }
      });
      for(final t in [24000,26000]){
        await VideoVisualReview(db).read(header:saved,scope:'',timeMs:t,question:'再看画面',current:() async=>true);
      }
      print('AUD8 review mobile=$mobile flags=$flags drafts=${drafts.length} downloads=$downloads frames=$frames clear=$clear');
    }
  });

}
