import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/core/grounding/grounding_snapshot.dart';
import 'package:ai_companion_localfirst/core/grounding/proactive_grounding_guard.dart';

GroundingSnapshot snapshot({required bool userSpokeAfterAssistant}) {
  final now = DateTime(2026, 8, 12, 20, 0);
  return GroundingSnapshot(
    nowLocal: now,
    utcOffset: const Duration(hours: 8),
    weekday: DateTime.wednesday,
    daypart: GroundingDaypart.evening,
    lastUserMessageId: 'u1',
    lastAssistantMessageId: 'a1',
    lastUserAt: now.subtract(const Duration(minutes: 30)),
    lastAssistantAt: now.subtract(const Duration(minutes: 25)),
    lastUserAnswered: true,
    pendingUserTurn: false,
    userSpokeAfterLastAssistant: userSpokeAfterAssistant,
    assistantMessagesSinceLastUser: 1,
    proactiveMessagesSinceLastUser: 0,
    lastAssistantWasProactive: false,
    minutesSinceLastUser: 30,
    minutesSinceLastAssistant: 25,
  );
}

void main() {
  test('a share establishes its action and caption, never a new claim from an old conversation', () {
    final grounding = snapshot(userSpokeAfterAssistant:false);
    bool text(String value,{String note=''}) => ProactiveGroundingGuard.evaluate(
        grounding:grounding,text:value,sharedVideoNote:note).allowed;
    bool thought(String value,{String note=''}) => ProactiveReasoningGroundingGuard.evaluate(
        grounding:grounding,reasoning:value,sharedVideoNote:note,lastUserText:'明天聊天').allowed;
    expect(text('你刚才发我那段视频我收到了。'),true);
    expect(thought('用户刚发给我一条海边的视频，我看看。'),true);
    expect(text('你刚才说「听听最后的风声」，我记着。',note:'听听最后的风声'),true);
    expect(text('你刚才说要辞职，我没听错吧？'),false);
    expect(thought('用户刚说他要辞职，得回答一下。'),false);
    final first=ConversationGroundingPolicy.build(now:DateTime.now(),recent:const []);
    expect(ProactiveGroundingGuard.evaluate(grounding:first,text:'你刚才说要辞职。',sharedVideoNote:'').allowed,false);
    expect(ProactiveReasoningGroundingGuard.evaluate(grounding:first,reasoning:'用户刚说他要辞职。',sharedVideoNote:'').allowed,false);
    expect(thought('当前用户输入是明天聊天'),false);
    expect(text('你刚才发我语音说你要去看这个视频。'),false);
    expect(text('你刚才说听听最后的风声然后辞职。',note:'听听最后的风声'),false);
  });
  test('blocks invented recent user speech while user is actually silent', () {
    final result = ProactiveGroundingGuard.evaluate(
      grounding: snapshot(userSpokeAfterAssistant: false),
      text: '你刚才说了句“是我”，我还在想那句话。',
    );
    expect(result.allowed, isFalse);
    expect(result.reason, 'invented_recent_user_speech');
  });

  test('does not block a grounded fresh-user-turn context', () {
    final result = ProactiveGroundingGuard.evaluate(
      grounding: snapshot(userSpokeAfterAssistant: true),
      text: '你刚才说的那句我看到了。',
    );
    expect(result.allowed, isTrue);
  });

  test('ordinary new proactive opening remains allowed during silence', () {
    final result = ProactiveGroundingGuard.evaluate(
      grounding: snapshot(userSpokeAfterAssistant: false),
      text: '突然有点想你，就过来轻轻碰你一下。',
    );
    expect(result.allowed, isTrue);
  });


  reasoningGuardTests();
  memoryTemporalGuardTests();
}

void memoryTemporalGuardTests() {
  test('old memory cannot be rewritten as something happening just now', () {
    final result = ProactiveMemoryTemporalGuard.evaluate(
      text: '刚才还在调试呆毛动画什么的。',
      sourceIsMemory: true,
      lastEvidenceAt: DateTime.utc(2026, 8, 31, 2),
      now: DateTime.utc(2026, 9, 4, 17),
    );
    expect(result.allowed, isFalse);
    expect(result.reason, 'stale_memory_as_recent_activity');
  });

  test('remembering an old event now remains naturally speakable', () {
    final result = ProactiveMemoryTemporalGuard.evaluate(
      text: '刚才忽然想起你前几天调呆毛的事。',
      sourceIsMemory: true,
      lastEvidenceAt: DateTime.utc(2026, 8, 31, 2),
      now: DateTime.utc(2026, 9, 4, 17),
    );
    expect(result.allowed, isTrue);
  });

  test('non-memory thoughts do not receive the memory time restriction', () {
    final result = ProactiveMemoryTemporalGuard.evaluate(
      text: '刚才还在想要不要逗你一下。',
      sourceIsMemory: false,
      now: DateTime.utc(2026, 9, 4, 17),
    );
    expect(result.allowed, isTrue);
  });
}

void reasoningGuardTests() {
  test('reasoning guard blocks replying to answered hello as current turn', () {
    final result = ProactiveReasoningGroundingGuard.evaluate(
      grounding: snapshot(userSpokeAfterAssistant: false),
      reasoning: '需要回复用户的“你好”，语气自然一点。',
      lastUserText: '你好',
    );
    expect(result.allowed, isFalse);
    expect(result.reason, 'reasoning_replied_answered_history');
  });

  test('reasoning guard allows remembering old hello without treating it as current', () {
    final result = ProactiveReasoningGroundingGuard.evaluate(
      grounding: snapshot(userSpokeAfterAssistant: false),
      reasoning: '不能继续回复用户的“你好”。这是主动联系，应该从当前想念出发。',
      lastUserText: '你好',
    );
    expect(result.allowed, isTrue);
  });

  test('reasoning guard allows proactive desire reasoning', () {
    final result = ProactiveReasoningGroundingGuard.evaluate(
      grounding: snapshot(userSpokeAfterAssistant: false),
      reasoning: '当前 attachment 有些高，可以主动轻轻说一句想他。',
      lastUserText: '你好',
    );
    expect(result.allowed, isTrue);
  });
}
