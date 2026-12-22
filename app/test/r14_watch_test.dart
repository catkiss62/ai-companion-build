import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_topic_evidence.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/memory_item.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  TopicProgress? view(String words) =>
      ProactiveTopicEvidence.progressIn(words, viewing: true);

  test('R14 scope is local to the finished part, not a different clause', () {
    for (final words in [
      '刚看完两集', '前十集看完了', '第10集看完了', '看完第十集了',
      '这季看完了', '追完了三季', '上半季刷完了', '看完 12 话了',
      '这季最后一集看完了', '第一季全部看完了', '全剧很长，我才看完前两集',
    ]) {
      expect(view(words), TopicProgress.ongoing, reason: words);
    }
    for (final words in [
      '全剧看完了', '整部追完了', '刷完了全集', '大结局看完了',
      '最后一集看完了', '我看完最后一话了', '看完了，结尾挺意外',
      '《明天的第一集》看完了', '昨天只看了两集，今天终于把全剧看完了',
    ]) {
      expect(view(words), TopicProgress.completed, reason: words);
    }
  });

  test('R14 planned completion is not an event, attribution stays intact', () {
    for (final words in [
      '我明天再看完吧', '下周把《潮汐邮局》追完', '我今晚再刷完', '过两天看完大结局',
      '我还没看完', '你看完了吗？', '朋友阿明昨天已经看完了',
    ]) {
      expect(view(words), isNot(TopicProgress.completed), reason: words);
    }
    expect(view('我和朋友一起看完了'), TopicProgress.completed);
    expect(view('看完了，明天再聊'), TopicProgress.completed);
    expect(ProactiveTopicEvidence.progressIn('作业做完了', viewing: false),
        TopicProgress.completed);
  });

  for (final phrase in [
    '刚看完两集', '前十集看完了', '这季看完了', '我明天再看完吧', '大结局看完了',
  ]) {
    test('R14 ordinary and named evidence use the same scope for $phrase', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      final start = DateTime(2026, 11, 12, 23);
      final now = DateTime(2026, 11, 18, 18);
      const cue = '《潮汐邮局》看到第十集';
      await db.insertMessage(ChatMessage(
          id: 'progress', role: 'user', content: cue, createdAt: start));
      await db.insertMessage(ChatMessage(id: 'reply', role: 'user',
          content: phrase, createdAt: start.add(const Duration(minutes: 30))));
      final seed = MemoryItem(id: 'old', kind: 'event',
          content: '用户看电视剧潮汐邮局到第十集', importance: .7,
          createdAt: start, updatedAt: now, lastEvidenceAt: start,
          evidenceTimeKnown: true, actorKey: 'user', factState: 'ongoing',
          sourceUserMessageId: 'progress');
      final fence = (await db.captureBrainWorkFence(
          settingKeys: ['conversation_context_reset_at']))!;
      for (final named in [false, true]) {
        final result = await ProactiveTopicEvidence(db).read(
            fence: fence, cue: cue, now: now,
            seed: named ? null : seed, namedQuestion: named);
        expect(result.completed, phrase == '大结局看完了', reason: 'named=$named');
        if (phrase != '我明天再看完吧') {
          expect(result.prompt, contains(phrase));
          if (!result.completed) expect(result.prompt, contains('"status":"ongoing"'));
        }
      }
      expect(await (await db.database).query('memory_items'), isEmpty);
    });
  }
}
