import 'package:ai_companion_localfirst/core/agent/turn_execution_contract.dart';
import 'package:ai_companion_localfirst/core/agent/turn_task_intent.dart';
import 'package:ai_companion_localfirst/core/agent/work_action_review.dart';
import 'package:flutter_test/flutter_test.dart';

const _commission = WorkActionReview.commission;
const _stop = WorkActionReview.stop;
const _id = 'work-11111';
const _request = 'request-11111';
const _none = TurnTaskIntent(available: true);
const _stopHint = TurnTaskIntent(
  available: true, creativeAction: 'stop', workTargetKind: 'existing',
  workId: _id, requestId: _request,
);
const _editHint = TurnTaskIntent(
  available: true, creativeAction: 'commission', workTargetKind: 'existing',
  workId: _id, requestId: _request,
);
const _ready = <String, dynamic>{
  'id': _id, 'title': '星灯', 'request_id': _request, 'status': 'ready',
};
const _active = <String, dynamic>{
  'id': _id, 'title': '星灯', 'request_id': _request, 'status': 'building',
};

WorkActionReview _review(String text, {
  List<Map<String, dynamic>> works = const [_ready],
  TurnTaskIntent hint = _none,
  bool enabled = true,
  bool deep = true,
  String previous = '',
}) => WorkActionReview(
  text: text, works: works, intent: hint, enabled: enabled,
  deepThinking: deep, previousAssistant: previous,
);

Map<String, String> _edit(String quote, {String id = _id}) => {
  'request_quote': quote, 'target_kind': 'existing', 'work_id': id,
  'brief': '把小灯改成蓝色',
};
Map<String, String> _create(String quote) => {
  'request_quote': quote, 'target_kind': 'new_work', 'brief': '新做网页作品',
};
Map<String, String> _halt(String quote) => {'request_quote': quote, 'work_id': _id};

