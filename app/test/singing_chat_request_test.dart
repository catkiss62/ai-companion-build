import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request.dart';

void main() {
  test(
    'a copied song panel link still uses its audio source and keeps its options',
    () {
      const original = SingingRequest(
        '',
        aCappella: true,
        sourceLink: 'https://www.bilibili.com/video/BV1234567890?p=2',
        segmentMode: 'custom',
        segmentStartMs: 45000,
        segmentEndMs: 70000,
        pitchMode: 'octave',
      );
      final parsed = SingingRequest.parse(original.panelText)!;
      expect(parsed.title, isEmpty);
      expect(parsed.sourceLink, original.sourceLink);
      expect(parsed.panelText, original.panelText);
      expect(SingingRequest.parse('${original.panelText}，顺便读一下简介'), isNull);
    },
  );

  test('accepts a named song without requiring markup', () {
    for (final text in [
      '唱一首月亮代表我的心',
      '小鲸鱼，给我唱一下《月亮代表我的心》吧',
      '我想听你翻唱月亮代表我的心',
      '点歌：月亮代表我的心',
      '来一首月亮代表我的心',
    ]) {
      final request = SingingRequest.parse(text);
      expect(request?.title, '月亮代表我的心', reason: text);
      expect(request?.aCappella, false);
    }
  });
  test('进度、耗时和等唱好再发不生成点歌卡，带书名号保留本意', () {
    for (final text in [
      '唱到哪了', '你唱到哪里了？', '小鲸鱼，唱到哪一步了？',
      '唱一首歌要多久', '你唱一首歌大概需要多长时间？', '唱一首要几分钟啊',
      '唱红豆要多久？', '唱《红豆》还要多久', '唱好就发给我', '唱完了没有',
      '唱的进度怎么样了？', '唱得怎么样了', '唱过《红豆》吗？',
      '唱的怎么样了', '唱了多久了', '唱多久才能好？', '唱得咋样了',
    ]) {
      expect(SingingRequest.parse(text), isNull, reason: text);
    }
    expect(SingingRequest.parse('唱《要多久》')?.title, '要多久');
    expect(SingingRequest.parse('点歌《唱到哪里了》')?.title, '唱到哪里了');
    for (final text in ['唱王菲《红豆》', '播放王菲《红豆》']) {
      final song = SingingRequest.parse(text);
      expect(song?.artist, '王菲', reason: text);
      expect(song?.title, '红豆');
      expect(song?.replayOnly, text.startsWith('播放'));
    }
  });

  test('recognizes explicit dry vocals and preserves quoted song titles', () {
    expect(SingingRequest.parse('请清唱一首《となりのトトロ》')?.aCappella, true);
    expect(SingingRequest.parse('唱首月亮代表我的心，清唱版就好。')?.aCappella, true);
    expect(SingingRequest.parse('清唱《不要说话》，这次要带伴奏')?.aCappella, false);
    expect(SingingRequest.parse('给我唱《不要说话》')?.title, '不要说话');
    final qualified = SingingRequest.parse('能帮我唱王菲的《红豆》吗？');
    expect(qualified?.title, '红豆');
    expect(qualified?.artist, '王菲');
    expect(SingingRequest.parse('唱《月亮代表我的心》（清唱版）')?.aCappella, true);
    final unspaced = SingingRequest.parse('唱首《红豆》不要伴奏');
    expect(unspaced?.title, '红豆');
    expect(unspaced?.aCappella, true);
    expect(SingingRequest.parse('清唱王菲的《红豆》带伴奏')?.aCappella, false);
    expect(SingingRequest.parse('唱首歌声与微笑')?.title, '歌声与微笑');
    expect(SingingRequest.parse('点歌：歌会长大')?.title, '歌会长大');
    expect(SingingRequest.parse('唱一首歌会长大')?.title, '歌会长大');
    expect(SingingRequest.parse('唱首《怎么唱》')?.title, '怎么唱');
  });
  test(
    'explicitly distinguishes replay, new recording and ordinary feedback',
    () {
      expect(SingingRequest.parse('把上次唱的《西风颂》再发我')?.replayOnly, true);
      expect(SingingRequest.parse('把你上次唱的红豆再发我')?.title, '红豆');
      final replay = SingingRequest.parse('播放王菲的《红豆》清唱版');
      expect(replay?.artist, '王菲');
      expect(replay?.aCappella, true);
      expect(replay?.styleSpecified, true);
      expect(SingingRequest.parse('重新唱一首《西风颂》')?.forceNew, true);
      expect(SingingRequest.parse('上次唱的《西风颂》特别好听'), isNull);
    },
  );
  test('song options keep chorus, timestamps and vocal pitch independent', () {
    final chorus = SingingRequest.parse('清唱王菲的《红豆》的副歌，人声升八度');
    expect(chorus?.title, '红豆');
    expect(chorus?.artist, '王菲');
    expect(chorus?.segmentMode, 'chorus');
    expect(chorus?.aCappella, true);
    expect(chorus?.pitchMode, 'octave');
    expect(SingingRequest.parse('唱红豆的副歌')?.segmentMode, 'chorus');
    expect(SingingRequest.parse('只唱副歌《红豆》')?.segmentMode, 'chorus');
    final custom = SingingRequest.parse('唱《红豆》，原调，只唱0:49到1:26，清唱');
    expect(custom?.segmentMode, 'custom');
    expect(custom?.segmentStartMs, 49000);
    expect(custom?.segmentEndMs, 86000);
    expect(custom?.aCappella, true);
    expect(custom?.pitchSpecified, true);
    expect(SingingRequest.parse('唱《红豆的副歌》')?.title, '红豆的副歌');
    expect(SingingRequest.parse('唱《副歌》')?.segmentMode, 'full');
    expect(SingingRequest.parse('唱《红豆》，1:30到0:20'), isNull);
    expect(SingingRequest.parse('只唱副歌'), isNull);
    final replay = SingingRequest.parse('播放《红豆》的副歌，人声升八度');
    expect(replay?.replayOnly, true);
    expect(replay?.segmentSpecified, true);
    final trailingReplay = SingingRequest.parse('把上次唱的《红豆》的副歌再发我');
    expect(trailingReplay?.replayOnly, true);
    expect(trailingReplay?.segmentMode, 'chorus');
    expect(replay?.pitchSpecified, true);
  });
  test('segment replies are explicit and validate minutes and seconds', () {
    expect(SingingRequest.parseSegmentReply('那就改唱整首吧')?.fullSong, true);
    expect(SingingRequest.parseSegmentReply('只唱从0：49到1:26'), (
      fullSong: false,
      startMs: 49000,
      endMs: 86000,
    ));
    for (final answer in [
      '好',
      '是',
      '整首很好听',
      '从1:30到0:30',
      '0:60到1:20',
      '0:00到0:00',
    ]) {
      expect(SingingRequest.parseSegmentReply(answer), isNull, reason: answer);
    }
  });
  test('ordinary discussion, negatives and unnamed requests stay in chat', () {
    for (final text in [
      '别唱月亮代表我的心',
      '她唱了一首月亮代表我的心',
      '我在听月亮代表我的心',
      '你唱过《月亮代表我的心》吗',
      '能唱歌吗？',
      '唱好了吗',
      '唱好了没',
      '唱了吗',
      '唱完没',
      '唱完了吗',
      '唱歌单',
      '你唱的是什么歌',
      '你会唱《月亮代表我的心》吗',
      '你唱歌需要多长时间？',
      '唱歌需要联网吗？',
      '你唱歌会累吗？',
      '唱歌要用哪个模型？',
      '唱歌功能支持哪些格式？',
      '唱《月亮代表我的心》的人是谁',
      '唱歌的时候心情好',
      '你唱歌真好听',
      '来一首古诗',
      '来一首藏头诗',
      '唱红豆的时候遇到了什么',
      '唱月亮代表我的心就算了',
      '唱什么都行',
      '唱一首歌给我听',
      '唱这首歌怎么样',
      '“唱首月亮代表我的心”是我刚才举的例子。',
    ]) {
      expect(SingingRequest.parse(text), isNull, reason: text);
    }
  });
}
