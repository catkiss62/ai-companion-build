import 'dart:convert';
import 'dart:typed_data';

import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/features/lens/lens_session.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  test('长观察中的命中细节出现在实际召回提示里', () {
    final session = LensSession()..remember(LensTurn('',
      '${List.filled(110,'石').join()}。青铜钟旁写着黎明。', ''));
    for (var i=0; i<5; i++) {
      session.remember(LensTurn('', '路面第${i}帧', ''));
    }
    final material = jsonDecode(session.prompt('青铜钟旁写着什么')) as Map;
    expect(material['本场先前片段（按时间）'].toString(), contains('青铜钟旁写着黎明'));
    final long = LensSession()..remember(LensTurn('',
      '${List.filled(105,'墙').join()}青铜钟旁写着黎明${List.filled(90,'墙').join()}', ''));
    expect(long.prompt('青铜钟旁写着什么'), contains('青铜钟旁写着黎明'));
  });

  test('旁听保留实际观察，用户追问需要回答；新场不继承历史', () {
    final session = LensSession();
    final turn = LensSession.parse('{"summary":"花盆旁边一只猫","reply":""}', '');
    expect(turn.history.containsKey('用户原话'), isFalse);
    session.remember(turn);
    expect(session.prompt('刚才猫在哪里'), contains('花盆旁边'));
    expect(
      () => LensSession.parse('{"summary":"花","reply":""}', '是什么'),
      throwsFormatException,
    );
    for (int i = 0; i < 19; i++) {
      session.remember(LensTurn('', '路牌 $i', ''));
    }
    expect(session.turns.length, 20);
    expect(session.prompt('花盆旁边有什么'), contains('花盆旁边一只猫'));
    session.remember(const LensTurn('', '海边', ''));
    expect(session.prompt('花盆旁边有什么'), isNot(contains('花盆旁边一只猫')));
    expect(LensSession().turns, isEmpty);
  });

  test('看一眼只用本帧，不注入旧片段，也不写入虚构的用户发言', () {
    final session = LensSession()
      ..remember(const LensTurn('是哪里', '旧花园', '像是公园'));
    for (var i = 0; i < 16; i++) {
      session.remember(LensTurn('', '刚才第 $i 帧', ''));
    }
    final prompt = jsonDecode(session.prompt('', glance: true)) as Map;
    expect(prompt.keys, ['这轮']);
    expect(
      () => LensSession.parse('{"summary":"路边","reply":""}', '', glance: true),
      throwsFormatException,
    );
    session.remember(
      LensSession.parse('{"summary":"路边","reply":"前面有路牌。"}', '', glance: true),
    );
    expect(session.conversation.map((t) => t.question), ['是哪里', '']);
    expect(session.conversation.length, 2);
  });

  for (final status in [200, 503]) {
    test('相机图文只发第一通道，状态 $status', () async {
      final db = await AppDatabase.createForTesting(databaseFactoryFfi);
      addTearDown(db.closeForTesting);
      FlutterSecureStorage.setMockInitialValues({
        'deepseek_api_key': 'lens-test',
        'vision_api_key': 'other',
      });
      await db.setSetting('deepseek_model', 'lens-first-test');
      await db.setSetting('app_qwen_vision_enabled_v1', '1');
      final requests = <http.Request>[];
      final request = LensRequest(
        () async => true,
        database: db,
        clientFactory: () => MockClient((r) async {
          requests.add(r);
          final content = jsonEncode({'summary': '花', 'reply': '是朵花。'});
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'message': {'content': content},
                    'finish_reason': 'stop',
                  },
                ],
              }),
            ),
            status,
          );
        }),
      );
      addTearDown(request.close);
      final before = await db.recentMessages(limit: 10);
      final result = request.run(
        LensSession(),
        '这是什么',
        Uint8List.fromList([2]),
        Uint8List.fromList([1]),
      );
      if (status == 200) {
        expect((await result).observation, '花');
      } else {
        await expectLater(result, throwsStateError);
      }
      expect(requests, hasLength(1));
      final outgoing = jsonDecode(requests.single.body);
      expect(outgoing['max_tokens'], 2048);
      expect(outgoing.containsKey('_vision_task'), isFalse);
      expect(outgoing['model'], 'lens-first-test');
      expect(requests.single.headers['Authorization'], 'Bearer lens-test');
      final images = (outgoing['messages'][1]['content'] as List).where(
        (e) => e['type'] == 'image_url',
      );
      expect(images.last['image_url']['url'], endsWith('Ag=='));
      if (status == 200) {
        await request.run(
          LensSession(),
          '',
          Uint8List.fromList([9]),
          Uint8List.fromList([8]),
          glance: true,
        );
        final glance =
            jsonDecode(requests.last.body)['messages'][1]['content'] as List;
        expect(
          glance
              .where((e) => e['type'] == 'image_url')
              .single['image_url']['url'],
          endsWith('CQ=='),
        );
      }
      expect((await db.recentMessages(limit: 10)).length, before.length);
    });
  }
}

