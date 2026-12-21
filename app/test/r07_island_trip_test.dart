import 'package:ai_companion_localfirst/core/fishbowl/island_time_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fishbowl_dsh_chat_test.dart' show IslandFixture, call;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  for (final (words, expected) in [
    ('去港口开车，算了，改成去书店', ['书店']),
    ('现在去港口逛逛，然后去书店', ['港口', '书店']),
  ]) {
    test('night dispatch with identical proposed stops: $words', () async {
      final f = IslandFixture()..now = DateTime.utc(2026, 12, 14, 17);
      await f.open(resting: true);
      f.host.actRefs.addAll(['move_1', 'move_2']);
      f.host.answers.addAll([
        for (final place in expected)
          {'ok': true, 'code': 'queued', 'text': '正在前往$place。'},
      ]);
      const act = 'fishbowl_isle_act';
      final facts = await f.chat(words, [
        [
          call('first', act, {
            'world': {'do': 'walk', 'to': '港口', 'how': '开车'},
          }),
          call('second', act, {
            'world': {'do': 'walk', 'to': '书店', 'how': '步行'},
          }),
        ],
      ]);
      expect(
        f.host.sent.map((body) => body['world']['to']),
        orderedEquals(expected),
        reason: facts,
      );
    });
  }

  test('a route question alone does not submit the proposed trip', () async {
    final f = IslandFixture()..now = DateTime.utc(2026, 12, 14, 17);
    await f.open(resting: true);
    for (final (i, words) in ['开车去港口要多久', '现在去港口，开车要多久？'].indexed) {
      await f.chat(words, [
        [call('go$i', 'fishbowl_isle_act', {
          'world': {'do': 'walk', 'to': '港口', 'how': '开车'},
        })],
      ], id: 'trip$i');
      expect(f.host.sent, hasLength(i), reason: words);
    }
  });

  test('a change concerns the old destination, not other movement', () {
    String? check(String words, {String to = '港口', String mode = '驾车'}) =>
        IslandTimeRequest.conflict(words, destination: to, mode: mode);
    expect(check('去港口。改去书店'), isNotNull);
    expect(check('去港口。改去书店', to: '书店'), isNull);
    expect(check('去港口，改成步行去港口', mode: '步行'), isNull);
    expect(check('开车去港口，算了'), isNotNull);
    expect(check('开车去港口要多久'), isNotNull);
    expect(check('开车去港口要多久？'), isNotNull);
    expect(check('现在去港口，开车要多久？'), isNull);
    expect(check('先别开车，走路去港口'), isNotNull);
    expect(check('先别开车，走路去港口', mode: '步行'), isNull);
    expect(check('在岛上自己逛逛吧'), isNull);
  });
}
