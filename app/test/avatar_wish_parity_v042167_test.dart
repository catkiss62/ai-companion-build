import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_store.dart';
import 'package:ai_companion_localfirst/core/ai/caicai_motion_planner.dart';
import 'package:ai_companion_localfirst/core/ai/background_cost_policy.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_motion_planner.dart';
import 'package:ai_companion_localfirst/core/ai/jev_decision_gateway.dart';
import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_review_material.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('real wish refresh accepts a shared non-game intention and keeps history as dedup only', () async {
    final db = await AppDatabase.createForTesting(databaseFactoryFfi);
    try {
      await db.setSetting(BackgroundCostPolicy.enabledKey, '0');
      final now = DateTime.utc(2026, 11, 3, 13);
      await db.insertMessage(ChatMessage(id: 'cloud', role: 'user',
        content: '今天窗外的云像小鲸鱼，想跟你一起看看。', createdAt: now.subtract(const Duration(minutes: 1))));
      final store = WishStore(db); await store.initialize();
      final old = CompanionWish(id: 'closed', goal: '想在旧游戏里得到一朵花', reason: '旧好奇',
        route: 'game', criterion: '实际获得花朵回执', baseline: 'LONG_OLD_RECEIPT',
        state: 'completed', createdAt: now.subtract(const Duration(days: 3)), updatedAt: now);
      expect(await store.save([old], expected: await db.getSetting(WishStore.stateKey) ?? '',
        fence: (await db.captureBrainWorkFence())!), true);
      expect(await WishEngine(db, reviewer: (material) async {
        expect(material['wishes'], isEmpty);
        expect((material['wish_history'] as List).single['goal'], old.goal);
        expect(jsonEncode(material), isNot(contains('LONG_OLD_RECEIPT')));
        final source = (material['sources'] as List).where((e) => e['kind'] == 'user_text').first;
        return {'updates': [], 'new_wish': {'goal': '想和你一起记住窗外像鲸鱼的云', 'reason': '你提起窗外的云让我也想看',
          'route': 'user', 'criterion': '用户实际分享看到的云朵形状', 'completion_kind': 'user_text', 'companion_action': 'discussion',
          'source_ids': [source['id']]}};
      }).maybeRefresh(now: now), true);
      final saved = await store.load();
      expect(saved.first.route, 'user');expect(saved.last.toJson(), old.toJson());
      final diagnostic = jsonDecode((await db.getSetting(WishEngine.diagnosticKey))!);
      expect(diagnostic['active_routes']['user'], 1);
      expect(diagnostic['dedup_history'], 1);
      expect(diagnostic['source_kinds']['user_text'], greaterThanOrEqualTo(1));
    } finally { await db.closeForTesting(); }
  });
  test('DeepSeek exposes complete presets and the same visible beat template as Caicai', () async {
    Map? sent;
    final gateway = JevDecisionGateway(enabledReader: () async => true,
      keyReader: () async => 'synthetic', clientFactory: () => MockClient((request) async {
        sent = jsonDecode(request.body) as Map;
        return http.Response('{}', 503);
      }));
    final parameters = <String, dynamic>{for (final channel in DeepseekMotionPlanner.channels.values)
      for (final option in channel.values) for (final id in option.keys)
        id: {'min': id.contains('Open') ? 0 : -30, 'max': id.contains('Open') ? 1.5 : 30}};
    await DeepseekMotionPlanner(gateway: gateway).plan(user: '让我看看你的反应',
      reply: '哼，你再说一遍？', emotion: 'playful', spokenText: '哼，你再说一遍？', parameters: parameters);
    final questions = sent!['questions'] as Map;
    for (final prefix in ['', 'speech0_']) {
      expect(questions.keys,containsAll(['${prefix}face_use','${prefix}wink_use','${prefix}comic',
        for(final id in DeepseekMotionPlanner.effectIds.values) '${prefix}effect_$id']));
      expect(questions['${prefix}face_use']['instructions'],contains('其他层已经使用不构成否决'));
      expect(questions['${prefix}effect_sweat']['instructions'],contains('可叠加'));
    }
    expect(questions['f0_head']['criteria']['右转'], contains('25'));
    expect(questions.keys, containsAll(['f0_eyes', 'f3_intensity']));
    expect(DeepseekMotionPlanner.intensities, CaicaiMotionPlanner.intensities);
    final plan = DeepseekMotionPlanner.buildPlan({'f0_head': '右转',
      'f0_intensity': '夸张', 'f0_eyes': '左笑眼wink', 'f1_body': '右摆重心'}, parameters);
    final frames = plan['frames'] as List;
    expect(frames.first['parameters']['AngleX'], closeTo(28, .001));
    expect(frames.first['parameters']['ParamEyeLOpen'], 0);
    expect(frames[1]['parameters'], isNot(contains('ParamEyeLOpen')));
    expect(frames.first['duration'], closeTo(.95 * .34, .001));
    final special = DeepseekMotionPlanner.buildPlan({'face_use': 'yes', 'face': '爱心眼',
      'effect_use': 'yes', 'effect': '脸红', 'f0_eyes': '左笑眼wink', 'f0_mouth': '不高兴'}, parameters);
    expect(special['face'], '爱心眼'); expect(special['effect'], '脸红');
    expect((special['frames'] as List).first['parameters']['ParamMouthForm'], -1);
    expect((special['frames'] as List).first['parameters']['ParamEyeLOpen'],0);
  });

  test('R29.7.19 similar wording is not a replay of the same season or chapter', () {
    final now = DateTime(2026, 12, 31);
    final earlier = DateTime(2026, 4, 1);
    const spring = '我想看看你春天拍的第一张照片';
    const winter = '我想看看你冬天拍的第一张照片';
    const first = '我想和你一起聊聊《小王子》第一章里印象最深的一幕';
    const second = '我想和你一起聊聊《小王子》第二章里印象最深的一幕';
    const condition = '用户分享自己印象最深的一幕';
    CompanionWish old(String goal, {String criterion = condition, bool held = false}) =>
        CompanionWish(id:'old', goal:goal, criterion:criterion, route:'user', reason:'想一起看看',
            createdAt:earlier, updatedAt:earlier, state:held ? 'abandoned' : 'completed', manualHold:held);
    List<CompanionWish> generate(List<CompanionWish> previous, String goal,
        {String criterion = condition, String kind = 'user_text'}) =>
        WishPolicy.apply(wishes:previous, now:now, catalogIds:{}, canGenerate:true,
          evidence:[WishEvidence(id:'u', kind:'user_text', at:now, text:'最近又读到新的章节了')],
          payload:{'new_wish':{
            'route':'user', 'goal':goal, 'criterion':criterion, 'reason':'想听听你的感受',
            'completion_kind':kind, 'companion_action':'discussion', 'source_ids':['u'],
          }});
    const photo = '看到你在相应季节拍的首张照片';
    expect(generate([old(spring, criterion:photo)], winter, criterion:photo, kind:'user_photo'),
        hasLength(2));
    expect(generate([old(first)], second), hasLength(2));
    expect(generate([old(first)], '$first！'), hasLength(1));
    const generic = '我想听你聊聊最喜欢的一幕';
    final held = old(generic, held:true);
    expect(generate([old(generic)], generic, criterion:'聊第二章里印象最深的一幕'), hasLength(2));
    expect(generate([held], generic, criterion:'聊一聊你最喜欢的故事').single.manualHold, isTrue);
    final history = (WishReviewMaterial.wishes([held])['wish_history'] as List).single;
    expect(history['manual_hold'], isTrue);
    expect(history['criterion'], condition);
    final created = generate([], first);
    expect(generate(created, second), hasLength(1));
    expect(generate([for (var i=0;i<4;i++) CompanionWish(id:'w$i', goal:'旧愿望$i',
        criterion:condition, route:'user', reason:'喜欢', createdAt:earlier, updatedAt:earlier)],
        second), hasLength(4));
  });

  test('dedup history keeps original goals while live criteria and protected archive remain intact', () {
    final now = DateTime(2026, 11, 3);
    CompanionWish wish(String id, String route, {String state = 'active', bool hold = false}) =>
      CompanionWish(id: id, goal: '想和你一起看傍晚窗外的云$id', reason: '今天看见云很漂亮',
        route: route, criterion: '用户实际描述一起看到的云朵形状', createdAt: now,
        updatedAt: now, state: state, manualHold: hold, progress: '一大段旧进度',
        baseline: '完整旧回执', evidenceQuote: '旧证据');
    final items = [wish('live', 'user'), wish('paused', 'aspiration', state: 'paused'),
      wish('held', 'user', state: 'paused', hold: true), wish('old', 'game', state: 'completed')];
    final original = jsonEncode(items.map((w) => w.toJson()).toList());
    final material = WishReviewMaterial.wishes(items);
    final live = material['wishes'] as List;
    expect(live.map((w) => w['id']), ['live', 'paused']);
    expect(live.first['criterion'], items.first.criterion);
    final history = material['wish_history'] as List;
    expect(history.map((w) => w['id']), ['held', 'old']);
    expect(history.last['goal'], items.last.goal);
    expect(jsonEncode(history), isNot(contains('完整旧回执')));
    expect(jsonEncode(items.map((w) => w.toJson()).toList()), original);
    final many = [for (var i = 0; i < 130; i++) wish('paused$i', 'user', state: 'paused'),
      wish('last-live', 'user'), for (var i = 0; i < 130; i++) wish('old$i', 'game', state: 'completed')];
    final bounded = WishReviewMaterial.wishes(many);
    expect((bounded['wishes'] as List).first['id'], 'last-live');
    expect(bounded['wishes'], hasLength(117));
    expect(bounded['wish_history'], hasLength(116));
    for (final route in ['user', 'aspiration']) {
      final result = WishPolicy.apply(wishes: [], payload: {'new_wish': {
        'goal': '想和你一起记录窗外的云', 'reason': '今天看见云很漂亮', 'route': route,
        'criterion': '用户实际描述一起看到的云朵形状', 'completion_kind': 'user_text', 'companion_action': 'discussion',
        'source_ids': ['chat'],
      }}, evidence: [WishEvidence(id: 'chat', kind: 'user_text', text: '今天看见云很漂亮', at: now)],
        catalogIds: {}, now: now, canGenerate: true);
      if (route == 'user') {
        expect(result.single.route, route);
      } else {
        expect(result, isEmpty);
      }
    }
  });
}

