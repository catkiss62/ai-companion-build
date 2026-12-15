import 'dart:convert';

import 'package:ai_companion_localfirst/core/fishbowl/island_client.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_reading.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_store.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _request = {'topic': '店', 'spot': 'P-0201'};
const _more = {'do': 'look', 'topic': '续读', 'part': 1};

Map _packet(String text) => {
  'messages': [
    {'role': 'system', 'content': '说话时用 say，决定时只选本轮给出的动作。'},
    {'role': 'user', 'content': text},
  ],
  'actions': ['read', 'none'],
  'reply': {'format': 'json', 'hint': '按本轮行动要求做决定。'},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'large chapter preserves authoritative JSON and independent social fields',
    () {
      final full = '🐋' * 80000;
      final inbox = {
        '新消息': [
          {
            'from': {'fish_id': 'f_a'},
            'text': '我在读小说。' * 310,
          },
        ],
      };
      final data = {
        '小说': {'书名': '船', '正文': full, '价格': 3},
        '小手机': inbox,
        '规则': '两个人一起猜拳。' * 300,
        '选项': [
          {'id': 'book_1', 'price_coin': 3},
        ],
      };
      final packet = _packet('【情况】${jsonEncode(data)}\n你想做什么？');
      final reading = IslandReading();
      final result = reading.packet(packet);
      final text = result['messages'][1]['content'] as String;
      final projected = jsonDecode(
        text.substring(text.indexOf('{'), text.lastIndexOf('}') + 1),
      );
      expect('🐋'.allMatches(text).length, 1500);
      expect(projected['小说']['正文'], contains('续读'));
      expect(projected['小说']['书名'], '船');
      expect(projected['小说']['价格'], 3);
      for (final k in ['小手机', '选项', '规则']) {
        expect(projected[k], data[k]);
      }
      expect(text, endsWith('你想做什么？'));
      expect(result['reply'], packet['reply']);
      expect(result['actions'], packet['actions']);
      expect(packet['messages'][1]['content'], contains(full));
    },
  );

  test('keep the question JSON and chapter quotes separate', () {
    final chapter = {'小说': '先读 "}" 后续。${"鱼" * 90000}'};
    const suffix = '然后选择 {"action":"none"} 或其他合规动作。';
    final original = _packet('【情况】${jsonEncode(chapter)}$suffix');
    final result = IslandReading().packet(original);
    final line = result['messages'][1]['content'] as String;
    expect(line, endsWith(suffix));
    expect(line, contains('续读'));
    expect(line.length, lessThan(1900));
  });

  test('short pages and nonliterary rules keep their original limits', () {
    final reading = IslandReading();
    for (final topic in ['我的', '怎么做', '镇规', '价']) {
      final info = {'text': '书店的阅读价格与规定。' * 520, 'next': 2};
      expect(reading.page(info, {'topic': topic}), islandReadText(info));
    }
    expect(reading.page({'text': '只提供一本。'}, _request), '只提供一本。');
    expect(jsonEncode(reading.packet(_packet('要读书吗？'))), contains('要读书吗？'));
    final other = _packet('无关信息' * 25000);
    expect(reading.packet(other), other);
  });

  test(
    'new official topics and filters survive a long reply without weakening local transport',
    () {
      for (final topic in ['本区', '各区']) {
        expect(IslandClient.canonicalLook({'topic': topic}), {'topic': topic});
      }
      final reader = IslandReading();
      const future = {'topic': '新的岛上主题', 'page': 31, 'division': 'A'};
      expect(
        () => IslandClient.canonicalLook(future),
        throwsA(isA<IslandError>()),
      );
      expect(
        () => IslandClient.canonicalLook({'topic': '店', 'page': 31}),
        throwsA(isA<IslandError>()),
      );
      final data = {
        'text': '本区 fbo_hidden https://example.invalid ${"蓝" * 1700}',
      };
      final first = reader.page(data, future);
      expect(first, contains('本区'));
      expect(first, isNot(contains('hidden')));
      expect(first, isNot(contains('https')));
      expect(reader.page(data, {...future, 'division': 'B'}), first);
      expect(
        reader.page(data, {'division': 'A', 'topic': '新的岛上主题', 'page': 31}),
        contains('已查过'),
      );
      expect(reader.page(data, {'topic': '店', 'page': 31}), contains('续读'));
    },
  );

  test(
    'deduplicate the actual request, not arbitrary model-only fields',
    () async {
      final reader = IslandReading();
      var calls = 0;
      Future<Map<String, dynamic>> fetch() async {
        calls++;
        return {
          'ok': true,
          'text': '甲' * 100000,
          'next': calls + 1,
          'offers': [
            {'kind': 'act'},
          ],
        };
      }

      final first = await reader.lookup(_request, fetch);
      final preview = reader.page(first, _request);
      expect(preview, contains('第2页'));
      expect('甲'.allMatches(preview).length, 1500);
      final duplicate = {..._request, 'page': '1', 'ignored': 'noise'};
      final copy = await reader.lookup(duplicate, fetch);
      expect(copy.containsKey('offers'), false);
      expect(reader.page(copy, duplicate), contains('已查过'));
      for (final page in [2, 3, 4]) {
        final q = {..._request, 'page': page};
        final result = reader.page(await reader.lookup(q, fetch), q);
        expect('甲'.allMatches(result).length, page == 4 ? 0 : 1500);
      }
      expect(calls, 4);
    },
  );

  test(
    'no lookup for local continuation, missing passages or consumed text',
    () async {
      final reader = IslandReading();
      Future<Map<String, dynamic>> never() =>
          throw StateError('must stay local');
      final raw = '《小说》${'一' * 1496}${'二' * 1500}${'三' * 1500}${'四' * 500}';
      final first = jsonEncode(reader.packet(_packet(raw)));
      expect(first, isNot(contains('二' * 10)));
      for (final part in ['二', '三']) {
        final s = reader.page(await reader.lookup(_more, never), _more);
        expect(s, contains(part * 1500));
      }
      final none = reader.page(await reader.lookup(_more, never), _more);
      expect(none, isNot(contains('四' * 10)));
      expect(reader.page({}, {..._more, 'part': 20}), contains('没有这个'));
      final private = IslandReading().page(
        {'text': raw},
        _request,
        owner: true,
      );
      expect(private, contains('试读'));
      expect(private, isNot(contains('续读')));
    },
  );

  test('split chapters share a total budget and keep all titles', () {
    final books = [
      for (int n = 0; n < 10; n++) {'title': '第$n章', 'content': '水' * 700},
    ];
    final reader = IslandReading();
    final data = reader.packet(_packet(jsonEncode({'chapters': books})));
    final result = data['messages'][1]['content'] as String;
    expect('水'.allMatches(result).length, 4500);
    expect(result, contains('第9章'));
  });

  test(
    'only hashes and offsets survive the next decision, scoped by binding',
    () async {
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 13,
          onCreate: (db, _) => IslandStore.create(db),
        ),
      );
      addTearDown(db.close);
      await db.insert('fish', {
        'id': 'f1',
        'epoch': 4,
        'status': '{}',
        'enabled': 1,
        'synced': 0,
      });
      await db.insert('island_receiver_state', {
        'fish': 'f1',
        'stats': jsonEncode({'polls': 7}),
      });
      final page = {'text': '小说《海岸》${'甲' * 1494}${'乙' * 1500}${'丙' * 1250}'};
      final reader = IslandReading();
      await reader.load(db, 'f1', 4);
      final first = reader.page(page, _request);
      expect(first, isNot(contains('乙' * 10)));
      expect(reader.changed, true);
      await reader.save(db, 'f1', 4);
      expect(reader.changed, false);
      Future<String> state() async =>
          (await db.query('island_receiver_state')).single['stats'] as String;
      final initial = await state();
      expect(initial, isNot(contains('海岸')));
      expect(initial, isNot(contains('甲')));
      expect(jsonDecode(initial)['polls'], 7);

      final next = IslandReading();
      await next.load(db, 'f1', 4);
      expect(next.page(page, _request), contains('上次已看到第1500字'));
      expect(next.page({}, _more), contains('乙' * 1500));
      await db.update('fish', {'epoch': 5});
      await next.save(db, 'f1', 4);
      expect(await state(), initial);
      final fresh = IslandReading();
      await fresh.load(db, 'f1', 5);
      expect(fresh.page(page, _request), contains('甲' * 1494));
    },
  );
}
