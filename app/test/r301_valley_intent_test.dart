import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/game_record_query.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/models/chat_message.dart';
import 'package:ai_companion_localfirst/core/models/message_attachment.dart';
import 'package:ai_companion_localfirst/core/models/world_book_turn_context.dart';
import 'package:ai_companion_localfirst/core/valley/valley_fishing.dart';
import 'package:ai_companion_localfirst/core/valley/valley_view_query.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2027, 1, 3);
  ValleyViewQuery? ask(
    String text, {
    bool hinted = false,
    bool attachment = false,
    String role = 'user',
    bool roleplay = false,
  }) => ValleyViewQuery.forTurn(
    ChatMessage(
      id: 'u',
      role: role,
      content: text,
      createdAt: now,
      worldBookContextJson: roleplay ? const WorldBookTurnContext(roleplaySessionId: 'r').encode() : '',
      attachments: [
        if (attachment)
          MessageAttachment(
            id: 'a',
            messageId: 'u',
            kind: 'image',
            originalPath: '',
            thumbnailPath: '',
            mimeType: 'image/png',
            byteSize: 1,
            width: 1,
            height: 1,
            source: 'test',
            createdAt: now,
            visionSummary: '看看山谷3D',
          ),
      ],
    ),
    [],
    hinted: hinted,
  );

  const select = DeepSeekToolCall(id: 's', name: 'valley_saved_view', arguments: '{"view":"scene"}');
  const skip = DeepSeekToolCall(id: 'w', name: 'valley_no_view', arguments: '{"reason":"skip"}');

  test('V01/V04 capability, commentary and translation cannot authorize a view', () {
    for (final question in [
      '山谷支持看图吗',
      '山谷能不能看到画面',
      '我觉得山谷 3D 很好看',
      '山谷3D看着不错',
      '我觉得山谷3D很好看呢',
      '看看山谷 3D 好看这句话怎么翻译',
      '山谷画面很好看，帮我找上次写的诗',
      '山谷画面很好看，帮我看看上次写的诗',
      '看看 QQ 里那张山谷的图片，看看3D',
    ]) {
      for (final hint in [false, true]) {
        expect(ask(question, hinted: hint), isNull, reason: question);
      }
    }
  });

  test('V02 a tentative request reaches a real choice even without a record hint', () async {
    for (final text in ['你先看看能不能看到山谷里的画面', '帮我试试看山谷能否看图', '请先看一下山谷画面能不能看见']) {
      for (final hint in [false, true]) {
        final query = ask(text, hinted: hint)!;
        expect(query.views, isEmpty);
        final chosen = await query.choose((messages, tools) async {
          expect(jsonEncode(messages), contains(text));
          expect(jsonEncode(tools), contains('valley_no_view'));
          return [select];
        });
        expect(chosen, {'scene'});
        expect(await query.choose((m, t) async => [skip]), isEmpty);
      }
    }
  });

  test('V03 no decision, protocol failure and an explicit pass are distinct', () async {
    final query = ask('看看山谷里的画面')!;
    final notes = <String?>{};
    for (final answer in <List<DeepSeekToolCall>>[
      [],
      [skip],
      [const DeepSeekToolCall(id: 'n', name: 'valley_no_view', arguments: '{"reason":"clarify"}')],
      [const DeepSeekToolCall(id: 'n', name: 'valley_no_view', arguments: '{"reason":"capability"}')],
    ]) {
      expect(await query.choose((m, t) async => answer), isEmpty);
      notes.add(query.decisionNote);
    }
    for (final code in ['planner_unavailable', 'planner_budget']) {
      expect(await query.choose((m, t) async => throw FishingFailure(code)), isEmpty);
      notes.add(query.decisionNote);
    }
    expect(notes, hasLength(6));
    expect(notes, isNot(contains(null)));
    expect(await query.choose((m, t) async => [skip, select]), isEmpty);
    expect(await query.choose((m, t) async => [select]), {'scene'});
    expect(query.decisionNote, isNull);
    await expectLater(
      query.choose((m, t) async => throw const FishingFailure('changed')),
      throwsA(isA<FishingFailure>()),
    );
  });

  test('V02 selection sees the complete relevant utterance, not only a short focus', () async {
    final question = '你能帮我试试看山谷画面里${'白色' * 91}的是什么吗';
    final query = ask(question)!;
    expect(
      await query.choose((messages, tools) async {
        expect(jsonEncode(messages), contains(question));
        return [select];
      }),
      {'scene'},
    );
  });

  test('V05 a refusal also applies after the old 180-character cut', () {
    for (final text in [
      '这次不取图，聊聊山谷 3D 好看吗',
      '看看山谷3D，${'啊' * 190}，这次不取图',
      '看看山谷里的画面，算了',
      '看看山谷3D，算了，先聊别的',
      '看看山谷俯视图，不用任何工具',
      '我没让你看山谷3D',
      '看看山谷 3D，后来想想还是不要看了',
    ]) {
      expect(ask(text, hinted: true), isNull, reason: text);
    }
  });

  for (final words in ['看看山谷3D，算了吧', '不重看山谷战斗画面', '不回顾山谷战斗画面']) {
    test('V05 a refusal cannot start a lookup $words', () {
      expect(ask(words, hinted:true), isNull);
    });
  }

  test('V06 a correction replaces a prior view before billing', () async {
    final q = ask('看看山谷3D，改看俯视图')!;
    expect(q.views, {'map'});
    expect(await q.choose((m,t) async => [select]), isNot(contains('scene')));
  });

  test('V06/V07 one clause cannot license another or leak into the focus', () async {
    for (final text in [
      '看看山谷 3D，先别查鱼获',
      '先别查鱼获，看看山谷3D',
      '看看山谷3D，顺便查一下模型对谈的摘要',
      '看看山谷3D，帮我读一下工作区报告-春游.md',
      '看看山谷3D，帮我看看上次写的诗',
      '看看山谷3D顺便查模型对谈的摘要',
      '看看山谷3D，查一下对谈摘要，不要原话',
    ]) {
      final query = ask(text)!;
      expect(await query.choose((m, t) => throw StateError('explicit target')), {'scene'});
      expect(query.focus, isNot(matches(RegExp('鱼获|对谈|工作区|春游|写的诗|原话'))));
    }
    expect(ask('先查山谷鱼获，别看3D'), isNull);
    final q = ask('你先看看能不能看到山谷里的画面，不看俯视图，顺便查对谈摘要')!;
    expect(
      await q.choose((messages, tools) async {
        final prompt = jsonEncode(messages);
        expect(prompt, contains('不看俯视图'));
        expect(prompt, isNot(contains('对谈')));
        return const [DeepSeekToolCall(id: 'u', name: 'valley_saved_view', arguments: '{"view":"map"}')];
      }),
      isEmpty,
    );
  });

  test('V06 an explicit view limit survives planner selection and 3D fallback', () async {
    expect(ask('看看山谷3D')!.allowMapFallback, isTrue);
    expect(ask('只看山谷3D')!.allowMapFallback, isFalse);
    expect(ask('山谷只看3D，不看俯视图')!.allowMapFallback, isFalse);
    final query = ask('你先看看能不能看到山谷3D场景')!;
    expect(
      await query.choose(
        (m, t) async => const [
          DeepSeekToolCall(id: 'm', name: 'valley_saved_view', arguments: '{"view":"self"}'),
        ],
      ),
      isEmpty,
    );
    expect(await query.choose((m, t) async => [select]), {'scene'});
  });

  test('V07 split independent reads only after their object, never within a refusal', () {
    for (final body in ['不要再帮我查模型对谈的摘要', '不要顺便查上次写的诗', '别另外看看山谷3D', '看看山谷3D不要再帮我查模型对谈的摘要']) {
      expect(body.split(GameRecordQuery.viewParts), [body]);
    }
    for (final (view, read) in [
      ('看看山谷3D', '再帮我查一下模型对谈的摘要'),
      ('看看山谷的画面', '顺便查模型对谈的摘要'),
      ('查模型对谈的摘要', '顺便看看山谷3D'),
      ('看看山谷3D', '然后不要再帮我查模型对谈的摘要'),
    ]) {
      expect('$view$read'.split(GameRecordQuery.viewParts), [view, read]);
    }
  });

  test('V09/V10 an unbound follow-up, quote, forwarded or attached text grants nothing', () {
    for (final text in [
      '换个视角呢',
      '再看上一场',
      '她说“看看山谷3D”',
      '她说：看看山谷3D',
      '> 看看山谷3D',
      '看看 QQ 里那张山谷的图片',
      '如果我说看看山谷3D，你会怎么答',
    ]) {
      expect(ask(text, hinted: true), isNull, reason: text);
    }
    expect(ask('看看山谷3D', role: 'assistant'), isNull);
    expect(ask('看看山谷3D', attachment: true), isNull);
    expect(ask('看看山谷3D', roleplay: true), isNull);
    expect(ask('看看山谷3D')!.views, {'scene'});
  });
}
