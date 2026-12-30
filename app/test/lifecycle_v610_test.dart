import 'package:ai_companion_localfirst/core/ai/prompt_builder.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/proactive_topic_evidence.dart';
import 'package:ai_companion_localfirst/core/memory/memory_lifecycle_policy.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('ambiguity never asserts completion, cancellation or deferral', () {
    expect(MemoryLifecyclePolicy.blocksInferredClosure('你现在信了吧哈哈。'), isFalse);
    for (final text in [
      '什么时候能做完？', '做完了？', '到底做完没', '已经完成了吗', '是否取消',
      '我打算明天做完', '等我做完再说', '我不是没做完', '我不想推迟了', '如果顺利，我就取消了', '我没时间做完',
      '我没取消，照旧', '我没有放弃', '我不想取消', '我只是想问能不能取消',
      '我还在办公室', '我还要喝点水', '今天正在下雨', '刚开始做', '我还差一点',
      '群友小李说“我完成了”', '我同事小李已经搞定了', '她说，已经完成了',
      '你刚才说你完成了', '做好准备', '完成后再跟我说', '帮我取消订单',
      '等我做完了再说', '没取消，别再问', '不想聊这个了', '别再问了',
      '等报告做完了，咱们再去吃火锅。', '等报告做完了再去吃火锅。',
      '先等照片做好了，我们再寄。', '如果报告做完了，咱们再去吃火锅。',
    ]) {
      expect(MemoryLifecyclePolicy.isExplicitCompletion(text), isFalse, reason:text);
      expect(MemoryLifecyclePolicy.isExplicitCancellation(text), isFalse, reason:text);
      expect(MemoryLifecyclePolicy.isExplicitDeferral(text), isFalse, reason:text);
      expect(MemoryLifecyclePolicy.blocksInferredClosure(text), isTrue, reason:text);
    }
    for (final text in ['我已经做好了', '终于完成了报告', '我做完了，你忘了吗？',
        '已经搞定', '昨天还没完成，不过今天我已经完成了', '已经完成！',
        '报告做完了。', '等了半天终于做完了。']) {
      expect(MemoryLifecyclePolicy.isExplicitCompletion(text),isTrue,reason:text);
      expect(MemoryLifecyclePolicy.blocksInferredClosure(text),isFalse,reason:text);
    }
    for (final text in ['我已取消', '周六的计划取消了', '这个不做了', '我放弃了']) {
      expect(MemoryLifecyclePolicy.isExplicitCancellation(text),isTrue,reason:text);
    }
    for (final text in ['我晚点再做','我先不做了','这件事暂时搁置']) {
      expect(MemoryLifecyclePolicy.isExplicitDeferral(text), isTrue, reason:text);
      expect(MemoryLifecyclePolicy.isExplicitCancellation(text), isFalse,reason:text);
    }
  });

  test('uncertainty is distinct from rescheduling or asking to stop', () {
    for (final text in ['等报告做完了', '朋友说快递取了', '是不是已经拿到？', '如果改到明天']) {
      expect(MemoryLifecyclePolicy.nonAssertion(text), isTrue, reason:text);
    }
    for (final text in ['你别再提醒我', '小夜灯快递改到明天了', '快递还没取']) {
      expect(MemoryLifecyclePolicy.nonAssertion(text), isFalse, reason:text);
    }
  });

  test('provisional wording and reported speech cannot become terminal facts', () {
    for (final text in ['用户打算明天做完', '我没取消，照旧', '项目还没完成', '群友说“我做完了”',
        '等报告做完了，咱们再去吃火锅。']) {
      final state = MemoryLifecyclePolicy.derive(kind:'user_profile',
        semanticType:'current_fact', temporalScope:'scheduled', content:text,
        importance:.8, proposedFactState:'completed');
      expect(state.factState, 'ongoing', reason:text);
    }
    expect(MemoryLifecyclePolicy.derive(kind:'user_profile',
      semanticType:'current_fact', temporalScope:'ongoing', content:'用户已经做完了',
      importance:.8, proposedFactState:'ongoing').factState,'completed');
  });

  test('a named third party does not establish the owner’s progress', () {
    for (final text in ['群友小李追完《潮汐邮局》了','我同事小李把《潮汐邮局》看完了',
        '朋友阿明昨天已经看完了','同事小左说，昨天看完了']) {
      expect(ProactiveTopicEvidence.progressIn(text, viewing:true), isNull, reason:text);
    }
    expect(ProactiveTopicEvidence.progressIn('我和朋友一起看完了', viewing:true),
        TopicProgress.completed);
    expect(ProactiveTopicEvidence.progressIn('我把《潮汐邮局》看完了', viewing:true),
        TopicProgress.completed);
    expect(ProactiveTopicEvidence.progressIn('等我做完了再说', viewing:false),
        isNot(TopicProgress.completed));
    expect(ProactiveTopicEvidence.progressIn('我先不做了', viewing:false),
        isNot(TopicProgress.cancelled));
    expect(ProactiveTopicEvidence.progressIn('这个不做了', viewing:false),
        TopicProgress.cancelled);
  });

  test('the actual chat prompt omits false state directives and keeps clear ones', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final db=await AppDatabase.createForTesting(databaseFactoryFfi);
    addTearDown(() => db.closeForTesting());
    Future<String> directive(String text, {String? augmented}) async {
      final msg=ChatMessage(id:'user',role:'user',content:text,createdAt:DateTime.now());
      final build = await PromptBuilder(db).buildChatPrompt(latestUserText:augmented ?? text,
          responseUserText:text,
          recent:[msg],desire:await db.loadDesire(),thoughts:const [],historicalWebIds:const []);
      expect(build.messages.last['role'], 'user');
      expect(build.messages.last['content'].toString(), contains(text));
      expect(build.messages.toString(), isNot(contains('用户明确报告了某件事已经完成')));
      return build.messages.where((m) => m['role']=='system' &&
          m['content'].toString().contains('【本轮事项状态】')).map((m)=>m['content']).join();
    }
    for (final text in ['什么时候能做完？', '我打算明天做完', '我没取消，照旧',
        '群友小王说，已经做完了', '我还在办公室', '等报告做完了，咱们再去吃火锅。']) {
      expect(await directive(text), isEmpty, reason:text);
    }
    expect(await directive('看看这张图', augmented:'截图里写着报告已经做完了'), isEmpty);
    expect(await directive('还没做好'), contains('尚未完成'));
    expect(await directive('我已经做完了'), contains('已经完成'));
    expect(await directive('我已经取消了'), contains('取消'));
    expect(await directive('明天再弄'), contains('推迟'));
  });
}
