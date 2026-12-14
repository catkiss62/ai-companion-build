import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/integrations/qq_private/qq_public_web.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Keys extends SecureConfig {
  _Keys() : super.forTesting(const FlutterSecureStorage());

  @override
  Future<String?> readTavilyApiKey() async => 'mock-reader';

  @override
  Future<String?> readBaiduSearchApiKey() async => '';

  @override
  Future<String?> readApiKey() async => 'mock-planner';

  @override
  Future<String> readEndpoint() async => 'https://example.test/chat';
}

http.Response _json(Object data) => http.Response(
  jsonEncode(data),
  200,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const follow = '你要不上网查一下=';
  const hint = '《蓝色星原：旅谣》11月26日公测';
  const title = '《蓝色星原：旅谣》';
  const actual = '《蓝色星原：旅谣》已于11月26日正式开启公测。';
  const one = 'https://www.bilibili.com/opus/1111';
  const two = 'https://www.bilibili.com/opus/2222';
  final filler = '网页原文的上下文。' * 16;
  final pages = <String, String>{};
  final searches = <String>[];
  final plans = <Map>[];
  var plannedQuery = '';
  late QqPublicWeb web;
  late DeepSeekClient planner;

  setUp(() {
    pages
      ..clear()
      ..[one] = actual + filler;
    searches.clear();
    plans.clear();
    plannedQuery = '';
    planner = DeepSeekClient(
      client: MockClient((r) async {
        final payload = jsonDecode(r.body) as Map;
        expect(payload['max_tokens'], 96);
        plans.add(
          jsonDecode(payload['messages'].last['content'] as String) as Map,
        );
        return _json({
          'choices': [
            {
              'message': {
                'content': jsonEncode({'query': plannedQuery}),
              },
              'finish_reason': 'stop',
            },
          ],
        });
      }),
    );
    web = QqPublicWeb(
      clientFactory: () => MockClient((r) async {
        final payload = jsonDecode(r.body) as Map;
        if (r.url.path == '/search') {
          searches.add(payload['query'] as String);
          return _json({
            'results': [
              for (final url in pages.keys)
                {'url': url, 'title': hint, 'content': '摘要声称已开服'},
            ],
          });
        }
        expect(r.url.path, '/extract');
        expect(payload.containsKey('query'), isFalse);
        return _json({
          'results': [
            for (final url in payload['urls'])
              {'url': url, 'raw_content': pages[url]},
          ],
        });
      }),
    );
  });
  tearDown(() => planner.close());

  Future<String> lookup({
    String focus = follow,
    List<String> comments = const [hint],
    String group = 'fixture-group',
    bool current = true,
  }) => web.lookup(
    conversation: group,
    comments: [...comments, focus],
    focus: focus,
    explicit: true,
    configuredDomains: '',
    secure: _Keys(),
    planner: planner,
    model: DeepSeekModelProfile.flash,
    current: () async => current,
    now: DateTime(2026, 12, 14),
  );

  test('short request uses only the adjacent public title and event', () async {
    expect(QqPublicWeb.requested(follow), isTrue);
    final evidence = await lookup(
      comments: ['蓝原开服了', '蓝色星原玩腻了', '群友小叶，QQ号12345678', hint],
    );
    expect(plans, isEmpty);
    expect(searches, ['蓝色星原：旅谣 公测 公告']);
    expect(evidence, contains(actual));
    expect(evidence, isNot(contains('摘要声称')));
    expect(await lookup(), evidence);
    expect(searches, hasLength(1));
    await lookup(group: 'another-group');
    expect(searches, hasLength(2));
  });

  test(
    'short name expands locally without changing the requested event',
    () async {
      await lookup(focus: '蓝原开服了吗？');
      expect(searches, ['蓝色星原：旅谣 开服 公告']);
      await lookup(focus: '帮我查查《蓝色星原：风语》公测了吗？');
      expect(searches.last, '蓝色星原：风语 公测 公告');
      await lookup(focus: '查一下《远方列车》开播时间');
      expect(searches.last, '远方列车 开播 公告');
      expect(plans, isEmpty);
    },
  );

  test(
    'matching a title in metadata, a sibling subtitle or unrelated news is insufficient',
    () async {
      pages[one] = '《蓝色星原：其他篇》11月26日公测。$filler';
      pages[two] = '$title介绍。另一款游戏已开服。$title宣传和《另一款游戏》公测时间公布。$filler';
      expect(await lookup(), contains('未取得可确认的相关原文'));
      expect(searches, hasLength(1));
    },
  );

  test(
    'an actual release outranks announcements, including across excerpt boundaries',
    () async {
      pages[one] = '$title预计于11月26日公测，敬请期待。$filler';
      final padding = '旧消息。' * 258;
      pages[two] = '《蓝色星原》公测预约。$padding$actual$filler';
      final evidence = await lookup();
      expect(evidence, contains(actual));
      final excerpts = evidence
          .split('\n')
          .where((s) => s.startsWith('{'))
          .map((s) => jsonDecode(s) as Map);
      expect(excerpts.length, lessThanOrEqualTo(2));
      expect(excerpts.first['url'], two);
      expect(excerpts.first['original_excerpt'], contains(actual));
      for (final entry in excerpts) {
        expect(
          (entry['original_excerpt'] as String).length,
          lessThanOrEqualTo(1050),
        );
      }
      expect(QqPublicWeb.replyGuidance, contains('预计日期不代表已上线'));
    },
  );

  test('generic matches do not count as maintenance evidence either', () async {
    pages[one] = '另一部作品停服维护公告。$filler';
    final reply = await lookup(focus: '帮我查查异环停服维护公告');
    expect(reply, contains('未取得可确认的相关原文'));
    expect(searches, ['异环停服维护公告']);
  });

  test('a planner title has to match the event and its subtitle too', () async {
    plannedQuery = '蓝色星原：旅谣 公测 公告';
    pages[one] = '《蓝色星原：风语》已经公测。$filler';
    final result = await lookup(comments: ['玩腻了', '这个消息是真的吗']);
    expect(result, contains('未取得可确认的相关原文'));
    expect(plans, hasLength(1));
    expect(searches, [plannedQuery]);
  });

  test('a topic-free query cannot become evidence about a game', () async {
    plannedQuery = '游戏 公测 开服 公告';
    final result = await lookup(comments: ['这游戏？']);
    expect(result, contains('未执行'));
    expect(plans, hasLength(1));
    expect(searches, isEmpty);
  });

  test(
    'ambiguous follow-up uses only one bounded plan with no repeated focus',
    () async {
      plannedQuery = '异环维护公告';
      pages[one] = '异环维护公告。$filler';
      final evidence = await lookup(
        comments: [hint, '旧评论', '私聊 QQ号 12345678', '很长' * 120, '异环维护公告发了'],
      );
      expect(evidence, contains('异环维护公告'));
      final recent = plans.single['related'] as List;
      expect(recent.length, lessThanOrEqualTo(4));
      expect(recent, isNot(contains(follow)));
      expect(recent.join(), isNot(contains('12345678')));
      expect(recent.every((s) => s.length <= 180), isTrue);
      expect(searches, ['异环维护公告']);
    },
  );

  test(
    'sensitive material and invalidated turns do not reach search',
    () async {
      expect(QqPublicWeb.directQuery('查一下小叶上线了吗'), isNull);
      expect(QqPublicWeb.directQuery('查一下小叶发布的消息'), isNull);
      await lookup(focus: '查一下群友的QQ号');
      await lookup(current: false);
      expect(plans, isEmpty);
      plannedQuery = '昵称 私聊开服时间';
      await lookup(comments: ['《群号12345678》今天开服']);
      expect(searches, isEmpty);
    },
  );
}
