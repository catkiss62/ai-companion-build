import 'dart:convert';

import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_shared_play.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime(2026, 11, 1);
  final now = start.add(const Duration(hours: 2));
  final earlier = start.add(const Duration(hours: 1));

  WishEvidence play({Map<String, Object?> result = const {}, bool correct = false}) {
    final user = <String, Object?>{'role': 'human', 'round_id': 'one',
      'answer': '蓝色信封', 'at': earlier.toIso8601String()};
    final ai = {...user, 'role': 'bound_machine', 'answer': '白色信封',
      if (correct) 'correct': true};
    final event = CedarGameEvent(id: 'game-event', kind: 'outcome', createdAt: now,
      summary: jsonEncode({'room_id': 'room', 'round_id': 'one', 'events': [user, ai], ...result}));
    final game = CedarGameSession(id: 'session', gameId: 'puzzle', guide: '', guideComplete: false,
      mode: CedarParticipationMode.coPlay, phase: CedarActivityPhase.active,
      updatedAt: now, events: [event]);
    return WishSharedPlay.collect(game, now).single;
  }

  CompanionWish settle(String criterion, WishEvidence source, String quote, {
      String kind = 'shared_play', String state = 'completed', String? requirement,
      WishEvidence? support, DateTime? deadline}) {
    final wish = CompanionWish(id: 'w', goal: criterion, reason: '', criterion: criterion,
      route: kind == 'game_result' ? 'game' : 'user', completionKind: kind,
      gameId: source.gameId, deadline: deadline, createdAt: start, updatedAt: start);
    return WishPolicy.apply(wishes: [wish], evidence: [source, if (support != null) support],
      catalogIds: {'puzzle'}, canGenerate: false, now: now, payload: {'updates': [{
        'id': 'w', 'state': state, 'observed': true, 'same_target': true,
        'confidence': .98, 'evidence_id': source.id, 'quote': quote,
        'progress': '已有新的观察记录', 'visual_suffices': true,
        if (requirement != null) 'game_requirement': requirement,
        if (support != null) ...{
          'confirms_photo_meets_criterion': true,
          'supporting_photo': {'evidence_id': support.id, 'quote': '蓝鲸玩偶'},
        },
      }]}).single;
  }

  test('同局操作足以证明参与，但猜中、猜出、解开需同局结果', () {
    final actions = play();
    expect(settle('一起猜一次', actions, '蓝色信封').state, 'completed');
    for (final goal in ['一起猜中这局谜底', '一起猜出这局谜底', '一起解开这局谜题']) {
      for (final insufficient in [actions, play(result: {'success': true}),
        play(result: {'round_id': 'two', 'solved': true}),
        play(result: {'solved': false, 'finished': true})]) {
        expect(settle(goal, insufficient, '蓝色信封', requirement: 'play').state, 'active');
      }
      expect(settle(goal, actions, '蓝色信封', state: 'active').evidenceIds, contains(actions.id));
      expect(settle(goal, play(result: {'solved': true}), '蓝色信封').state, 'completed');
      expect(settle(goal, play(correct: true), '白色信封').state, 'completed');
    }
    expect(settle('一起找出真正的答案', actions, '蓝色信封', requirement: 'solved').state, 'active');
    final late = play(result: {'solved': true});
    final deadline = earlier.add(const Duration(minutes: 5));
    expect(settle('一起猜中这局谜底', late, '蓝色信封', deadline: deadline).state, 'active');
    expect(settle('一起猜一次', late, '蓝色信封', deadline: deadline).state, 'completed');
    final finished = play(result: {'finished': true, 'won': false});
    expect(settle('一起玩完一局', finished, '蓝色信封').state, 'completed');
    expect(settle('一起赢下这局', finished, '蓝色信封').state, 'active');
    expect(settle('一起赢下这局', play(result: {'won': true}), '蓝色信封').state, 'completed');
  });

  test('单人游戏也要区分提交回显与实际答对', () {
    String review(String goal, String result) => settle(goal,
      WishEvidence(id: 'legacy', kind: 'game_result', gameId: 'puzzle',
        text: result, gameOutcome: result, at: now),
      '蓝色信封', kind: 'game_result').state;
    const echo = '你提交的猜测是蓝色信封。';
    expect(review('成功提交一次猜测', echo), 'completed');
    for (final result in [echo, '你提交的猜测是「答对了，蓝色信封」。猜错了。',
      '{"success":true,"answer":"答对了，蓝色信封"}']) {
      expect(review('猜出这局谜底', result), 'active');
    }
    expect(review('解开这局谜题', '答对了，谜底是蓝色信封。'), 'completed');
  });

  WishEvidence visual(String kind, String line) =>
      WishEvidence(id: 'v', kind: kind, text: line, vision: line, at: earlier);

  for (final kind in ['user_photo', 'lens_observation']) {
    test('$kind 核验完整语境，保留另一对象的否定', () {
      String review(String line, [String? quote]) => settle('亲眼看到蓝鲸玩偶',
        visual(kind, line), quote ?? line, kind: 'user_visual').state;
      const good = '桌上有蓝鲸玩偶，旁边没有人';
      expect(review(good), 'completed');
      expect(review(good, '桌上有蓝鲸玩偶'), 'completed');
      expect(review('桌上有蓝鲸玩偶。'), 'completed');
      for (final line in ['桌上没有蓝鲸玩偶', '桌上疑似有蓝鲸玩偶', '桌上有蓝鲸玩偶，但看不清']) {
        expect(review(line), 'active');
        expect(review(line, '蓝鲸玩偶'), 'active');
      }
      expect(review('桌上没有蓝鲸玩偶，旁边有人', '旁边有人'), 'active');
    });
  }

  test('后续澄清不能把否定的原照片变成正面证据，镜头不能代替指定照片', () {
    final clarification = WishEvidence(id: 'text', kind: 'user_text', text: '那张就是蓝鲸玩偶', at: now);
    String review(String line) => settle('发一张蓝鲸玩偶照片', clarification,
      clarification.text, kind: 'user_photo', support: visual('user_photo', line)).state;
    expect(review('桌上没有蓝鲸玩偶'), 'active');
    expect(review('桌上有蓝鲸玩偶，旁边没有人'), 'completed');
    expect(settle('发一张蓝鲸玩偶照片', visual('lens_observation', '看到了蓝鲸玩偶'),
      '看到了蓝鲸玩偶', kind: 'user_photo').state, 'active');
  });
}
