import 'package:ai_companion_localfirst/features/singing/song_source.dart';
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/video/video_records.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('songs and video share the same explicit part rules', () {
    const bv = 'BV1234567890';
    const url = 'https://www.bilibili.com/video/$bv';
    for (final text in [bv, '【舞台 P2】 $bv', url, '$bv P1']) {
      expect(VideoInput.parse(text).page, 1);
      expect(SongSource.normalizeShare(text), url);
    }
    for (final text in [
      '$bv P2',
      '$bv?p=2',
      '$bv 第 2 P',
      '$url P2',
      '$url?p=2 P2',
    ]) {
      expect(VideoInput.parse(text).page, 2);
      expect(SongSource.normalizeShare(text), '$url?p=2');
    }
    for (final text in [
      '$bv P0',
      '$bv?p=bad',
      '$url?p=1 P2',
      '$bv?p=2 P3',
      '$url?p=1&p=2',
    ]) {
      expect(() => VideoInput.parse(text), throwsFormatException);
      expect(() => SongSource.normalizeShare(text), throwsFormatException);
    }
    expect(VideoInput.parse('https://b23.tv/clip P3').shortUrl!.query, 'p=3');
    expect(
      SongSource.normalizeShare('https://b23.tv/clip P3'),
      endsWith('?p=3'),
    );
  });
  test('check two registered titles whose part numbers differ', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    final r = VideoRecords(db);
    final now = DateTime.now();
    final at = now.millisecondsSinceEpoch;
    Future<void> add(
      String id,
      String title,
      String bv,
      int part,
      int secondsAgo,
    ) async {
      final h = {
        'id': id,
        'at': at - secondsAgo * 1000,
        'source': 'bili',
        'title': title,
        'bv': bv,
        'number': part,
        'part': 'demo',
        'seconds': 120,
        'note': '',
        'reply': 'summary-$id',
        'followup': true,
      };
      await r.complete('', h, ['$id first', '$id second'], []);
    }

    await add('a1', '海边散步', 'BV1234567890', 1, 50);
    await add('b2', '雪山漫游', 'BV9999999999', 2, 40);
    Future<String?> ask(String q, {bool follow = false}) async {
      String? selection, review, response;
      bool ambiguous = false;
      final answer = await r.chatContext(
        q,
        now,
        previousMessageId: follow ? 'reply-a' : '',
        previousAt: follow ? now.subtract(const Duration(seconds: 5)) : null,
        previousUser: follow ? '我之前分享的视频《海边散步》P1 讲了什么？' : '',
        onSelected: (id) => selection = id,
        onReviewTarget: (h, ms, scope) => review = "${h['id']}@$ms",
        onReadCompleted: (key) => response = key.split(':').last,
        onAmbiguous: () => ambiguous = true,
      );
      if (selection == null) {
        expect(review, isNull);
        expect(response, isNull);
        expect(answer, isNot(contains('summary-')));
        if (!q.contains('天气')) expect(ambiguous, isTrue, reason: q);
      } else {
        expect(ambiguous, isFalse);
        expect(response, selection);
        expect(answer, contains('summary-$selection'));
        if (q.contains('26秒')) expect(review, '$selection@26000');
      }
      return selection;
    }

    expect(await ask('视频《海边散步》P1讲了什么？'), 'a1');
    expect(await ask('视频 BV1234567890 P2 讲了什么？'), isNull);
    expect(await ask('视频《海边散步》P2讲了什么？'), isNull);
    expect(await ask('我周末准备去海边散步，你觉得天气怎么样？'), isNull);
    expect(await ask('帮我看视频《海边散步》P2的第26秒画面'), isNull);
    expect(await ask('《海边散步》BV9999999999 的结尾'), isNull);
    await VideoRecords.linkTurn(await db.database, 'a1', 'reply-a', at - 5000);
    expect(await ask('那它 P2 呢？', follow: true), isNull);
    expect(await ask('这条视频最后讲了什么？', follow: true), 'a1');
    expect(await ask('第26秒呢？', follow: true), 'a1');
    expect(await ask('这条视频第26秒画面是什么？', follow: true), 'a1');
    expect(await ask('《空中花园》的结尾讲了什么？', follow: true), isNull);
    expect(await ask('刚发的那条视频讲了什么？', follow: true), 'b2');
    await add('a2', '海边散步', 'BV1234567890', 2, 45);
    expect(await ask('那它 P2 呢？', follow: true), 'a2');
    expect(await ask('视频《海边散步》P2讲了什么？'), 'a2');
    expect(await ask('BV1234567890?p=2 的结尾'), 'a2');
    expect(await ask('视频《海边散步》讲了什么？'), isNull);
    await db.closeForTesting();
  });
}
