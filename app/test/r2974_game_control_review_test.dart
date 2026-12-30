import 'package:ai_companion_localfirst/core/agent/game_control_review.dart';
import 'package:ai_companion_localfirst/core/agent/turn_task_intent.dart';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 12, 30);
  CedarGameSession save(String id, String title, CedarActivityPhase phase) =>
      CedarGameSession(id: 'save-$id', gameId: id, gameTitle: title,
          guide: 'solo', guideComplete: true, mode: CedarParticipationMode.solo,
          phase: phase, updatedAt: now);
  GameControlReview review(String text, {
    CedarActivityPhase phase = CedarActivityPhase.active,
    String active = 'bar',
    bool empty = false,
  }) => GameControlReview(text: text,
      catalog: 'bar·空杯俱乐部，酒馆·tester | fishing·海边钓鱼·tester | eco·瓶中生态·tester',
      state: CedarToyActivityState(updatedAt: now, activeGameId: empty ? '' : active,
          sessions: empty ? const {} : {
            'bar': save('bar', '空杯俱乐部', phase),
            'fishing': save('fishing', '海边钓鱼', CedarActivityPhase.paused),
          }));
  TurnTaskIntent vote(String action, {String game = 'bar', String? session,
      bool reviewed = false, bool unresolved = false}) =>
      TurnTaskIntent(available: true, gameAction: action, gameId: game,
          sessionId: session ?? 'save-$game',
          unresolvedFields: unresolved ? const {'task_game'} : const {},
          actionResolution: reviewed ? 'joint_agent_review' : '');
  const paused = CedarActivityPhase.paused;

  test('a clear matching control is cheap, conflicts and omissions need one review', () {
    for (final text in ['先暂停这局，歌就不用了', '可以帮我暂停一下吗？', '能暂停吗？那就先暂停吧']) {
      final policy = review(text);
      expect(policy.needsReview(vote('pause')), isFalse, reason: text);
      expect(policy.permits(vote('pause')), isTrue, reason: text);
      expect(policy.blocksPlay(vote('pause')), isTrue);
      for (final wrong in ['none', 'play', 'resume', 'pause_and_release']) {
        expect(policy.needsReview(vote(wrong)), isTrue, reason: '$text / $wrong');
        expect(policy.blocksPlay(vote(wrong)), isTrue);
      }
      expect(policy.needsReview(vote('pause', unresolved:true)), isTrue);
      expect(policy.permits(vote('pause', unresolved:true)), isFalse);
      expect(policy.permits(vote('pause_and_release', reviewed:true)), isFalse);
    }
    expect(review('暂停并让出').permits(vote('pause_and_release')), isTrue);
    expect(review('暂停这局，停止制作贺卡作品。').permits(vote('pause')), isTrue);
    expect(review('暂停这局，换个游戏吧').needsReview(vote('pause')), isTrue);
    expect(review('暂停这局，明天换个游戏').permits(vote('pause_and_release')), isFalse);
  });

  test('a reviewer cannot turn a quote, denial, withdrawal or question into a write', () {
    for (final text in ['请问游戏能暂停吗？', '能不能暂停一下？', '暂停游戏，算了，别停',
      '这局先不要暂停', '他说“先暂停游戏”', '> 请暂停这局', '游戏的暂停按钮在哪',
      '如果暂停游戏会怎样', '暂停一下音乐', '暂停拉拉米山谷游戏',
      '我刚才暂停了这局游戏。', '我发现这局游戏暂停了。', '请暂停游戏里的音乐']) {
      expect(review(text).permits(vote('pause', reviewed:true)), isFalse, reason:text);
    }
    for (final text in ['不要恢复这局', '别取消暂停', '这局先别继续玩', '游戏可以恢复吗？', '恢复游戏，算了',
      '有人说「恢复游戏，继续玩」', '明天恢复游戏', '恢复游戏后会怎么样？']) {
      final policy = review(text, phase:paused);
      expect(policy.permits(vote('resume', reviewed:true)), isFalse, reason:text);
      expect(policy.blocksPlay(vote('play')), isTrue, reason:text);
    }
  });

  test('a mention near a game cannot directly authorize a control', () {
    final policy = review('这局游戏暂停挺好');
    expect(policy.permits(vote('pause')), isFalse);
    expect(policy.needsReview(vote('pause')), isTrue);
  });

  test('only an existing, matching, eligible save can be controlled', () {
    final policy = review('恢复空杯俱乐部', phase:paused);
    for (final wrong in [vote('resume', session:''), vote('resume', session:'stale'),
      vote('resume', game:'fishing', reviewed:true)]) {
      expect(policy.permits(wrong), isFalse);
      expect(policy.blocksPlay(wrong), isTrue);
    }
    expect(review('恢复瓶中生态', phase:paused).permits(vote('resume', reviewed:true)), isFalse);
    expect(review('恢复钓鱼').permits(vote('resume', game:'fishing')), isTrue);
    expect(review('恢复这局', phase:paused, active:'').permits(vote('resume')), isFalse);
    expect(review('暂停这局').permits(vote('pause', game:'fishing')), isFalse);
    expect(review('暂停这局', phase:CedarActivityPhase.completed).permits(vote('pause')), isFalse);
    expect(review('恢复游戏', empty:true).needsReview(vote('resume')), isFalse);
    expect(review('恢复游戏', empty:true).permits(vote('resume')), isFalse);
  });

  test('resuming alone grants neither a game move nor a timer', () {
    final resume = vote('resume');
    for (final text in ['恢复空杯俱乐部', '只恢复这局游戏', '恢复这局，明天继续玩']) {
      final only = review(text, phase:paused);
      expect(only.permits(resume), isTrue, reason:text);
      expect(only.blocksPlay(resume), isTrue, reason:text);
    }
    final step = review('恢复空杯俱乐部，继续把客人招呼好。', phase:paused);
    expect(step.needsReview(resume), isFalse);
    expect(step.permits(resume), isTrue);
    expect(step.blocksPlay(resume), isFalse);
    final invitation = review('现在去空杯俱乐部玩半小时。', phase:paused);
    expect(invitation.needsReview(resume), isTrue);
    expect(invitation.permits(resume), isFalse);
    expect(invitation.permits(vote('resume', reviewed:true)), isTrue);
    expect(invitation.blocksPlay(vote('resume', reviewed:true)), isFalse);
  });

  test('a refused play duration cannot add a move or timer to a valid resume', () {
    const resume = TurnTaskIntent(available:true, gameAction:'resume',
        gameId:'bar', sessionId:'save-bar', minutes:30, durationText:'半小时');
    for (final text in ['只恢复这局，别玩半小时', '只恢复这局，不要玩半小时',
      '只恢复这局，不用玩半小时', '只恢复这局，不必玩半小时',
      '只恢复这局，不需要玩半小时', '只恢复这局，无需玩半小时',
      '只恢复这局，不用再玩半小时', '只恢复这局，不必继续玩半小时',
      '只恢复这局，不可以再玩一局']) {
      final policy = review(text, phase:paused);
      expect(policy.permits(resume), isTrue, reason:text);
      expect(policy.blocksPlay(resume), isTrue, reason:text);
      expect(policy.blocksPlay(vote('resume', reviewed:true)), isTrue, reason:text);
      expect(policy.blocksPlay(vote('play')), isTrue, reason:text);
    }
    expect(review('恢复这局，继续玩半小时', phase:paused).blocksPlay(resume), isFalse);
  });

  test('same-save invitation still needs present play and its real duration', () {
    const intent = TurnTaskIntent(available:true, gameAction:'resume',
        gameId:'bar', sessionId:'save-bar', actionResolution:'same_target_play_resume',
        invitationCanResolveAction:true, minutes:30, durationText:'半个小时');
    final now = review('修好了，酒馆可以用了，去玩半个小时吧',phase:paused);
    expect(now.needsReview(intent), isFalse);
    expect(now.permits(intent), isTrue);
    expect(now.blocksPlay(intent), isFalse);
    for (final text in ['只恢复这局', '别去玩半个小时', '明天去玩半个小时吧', '去玩十分钟']) {
      expect(review(text,phase:paused).blocksPlay(intent), isTrue, reason:text);
    }
  });

  test('ordinary play and conversation do not incur an additional decision', () {
    for (final text in ['去空杯俱乐部把客人招呼好。', '玩一局钓鱼吧', '空杯俱乐部这个名字真好听。',
      '暂停做作品，去玩游戏', '别继续画了，去玩一局游戏吧']) {
      final policy = review(text, phase:paused);
      expect(policy.needsReview(vote('none')), isFalse, reason:text);
      expect(policy.needsReview(vote('play')), isFalse, reason:text);
      expect(policy.blocksPlay(vote('play')), isFalse, reason:text);
    }
  });

  test('leave invitations to the Agent, veto actual refusals', () {
    for (final text in ['要不要去玩半小时？', '想不想继续玩？', '能不能再玩一局？',
      '要不要玩半小时？', '可不可以再玩一局？', '不要修改作品，玩一局钓鱼吧',
      '不用做修改，玩一局钓鱼吧', '需不需要玩半小时？', '用不用玩一局？']) {
      expect(review(text).blocksPlay(vote('play')), isFalse, reason:text);
    }
    for (final text in ['不要去玩半小时', '别继续玩', '不想再玩了', '你不能去玩',
      '不要玩半小时', '别玩半小时', '不许玩一局', '不可以再玩一局', '不可以去玩半小时',
      '不用玩半小时', '不必玩一局', '不需要玩十分钟', '无需玩半小时']) {
      expect(review(text).blocksPlay(vote('play')), isTrue, reason:text);
    }
  });
}