void main() {
  const edit = '请把《星灯》改成蓝色。';
  const stop = '请停止制作《星灯》。';
  const create = '请新做一个贺卡网页作品。';

  test('R29.7.12 控件是修改对象，初判和截短原话都不能授权停工', () {
    for (final raw in [
      '请给《星灯》加个暂停键。',
      '请把《星灯》的暂停按钮改成蓝色。',
      '请把《星灯》的「暂停」按钮改成蓝色。',
      '请给《星灯》加上停止制作的快捷入口。',
      '请调整《星灯》的取消图标。',
      '请给《星灯》做个暂停动画。',
      '请给《星灯》设计暂停画面中的动画。',
    ]) {
      for (final hint in const [_none, _stopHint, _editHint]) {
        final review = _review(raw, hint: hint, works: const [_active]);
        expect(review.menu, {_commission}, reason: raw);
        expect(review.candidate, isTrue);
        for (final quote in [raw, raw.split('改成').first]) {
          expect(review.proposal('turn-a', _stop, _halt(quote)), isNull);
          expect(review.permits(_stop, _halt(quote), _stopHint.goals('turn-a')), isFalse);
        }
        final proposal = review.proposal('turn-a', _commission, _edit(raw))!;
        expect(proposal.target['request_id'], _request);
        expect(review.permits(_commission, _edit(raw), [proposal]), isTrue);
        expect(review.proposal('turn-a', _commission, _create(raw)), isNull);
        expect(_review(raw, hint: hint, works: const [_active], deep: false).menu, isEmpty);
      }
    }
  });

  test('R29.7.12 保留明确停做，拒绝仅提及控件、错误版本和借用旧停工目标', () {
    for (final raw in ['《星灯》先暂停一下。', '请暂停制作《星灯》。', '请暂停修改《星灯》。',
        '请停止对《星灯》的修改。', '请暂停《星灯》的修改。']) {
      final review = _review(raw, hint: _stopHint, works: const [_active]);
      expect(review.proposal('turn-a', _stop, _halt(raw)), isNotNull, reason: raw);
      expect(review.menu, isNot(contains(_commission)));
      expect(_review(raw, works: const [_active]).proposal('turn-a', _commission, _edit('修改')), isNull);
    }
    for (final raw in ['《星灯》的暂停键很好用。', '只讨论给《星灯》加个暂停键。', '不要给《星灯》加暂停键。']) {
      final review = _review(raw, works: const [_active], hint: _stopHint);
      expect(review.proposal('turn-a', _stop, _halt(raw)), isNull, reason: raw);
      expect(review.proposal('turn-a', _commission, _edit(raw)), isNull, reason: raw);
    }
    const raw = '请给《星灯》加个暂停键。';
    final replaced = _review(raw, works: [{..._ready, 'request_id': 'new'}], hint: _stopHint);
    expect(replaced.proposal('turn-a', _commission, _edit(raw)), isNull);
    final review = _review(raw, hint: _stopHint);
    expect(review.permits(_commission, _edit(raw), _stopHint.goals('turn-a')), isFalse);
  });

  test('R29.7.4 JEV 无候选时可复核明确修改，执行须匹配当前请求和授权', () {
    for (final hint in const [_none, TurnTaskIntent()]) {
      final review = _review(edit, hint: hint);
      final args = _edit(edit);
      expect(review.menu, contains(_commission));
      expect(review.permits(_commission, args, const []), isFalse);
      final goal = review.proposal('turn-a', _commission, args)!;
      expect(goal.turnId, 'turn-a');
      expect(goal.slot, TurnEffectSlot.creativeCommission);
      expect(goal.target, {
        'work_id': _id, 'request_id': _request, 'target_kind': 'existing',
      });
      final replay = TurnTaskGoal.fromJson(goal.toJson())!;
      expect(review.permits(_commission, args, [replay]), isTrue);
      final declined = TurnTaskGoal.fromJson({...goal.toJson(), 'authorized': false})!;
      expect(review.permits(_commission, args, [declined]), isFalse);
      expect(review.permits(_commission, _edit('星灯'), [replay]), isFalse);
      expect(review.permits(_commission, _edit(edit, id: 'work-99999'), [replay]), isFalse);
      final after = _review(edit, works: [{..._ready, 'request_id': 'request-22222'}]);
      expect(after.permits(_commission, args, [replay]), isFalse);
    }
  });

  test('R29.7.4 同名检测越过八条，原话唯一指定 ID 后才能修改', () {
    final works = [
      _ready,
      for (var i = 0; i < 7; ++i)
        <String, dynamic>{..._ready, 'id': 'work-other-$i', 'title': '风车$i'},
      <String, dynamic>{..._ready, 'id': 'work-99999', 'request_id': 'request-99999'},
    ];
    final review = _review(edit, works: works, hint: _editHint);
    expect(review.proposal('turn-a', _commission, _edit(edit)), isNull);
    const explicit = '请把《星灯》work-11111 改成蓝色。';
    final exact = _review(explicit, works: works);
    expect(exact.proposal('turn-a', _commission, _edit(explicit)), isNotNull);
    expect(exact.proposal('turn-a', _commission, _edit(explicit, id: 'work-99999')), isNull);
  });

  test('R29.7.4 不以新建代替修改，不截取名词或编造原话', () {
    for (final raw in [edit, '把《星灯》改成独立的网页。']) {
      expect(_review(raw).proposal('turn-a', _commission, _create(raw)), isNull, reason: raw);
    }
    for (final quote in ['', '星灯', '蓝色', '改成红色']) {
      expect(_review(edit).proposal('turn-a', _commission, _edit(quote)), isNull, reason: quote);
    }
    expect(_review(create).proposal('turn-a', _commission, _create(create)), isNotNull);
    expect(_review(create, deep: false).menu, isNot(contains(_commission)));
    expect(_review(edit, enabled: false).menu, isEmpty);
    const uncertain = TurnTaskIntent(
      available: true, creativeAction: 'commission', unresolvedFields: {'task_work_target'},
    );
    expect(_review(edit, hint: uncertain).proposal('turn-a', _commission, _edit(edit)), isNull);
  });

  test('R29.7.4 否定、评价、假设、引述都不能借用局部原话发起修改', () {
    for (final (raw, quote) in const [
      ('不要把《星灯》改成蓝色。', '改成蓝色'),
      ('这个作品不改了。', '改了'),
      ('这个作品做得真好。', '做得真好'),
      ('这个作品的画面很好看。', '画面'),
      ('如果把《星灯》改成蓝色会怎样？', '改成蓝色'),
      ('「把《星灯》改成蓝色」', '改成蓝色'),
      ('不要调用工具，把《星灯》改成蓝色。', '改成蓝色'),
    ]) {
      final review = _review(raw, hint: _editHint);
      expect(review.proposal('turn-a', _commission, _edit(quote)), isNull, reason: raw);
      expect(review.permits(_commission, _edit(quote), _editHint.goals('turn-a')), isFalse, reason: raw);
    }
  });

  test('R29.7.4 不让否定、评价或另一项暂停冒充作品停止授权', () {
    for (final (raw, quote) in const [
      ('不要停止制作《星灯》。', '停止制作'),
      ('不要做新的作品。', '不要做新的作品'),
      ('我已经暂停了作品制作。', '暂停了作品制作'),
      ('不停止制作《星灯》。', '停止制作'),
      ('暂停白色房间，小灯作品做得真好。', '暂停白色房间'),
      ('如果停止制作《星灯》会怎样？', '停止制作'),
      ('我喜欢「停止制作」这个按钮。', '停止制作'),
    ]) {
      final review = _review(raw, works: const [_active], hint: _stopHint);
      expect(review.proposal('turn-a', _stop, _halt(quote)), isNull, reason: raw);
      expect(review.permits(_stop, _halt(quote), _stopHint.goals('turn-a')), isFalse, reason: raw);
    }
  });

  test('R29.7.7 拒绝追加修改不能授权停止制作，即使截取了原话或已有旧目标', () {
    for (final raw in ['贺卡《星灯》不用做修改', '贺卡《星灯》不要再做修改',
      '贺卡《星灯》不用再做任何调整', '贺卡《星灯》别继续做优化',
      '贺卡《星灯》不用做新的版本', '暂停这局，贺卡《星灯》不用做修改']) {
      for (final hint in const [_none, _stopHint]) {
        final review = _review(raw, works: const [_active], hint: hint);
        expect(review.menu, isEmpty, reason: raw);
        for (final quote in [raw, raw.substring(0, raw.indexOf('做') + 1)]) {
          expect(review.proposal('turn-a', _stop, _halt(quote)), isNull, reason: quote);
          expect(review.permits(_stop, _halt(quote), _stopHint.goals('turn-a')), isFalse, reason: quote);
        }
      }
    }
    for (final raw in ['贺卡《星灯》不用再做了', '贺卡《星灯》不要再做了']) {
      final review = _review(raw, works: const [_active], hint: _stopHint);
      expect(review.proposal('turn-a', _stop, _halt(raw)), isNotNull, reason: raw);
    }
  });

  test('R29.7.4 明确停止不要求深度思考，但不可停已完成或换请求后的作品', () {
    final review = _review(stop, works: const [_active], hint: _stopHint, deep: false);
    final args = _halt(stop);
    final goal = review.proposal('turn-a', _stop, args)!;
    expect(goal.slot, TurnEffectSlot.creativeControl);
    expect(goal.target, {'work_id': _id, 'request_id': _request, 'operation': 'stop'});
    expect(review.permits(_stop, args, [goal]), isTrue);
    expect(review.proposal('turn-a', _stop, _halt('星灯')), isNull);
    for (final work in [
      _ready,
      <String, dynamic>{..._active, 'request_id': 'request-22222'},
      <String, dynamic>{..._active, 'request_id': ''},
    ]) {
      final after = _review(stop, works: [work], hint: _stopHint);
      expect(after.proposal('turn-a', _stop, args), isNull);
      expect(after.permits(_stop, args, [goal]), isFalse);
    }
  });

  test('R29.7.4 省略停止 ID 仅能解析唯一在制作品，不得猜测或更换请求', () {
    const raw = '请先暂停作品制作。';
    const args = {'request_quote': raw};
    const other = <String, dynamic>{
      'id': 'work-22222', 'request_id': 'request-22222', 'title': '纸船', 'status': 'ready',
    };
    final one = _review(raw, works: const [other, _active], deep: false);
    final goal = one.proposal('turn-a', _stop, args)!;
    expect(goal.target, {'work_id': _id, 'request_id': _request, 'operation': 'stop'});
    expect(one.permits(_stop, {...args, 'work_id': ''}, [goal]), isTrue);
    expect(one.proposal('turn-a', _stop, {...args, 'work_id': 'work-99999'}), isNull);
    final two = _review(raw, works: [
      _active, {...other, 'status': 'queued'},
    ]);
    expect(two.proposal('turn-a', _stop, args), isNull);
    expect(two.permits(_stop, args, [goal]), isFalse);
    final replaced = _review(raw, works: [{..._active, 'request_id': 'request-33333'}]);
    expect(replaced.permits(_stop, args, [goal]), isFalse);
    expect(_review(raw).proposal('turn-a', _stop, args), isNull);
    expect(_review(edit).proposal('turn-a', _commission, _edit(edit, id: '')), isNull);
    // Once a work finishes, the same stop request must never become a revision.
    expect(_review(stop).proposal('turn-a', _commission, _edit(stop)), isNull);
    const noWork = '请停止制作网页。';
    expect(_review(noWork, works: const []).proposal('turn-a', _commission, _create(noWork)), isNull);
  });

  test('R29.7.4 保留游戏暂停与独立作品指令，紧邻作品卡可以指代', () {
    const card = <String, dynamic>{
      'id': _id, 'title': '星光', 'request_id': _request, 'status': 'ready',
      'recent_card': {'assistant_messages_back': 0, 'caption': '送你一盏小灯'},
    };
    const other = <String, dynamic>{
      'id': 'work-22222', 'request_id': 'request-22222', 'title': '风车', 'status': 'building',
    };
    for (final raw in ['暂停白色房间，把小灯作品改成蓝色。', '要不改成碰一下会亮吧',
        '之前做的真好，能不能帮我把它改成蓝色？']) {
      final review = _review(raw, works: const [card, other], hint: _editHint);
      expect(review.proposal('turn-a', _commission, _edit(raw)), isNotNull, reason: raw);
    }
    for (final raw in ['暂停白色房间，那个小灯作品也先别做了。', '请停止制作那个小灯作品。']) {
      final review = _review(raw, works: const [_active], hint: const TurnTaskIntent());
      expect(review.proposal('turn-a', _stop, _halt(raw)), isNotNull, reason: raw);
    }
    final confirm = _review('对', hint: _editHint, previous: '是把小灯作品改成蓝色，对吗？');
    expect(confirm.proposal('turn-a', _commission, _edit('对')), isNotNull);
    expect(_review('对', hint: _editHint).proposal('turn-a', _commission, _edit('对')), isNull);
  });
}
