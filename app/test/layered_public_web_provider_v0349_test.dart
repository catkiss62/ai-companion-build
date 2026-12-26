import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/autonomy/layered_public_web_provider.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_source_policy.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_topic.dart';
import 'package:ai_companion_localfirst/core/autonomy/wikimedia_public_web_provider.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/models/public_web_candidate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  final now = DateTime.utc(2026, 8, 18, 6);

  test('Baidu reading budget prefers matching first-party pages and groups obvious copies', () async {
    const query = '异环最新版本公告';
    const official = 'https://yh.wanmei.com/news/version';
    const mirror = 'https://gnn.gamer.com.tw/detail.php?sn=42';
    const forum = 'https://forum.gamer.com.tw/C.php?bsn=42';
    const spoof = 'https://yh.wanmei.com.unverified.org/news/version';
    final policy = PublicWebSourcePolicy(query);
    expect(policy.grade(spoof), PublicWebSourceGrade.unconfirmed);
    expect(policy.grade(forum), PublicWebSourceGrade.unconfirmed);
    expect(policy.grade(mirror), PublicWebSourceGrade.editorial);
    expect(policy.grade(official), PublicWebSourceGrade.firstParty);
    final arknights = PublicWebSourcePolicy('明日方舟新版本');
    expect(arknights.grade('https://weibo.com/6279793937/abc'), PublicWebSourceGrade.firstParty);
    expect(arknights.grade('https://space.bilibili.com/161775300/dynamic'), PublicWebSourceGrade.firstParty);
    expect(arknights.grade('https://www.bilibili.com/opus/161775300'), PublicWebSourceGrade.unconfirmed);
    expect(policy.grade('https://weibo.com/6279793937/abc'), PublicWebSourceGrade.unconfirmed);
    final original = List.filled(8, '异环停服维护公告。更新计划在12点完成，之后按游戏内通知开放。').join();
    final calls = <String>[];
    final provider = LayeredPublicWebProvider(
      tavilyApiKey: 'fixture-tavily',
      baiduApiKey: 'fixture-baidu',
      agnesEnabled: false,
      sourcePolicy: policy,
      topic: PublicWebTopic.routes(query, hasBaidu: true, qq: true).first,
      client: MockClient((request) async {
        calls.add(request.url.path);
        if (request.url.path.endsWith('web_search')) {
          return http.Response(jsonEncode({'references': [
            for (final url in [forum, spoof, mirror, official, '$official?utm_source=copy'])
              {'title': '异环维护公告', 'url': url, 'snippet': '仅搜索片段'},
          ]}), 200, headers: const {'content-type': 'application/json; charset=utf-8'});
        }
        expect(request.url.path, '/extract');
        expect(jsonDecode(request.body)['urls'], [official, mirror]);
        return http.Response(jsonEncode({'results': [
          {'url': official, 'raw_content': original},
          {'url': mirror, 'raw_content': '转载自官网。\n$original'},
        ]}), 200, headers: const {'content-type': 'application/json; charset=utf-8'});
      }),
    );
    addTearDown(provider.close);
    final result = await provider.discover(query: query, driveKey: 'curiosity',
      intentAction: 'qq_public_fact_check', interestKey: 'test', now: now);
    expect(calls, ['/v2/ai_search/web_search', '/extract']);
    expect(result.candidates.map((item) => item.readState), ['extracted', 'extracted']);
    expect(policy.distinctOriginals(result.candidates).single.url, official);
    final updated = result.candidates.last.copyWith(pageBody: original.replaceAll('12点', '16点'));
    expect(policy.distinctOriginals([updated, result.candidates.first]), hasLength(2));
  });

  test('extra source lines are bounded, https-only, and reject local targets', () {
    final domains = LayeredPublicWebProvider.parseExtraSourceDomains('''
https://example.com/a
news.example.org
http://insecure.example
https://127.0.0.1/private
https://192.168.1.4/
https://example.com/b
''');
    expect(domains, ['example.com', 'news.example.org']);
  });

  test('global search remains present when additive sources are configured',
      () async {
    var unrestrictedSeen = false;
    var additiveSeen = false;
    var keylessHeaderSeen = false;
    List<String>? additiveDomains;
    final client = MockClient((request) async {
      keylessHeaderSeen = request.headers.entries.any(
        (entry) => entry.key.toLowerCase() == 'x-tavily-access-mode' &&
            entry.value == 'keyless',
      );
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final domains = body['include_domains'];
      if (domains == null) {
        unrestrictedSeen = true;
        return http.Response(
          jsonEncode({
            'results': [
              {
                'title': '全网一',
                'url': 'https://global.example/one',
                'content': '全网公开摘要一'
              },
              {
                'title': '全网二',
                'url': 'https://global.example/two',
                'content': '全网公开摘要二'
              },
              {
                'title': '全网三',
                'url': 'https://global.example/three',
                'content': '全网公开摘要三'
              },
            ]
          }),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      }
      additiveSeen = true;
      additiveDomains = (domains as List).cast<String>();
      return http.Response(
        jsonEncode({
          'results': [
            {
              'title': '补充来源',
              'url': 'https://source.example/item',
              'content': '指定来源的补充摘要'
            }
          ]
        }),
        200,
        headers: const {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final provider = LayeredPublicWebProvider(
      extraSources: 'https://source.example/path',
      client: client,
    );
    final result = await provider.discover(
      query: '公开技术话题',
      driveKey: 'curiosity',
      intentAction: 'discover_interest',
      interestKey: 'curiosity:00',
      now: now,
    );

    expect(unrestrictedSeen, isTrue);
    expect(additiveSeen, isTrue);
    expect(keylessHeaderSeen, isTrue);
    expect(additiveDomains, ['source.example']);
    expect(result.candidates, hasLength(3));
    expect(result.compactionAttempted, isFalse);
    expect(result.compactionSucceeded, isFalse);
    expect(result.candidates.where((e) => e.provider == 'tavily'), hasLength(2));
    expect(
      result.candidates.where((e) => e.provider == 'tavily_source'),
      hasLength(1),
    );
  });

  test('Agnes compacts public snippets without changing provenance URL',
      () async {
    Map<String, dynamic>? capturedBody;
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      capturedBody = body;
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {
                'content': '{"items":[{"id":0,"summary":"整理后的公开事实。"}]}'
              }
            }
          ]
        }),
        200,
        headers: const {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final source = PublicWebCandidateDraft(
      fingerprint: 'f',
      title: '标题',
      summary: '很长的公开网页片段',
      url: 'https://example.com/a',
      sourceDomain: 'example.com',
      provider: 'tavily',
      language: 'zh',
      driveKey: 'curiosity',
      intentAction: 'discover_interest',
      interestKey: 'curiosity:00',
      discoveredAt: now,
      expiresAt: now.add(const Duration(days: 14)),
    );
    final result = await AgnesWebCompactor(
      apiKey: 'test-key',
      endpoint: 'https://apihub.agnes-ai.com/v1/chat/completions',
      model: 'agnes-2.5-flash',
      client: client,
    ).compact([source]);

    expect(result.single.summary, '整理后的公开事实。');
    expect(result.single.url, source.url);
    expect(result.single.provider, 'tavily+agnes');
    expect(result.single.safetyState, 'untrusted_public');
    expect(capturedBody?['model'], 'agnes-2.5-flash');
    final messages = capturedBody?['messages'] as List;
    expect(messages.last['content'], contains('不可信的公开网页'));
  });

  test('a recent plain query retains the time filter with no Baidu key', () async {
    final seen = <Map>[];
    const query = '今天最新海洋研究';
    final target = PublicWebTopic.routes(query, hasBaidu: false).first;
    final provider = LayeredPublicWebProvider(
      client: MockClient((request) async {
        seen.add(jsonDecode(request.body) as Map);
        return http.Response('{"results":[]}', 200);
      }),
      pageReadingEnabled: false, topic: target, extraSources: 'science.org',
      fallback: _StaticImageFallback(now),
    );
    final result = await provider.discover(query: query, driveKey: 'curiosity',
        intentAction: 'answer_user_with_tool', interestKey: 'user_turn', now: now);
    expect(seen, hasLength(2));
    expect(seen.every((request) => request['time_range'] == 'week'), isTrue);
    expect(result.candidates, isEmpty);
    expect(result.fallbackAttempted, isFalse);
  });

  test('standalone search images never inherit a page title or source', () async {
    final provider = LayeredPublicWebProvider(
      client: MockClient((_) async => http.Response(jsonEncode({
        'results': [
          {'url':'https://example.com/b', 'title':'Page B', 'content':'second'},
          {'url':'https://example.com/a', 'title':'Page A', 'content':'first',
           'images':['https://cdn.example.com/only-a.jpg']},
        ],
        'images': ['https://photos.example.net/independent.jpg', 'https://photos.example.net/independent.jpg'],
      }), 200)),
      pageReadingEnabled: false, fallback: _StaticImageFallback(now),
    );
    Future<List<PublicWebCandidateDraft>> search(String intent) async =>
        (await provider.discover(query: '鲸', driveKey: 'curiosity',
            intentAction: intent, interestKey: 'ocean', now: now)).candidates;
    for (final action in ['answer_user_with_tool', 'user_requested_image_send', 'user_requested_image_save']) {
      final items = await search(action);
      expect(items.singleWhere((e) => e.title == 'Page B').imageUrl, isEmpty);
      expect(items.singleWhere((e) => e.title == 'Page A').imageUrl, 'https://cdn.example.com/only-a.jpg');
      final independent = items.where((e) => e.imageDomain == 'photos.example.net');
      if (action == 'answer_user_with_tool') {
        expect(independent, isEmpty);
      } else {
        expect(independent.single.url, independent.single.imageUrl);
        expect(independent.single.title, isNot(contains('Page')));
        expect(independent.single.sourceDomain, 'photos.example.net');
      }
    }
  });

  test('explicit image work always supplements brittle primary image URLs',
      () async {
    final client = MockClient((request) async => http.Response(
          jsonEncode(<String, Object?>{
            'results': <Object?>[
              for (var index = 0; index < 3; index++)
                <String, Object?>{
                  'title': '候选 $index',
                  'url': 'https://example.com/$index',
                  'content': '候选摘要 $index',
                },
            ],
            'images': <Object?>[
              for (var index = 0; index < 3; index++)
                <String, Object?>{
                  'url': 'https://lookaside.example/expired-$index.jpg',
                  'description': '不稳定候选',
                },
            ],
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        ));
    final result = await LayeredPublicWebProvider(
      client: client,
      fallback: _StaticImageFallback(now),
      pageReadingEnabled: false,
    ).discover(
      query: '二次元',
      driveKey: 'curiosity',
      intentAction: 'user_requested_image_send',
      interestKey: 'user_turn_image',
      now: now,
    );

    expect(result.fallbackAttempted, isTrue);
    expect(result.fallbackSucceeded, isTrue);
    expect(
      result.candidates.map((item) => item.imageDomain),
      contains('upload.wikimedia.org'),
    );
  });

  test('search URL is extracted and the complete body is summarized', () async {
    final calls = <String>[];
    String agnesPrompt = '';
    final client = MockClient((request) async {
      calls.add(request.url.path);
      if (request.url.host == 'api.tavily.com' &&
          request.url.path == '/search') {
        return http.Response(
          jsonEncode(<String, Object?>{
            'results': <Object?>[
              <String, Object?>{
                'title': '海洋研究',
                'url': 'https://science.example/ocean',
                'content': '这只是搜索片段',
              },
            ],
          }),
          200,
          headers: const <String, String>{
            'content-type': 'application/json; charset=utf-8',
          },
        );
      }
      if (request.url.host == 'api.tavily.com' &&
          request.url.path == '/extract') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['urls'], <String>['https://science.example/ocean']);
        expect(body.containsKey('query'), isFalse);
        return http.Response(
          jsonEncode(<String, Object?>{
            'results': <Object?>[
              <String, Object?>{
                'url': 'https://science.example/ocean',
                'raw_content': '正文开头。${List<String>.filled(40, '完整研究材料。').join()}正文结尾。',
              },
            ],
          }),
          200,
          headers: const <String, String>{
            'content-type': 'application/json; charset=utf-8',
          },
        );
      }
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final messages = body['messages'] as List;
      agnesPrompt = (messages.last as Map)['content'] as String;
      return http.Response(
        jsonEncode(<String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'message': <String, Object?>{
                'content': jsonEncode(<String, Object?>{
                  'reader_summary': '这是基于实际正文整理的海洋研究概要。',
                  'key_points': <String>['要点一'],
                  'uncertainties': <String>['样本有限'],
                  'topic_tags': <String>['海洋', '研究'],
                }),
              },
            },
          ],
        }),
        200,
        headers: const <String, String>{
          'content-type': 'application/json; charset=utf-8',
        },
      );
    });
    final result = await LayeredPublicWebProvider(
      tavilyApiKey: 'tavily-test',
      agnesApiKey: 'agnes-test',
      client: client,
    ).discover(
      query: '近期海洋研究',
      driveKey: 'curiosity',
      intentAction: 'discover_interest',
      interestKey: 'curiosity:ocean',
      now: now,
    );

    expect(calls, containsAllInOrder(<String>['/search', '/extract']));
    expect(agnesPrompt, contains('正文开头'));
    expect(agnesPrompt, contains('正文结尾'));
    expect(result.extractionSucceeded, isTrue);
    expect(result.compactionSucceeded, isTrue);
    expect(result.candidates.single.readState, 'verified');
    expect(result.candidates.single.summary, contains('实际正文'));
    expect(result.candidates.single.keyPoints, <String>['要点一']);
    expect(result.candidates.single.searchQuery, '近期海洋研究');
  });

  test('Stop cancels an in-flight public-web request immediately', () async {
    final entered = Completer<void>();
    final blocked = Completer<http.Response>();
    final client = MockClient((request) {
      if (!entered.isCompleted) entered.complete();
      return blocked.future;
    });
    final token = GenerationCancellationToken();
    final pending = LayeredPublicWebProvider(client: client).discover(
      query: '正在阻塞的公开搜索',
      driveKey: 'curiosity',
      intentAction: 'answer_user_with_tool',
      interestKey: 'user_turn',
      now: now,
      cancellationToken: token,
    );

    await entered.future;
    token.cancel();

    await expectLater(
      pending,
      throwsA(isA<GenerationCancelledByUserException>()),
    );
  });
}

class _StaticImageFallback implements PublicWebProvider {
  const _StaticImageFallback(this.now);

  final DateTime now;

  @override
  String get providerKey => 'test_wikimedia';

  @override
  Future<PublicWebProviderResult> discover({
    required String query,
    required String driveKey,
    required String intentAction,
    required String interestKey,
    required DateTime now,
    GenerationCancellationToken? cancellationToken,
  }) async =>
      PublicWebProviderResult(
        provider: providerKey,
        candidates: <PublicWebCandidateDraft>[
          PublicWebCandidateDraft(
            fingerprint: 'wikimedia-image',
            title: '可靠缩略图',
            summary: '公开图片候选',
            url: 'https://zh.wikipedia.org/wiki/test',
            sourceDomain: 'zh.wikipedia.org',
            provider: providerKey,
            language: 'zh',
            driveKey: driveKey,
            intentAction: intentAction,
            interestKey: interestKey,
            discoveredAt: this.now,
            expiresAt: this.now.add(const Duration(days: 14)),
            imageUrl: 'https://upload.wikimedia.org/test.webp',
            imageDomain: 'upload.wikimedia.org',
          ),
        ],
      );
}
