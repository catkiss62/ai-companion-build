import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/features/singing/singing_request.dart';

void main() {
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
  test('recognizes explicit dry vocals and preserves quoted song titles', () {
    expect(SingingRequest.parse('请清唱一首《となりのトトロ》')?.aCappella, true);
    expect(SingingRequest.parse('唱首月亮代表我的心，清唱版就好。')?.aCappella, true);
    expect(SingingRequest.parse('清唱《不要说话》，这次要带伴奏')?.aCappella, false);
    expect(SingingRequest.parse('给我唱《不要说话》')?.title, '不要说话');
    expect(SingingRequest.parse('能帮我唱王菲的《红豆》吗？')?.title, '王菲的红豆');
    expect(SingingRequest.parse('唱《月亮代表我的心》（清唱版）')?.aCappella, true);
  });
  test('ordinary discussion, negatives and unnamed requests stay in chat', () {
    for (final text in [
      '别唱月亮代表我的心',
      '她唱了一首月亮代表我的心',
      '我在听月亮代表我的心',
      '你唱过《月亮代表我的心》吗',
      '能唱歌吗？',
      '你唱的是什么歌',
      '你会唱《月亮代表我的心》吗',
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
