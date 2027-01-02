import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/autonomy/layered_public_web_provider.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_topic.dart';
import 'package:ai_companion_localfirst/core/models/public_web_candidate.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Secure implements SecureConfig {
  _Secure(this.endpoint, this.key);
  final String endpoint, key;

  @override
  Future<({String apiKey, String endpoint})> readFirstProfile() async =>
      (apiKey: key, endpoint: endpoint);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

DeepSeekWebRecovery _recovery({
  String endpoint = 'https://api.deepseek.com/chat/completions',
  String key = 'official-fixture',
  Future<bool> Function()? allowed,
}) => DeepSeekWebRecovery(
  _Secure(endpoint, key),
  allowed: allowed ?? () async => true,
);

const _one = 'https://news.example.org/a';
const _two = 'https://news.example.org/b';
const _third = 'https://news.example.org/c';
const _other = 'https://news.example.org.invalid/x';

String _body(String url) => ('正文里的条件与例外，不得与搜索摘要混淆。$url\n') * 6;
Map<String, String> _hit(String url) => {
  'url': url,
  'title': '资料标题',
  'content': '仅是搜索摘要',
  'snippet': '仅是搜索摘要',
};
Map<String, String> _extracted(String url) => {
  'url': url,
  'raw_content': _body(url),
};

http.Response _reply(Object data, [int code = 200]) => http.Response.bytes(
  utf8.encode(jsonEncode(data)),
  code,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Future<PublicWebProviderResult> _search(
  LayeredPublicWebProvider provider, {
  GenerationCancellationToken? token,
  String query = '公开资料',
}) => provider.discover(
  query: query,
  driveKey: 'curiosity',
  intentAction: 'answer_user_with_tool',
  interestKey: 'user_turn',
  now: DateTime.utc(2027, 1, 2),
  cancellationToken: token,
);

void main() {
  test(
    'two bodies survive a broken summarizer, and instant lookup calls no summarizer',
    () async {
      for (final originalOnly in [false, true]) {
        final paths = <String>[];
        final provider = LayeredPublicWebProvider(
          tavilyApiKey: 'fixture',
          agnesApiKey: 'fixture',
          originalOnly: originalOnly,
          client: MockClient((r) async {
            paths.add(r.url.path);
            if (r.url.path == '/search') {
              return _reply({
                'results': [
                  _hit(_one),
                  {'title': '无摘要的来源', 'url': _two},
                ],
              });
            }
            if (r.url.path == '/extract') {
              return _reply({
                'results': [_extracted(_one), _extracted(_two)],
              });
            }
            return _reply({'error': 'private provider message'}, 503);
          }),
        );
        addTearDown(provider.close);
        final result = await _search(provider);
        expect(result.extractionOutputCount, 2);
        expect(result.compactionOutputCount, 0);
        expect(result.candidates.map((r) => r.pageBody), [
          _body(_one).trim(),
          _body(_two).trim(),
        ]);
        expect(
          result.candidates.map((r) => r.readState),
          everyElement(originalOnly ? 'extracted' : 'summary_failed'),
        );
        expect(
          paths.where((p) => p.endsWith('/completions')),
          hasLength(originalOnly ? 0 : 2),
        );
        expect(provider.stages.last.statusCode, originalOnly ? 200 : 503);
        expect(result.compactionAttempted, !originalOnly);
      }
    },
  );

  test(
    'only missing body is fetched and both versions stay fixed across routes',
    () async {
      final recovery = _recovery();
      final requests = <http.Request>[];
      for (var i = 0; i < 2; i++) {
        final provider = LayeredPublicWebProvider(
          tavilyApiKey: 'fixture',
          originalOnly: true,
          recovery: recovery,
          client: MockClient((r) async {
            requests.add(r);
            if (r.url.path == '/search') {
              return _reply({
                'results': [_hit(_one), _hit(_two)],
              });
            }
            if (r.url.path == '/extract') {
              return _reply({
                'results': [_extracted(_one), _extracted(_third)],
              });
            }
            return _reply({'title': '标题', 'content': _body(_two)});
          }),
        );
        addTearDown(provider.close);
        final result = await _search(provider);
        expect(result.extractionOutputCount, 2);
        expect(result.candidates.map((r) => r.pageBody), [
          _body(_one).trim(),
          _body(_two).trim(),
        ]);
        expect(result.candidates.last.provider, contains('deepseek_fetch'));
        if (i == 0) {
          expect(provider.stages[1].error, 'tavily_extract_partial');
          expect(provider.stages.last.recovery, isTrue);
          expect(provider.stages.last.output, 1);
        }
      }
      expect(requests.map((r) => r.url.path), [
        '/search',
        '/extract',
        '/v1/tools/fetch',
        '/search',
      ]);
      expect(jsonDecode(utf8.decode(requests[2].bodyBytes)), {'url': _two});
      expect(requests[2].headers['Authorization'], 'Bearer official-fixture');
      expect(requests[2].url.host, 'api.deepseek.com');
      expect(requests[2].followRedirects, isFalse);
    },
  );

  test(
    'ordinary no-match never spends, technical failure waits for the final route',
    () async {
      for (final broken in [false, true]) {
        final recovery = _recovery();
        final requests = <http.Request>[];
        for (final baidu in [true, false]) {
          final provider = LayeredPublicWebProvider(
            tavilyApiKey: 'fixture',
            baiduApiKey: 'fixture',
            originalOnly: true,
            recovery: recovery,
            allowSearchRecovery: !baidu,
            topic: PublicWebTopic(
              '公开资料',
              domains: const ['example.org'],
              fresh: true,
              baidu: baidu,
            ),
            client: MockClient((r) async {
              requests.add(r);
              if (r.url.host == 'qianfan.baidubce.com') {
                return _reply({'references': []}, broken ? 502 : 200);
              }
              if (r.url.path == '/search') return _reply({'results': []});
              if (r.url.path == '/v1/tools/search') {
                return _reply({
                  'results': [
                    _hit('https://other.org/unrelated'),
                    _hit(_other),
                    _hit(_one),
                  ],
                });
              }
              return _reply({
                'results': [_extracted(_one)],
              });
            }),
          );
          addTearDown(provider.close);
          final result = await _search(provider);
          if (!broken || baidu) {
            expect(result.candidates, isEmpty);
            expect(result.fallbackAttempted, isFalse);
          } else {
            expect(result.candidates.single.pageBody, _body(_one).trim());
            expect(result.candidates.single.provider, 'deepseek');
          }
        }
        expect(requests.map((r) => r.url.path), [
          '/v2/ai_search/web_search',
          '/search',
          if (broken) ...['/v1/tools/search', '/extract'],
        ]);
        if (broken) {
          expect(jsonDecode(utf8.decode(requests[2].bodyBytes)), {
            'query': '公开资料 site:example.org after:2026-12-26',
            'need_content': false,
            'count': 5,
          });
          expect(jsonDecode(requests.last.body)['urls'], [_one]);
        }
      }
    },
  );

  test(
    'summary-only does not request pages or invoke official recovery',
    () async {
      final paths = <String>[];
      final provider = LayeredPublicWebProvider(
        tavilyApiKey: 'fixture',
        agnesApiKey: 'fixture',
        summaryOnly: true,
        recovery: _recovery(),
        client: MockClient((r) async {
          paths.add(r.url.path);
          return _reply({
            'results': [_hit(_one)],
          });
        }),
      );
      addTearDown(provider.close);
      final result = await _search(provider);
      final item = result.candidates.single;
      expect(item.readState, 'snippet_only');
      expect(item.summary, '仅是搜索摘要');
      expect(item.pageBody, isEmpty);
      expect(
        (await provider.rereadCandidate(
          candidate: item,
          query: '公开资料',
          now: DateTime.now(),
        )).pageBody,
        isEmpty,
      );
      expect(await provider.readTopicPage(Uri.parse(_one)), isNull);
      expect(paths, ['/search']);
    },
  );

  test(
    'disabled recovery, relay keys and missing official keys never leave the device',
    () async {
      for (final recovery in [
        _recovery(allowed: () async => false),
        _recovery(endpoint: 'https://api.minimax.cn/v1/chat/completions'),
        _recovery(endpoint: 'https://api.deepseek.com.billing.net/'),
        _recovery(endpoint: 'https://api.deepseek.com:4430/'),
        _recovery(endpoint: 'https://account@api.deepseek.com/'),
        _recovery(endpoint: 'http://api.deepseek.com/'),
        _recovery(key: ''),
      ]) {
        final paths = <String>[];
        final provider = LayeredPublicWebProvider(
          tavilyApiKey: 'fixture',
          originalOnly: true,
          recovery: recovery,
          client: MockClient((r) async {
            paths.add(r.url.path);
            if (r.url.path == '/search') {
              return _reply({
                'results': [_hit(_one)],
              });
            }
            return _reply({'error': 'bad'}, 500);
          }),
        );
        addTearDown(provider.close);
        final result = await _search(provider);
        expect(result.candidates.single.readState, 'unreadable');
        expect(result.candidates.single.summary, '仅是搜索摘要');
        expect(paths, ['/search', '/extract']);
        expect(provider.stages.any((s) => s.recovery), isFalse);
      }
    },
  );

  test(
    'quota denial, unknown outcome and cancellation stop further fallback',
    () async {
      for (final mode in ['quota', 'timeout', 'cancel']) {
        final token = GenerationCancellationToken();
        final paths = <String>[];
        final provider = LayeredPublicWebProvider(
          tavilyApiKey: 'fixture',
          originalOnly: true,
          recovery: _recovery(),
          client: MockClient((r) async {
            paths.add(r.url.path);
            if (r.url.path == '/search') {
              return _reply({
                'results': [_hit(_one), _hit(_two), _hit(_third)],
              });
            }
            if (r.url.path == '/extract') {
              return _reply({
                'results': [_extracted(_one)],
              });
            }
            if (mode == 'cancel') token.cancel();
            if (mode == 'timeout') throw TimeoutException('raw request');
            return _reply({'error': 'private account'}, 402);
          }),
        );
        addTearDown(provider.close);
        final output = _search(provider, token: token);
        if (mode == 'cancel') {
          await expectLater(
            output,
            throwsA(isA<GenerationCancelledByUserException>()),
          );
        } else {
          final result = await output;
          expect(result.extractionOutputCount, 1);
          expect(result.candidates.first.pageBody, _body(_one).trim());
          expect(
            provider.stages.last.error,
            mode == 'quota'
                ? 'deepseek_fetch_http_402'
                : 'deepseek_fetch_timeout',
          );
        }
        expect(paths, ['/search', '/extract', '/v1/tools/fetch']);
      }
    },
  );

  test(
    'search snippets, truncated and blocked pages never become bodies',
    () async {
      final paths = <String>[];
      final provider = LayeredPublicWebProvider(
        tavilyApiKey: 'fixture',
        originalOnly: true,
        recovery: _recovery(),
        client: MockClient((r) async {
          paths.add(r.url.path);
          if (r.url.path == '/search') {
            return _reply({
              'results': [_hit(_one), _hit(_two), _hit(_third)],
            });
          }
          if (r.url.path == '/extract') return _reply({'results': []});
          final url = jsonDecode(r.body)['url'];
          return _reply(switch (url) {
            _one => {'snippet': _body(_one)},
            _two => {'content': _body(_two), 'truncated': true},
            _ => {'content': '登录后方可阅读。${_body(_third)}'},
          });
        }),
      );
      addTearDown(provider.close);
      final result = await _search(provider);
      expect(result.extractionOutputCount, 0);
      expect(result.candidates.map((c) => c.pageBody), everyElement(isEmpty));
      expect(paths.where((p) => p.endsWith('/fetch')), hasLength(3));
      expect(
        provider.stages.where((s) => s.recovery).every((s) => s.output == 0),
        isTrue,
      );
    },
  );

  test(
    'a changed question gets fresh source eligibility but shares the tool budget',
    () async {
      final rescue = _recovery();
      final paths = <String>[];
      for (final query in ['已有原文', '他站故障', '更换问法', '再问一次']) {
        final provider = LayeredPublicWebProvider(
          tavilyApiKey: 'fixture',
          originalOnly: true,
          recovery: rescue,
          client: MockClient((r) async {
            paths.add(r.url.path);
            if (r.url.path == '/search') {
              return query == '已有原文'
                  ? _reply({
                      'results': [_hit(_one)],
                    })
                  : _reply({}, 500);
            }
            if (r.url.path == '/extract') {
              return _reply({
                'results': [_extracted(_one)],
              });
            }
            return _reply({
              'results': [_hit(_one)],
            });
          }),
        );
        addTearDown(provider.close);
        final result = await _search(provider, query: query);
        if (query == '已有原文' || query == '他站故障') {
          expect(result.candidates.single.pageBody, _body(_one).trim());
        } else {
          expect(result.candidates, isEmpty);
        }
      }
      expect(paths, [
        '/search',
        '/extract',
        '/search',
        '/v1/tools/search',
        '/search',
        '/search',
      ]);
    },
  );

  test(
    'revoking permission during key lookup prevents even the first official request',
    () async {
      var checks = 0;
      final paths = <String>[];
      final provider = LayeredPublicWebProvider(
        tavilyApiKey: 'fixture',
        originalOnly: true,
        recovery: _recovery(allowed: () async => ++checks == 1),
        client: MockClient((r) async {
          paths.add(r.url.path);
          return _reply({}, 500);
        }),
      );
      addTearDown(provider.close);
      final result = await _search(provider);
      expect(result.fallbackAttempted, isFalse);
      expect(paths, ['/search']);
      expect(provider.stages.single.service, 'tavily');
    },
  );

  test(
    'a fresh direct read is usable as unappraised browser history',
    () async {
      final paths = <String>[];
      final provider = LayeredPublicWebProvider(
        tavilyApiKey: 'fixture',
        agnesApiKey: 'fixture',
        originalOnly: true,
        client: MockClient((r) async {
          paths.add(r.url.path);
          return _reply({
            'results': [_extracted(_one)],
          });
        }),
      );
      addTearDown(provider.close);
      final now = DateTime.utc(2027, 1, 2);
      final result = await provider.rereadCandidate(
        candidate: PublicWebCandidateDraft(
          fingerprint: 'prior',
          title: '标题',
          url: _one,
          sourceDomain: 'news.example.org',
          summary: '旧版本',
          provider: 'tavily+extract+agnes',
          language: 'zh',
          driveKey: 'curiosity',
          intentAction: 'answer_user_with_tool',
          interestKey: 'user_turn',
          semanticState: 'valid',
          keyPoints: const ['旧事实'],
          discoveredAt: now,
          expiresAt: now.add(const Duration(days: 1)),
        ),
        query: '公开资料',
        now: now,
      );
      expect(result.readState, 'extracted');
      expect(result.semanticState, 'unappraised');
      expect(result.readAt, now);
      expect(result.pageBody, _body(_one).trim());
      expect(result.summary, isEmpty);
      expect(result.keyPoints, isEmpty);
      expect(paths, ['/extract']);
    },
  );

  test(
    'a share refresh cannot replay an unconfirmed official charge as a Tavily retry',
    () async {
      for (final code in [402, 200]) {
        final paths = <String>[];
        final provider = LayeredPublicWebProvider(
          tavilyApiKey: 'fixture',
          recovery: _recovery(),
          client: MockClient((r) async {
            paths.add(r.url.path);
            if (r.url.path == '/extract') return _reply({}, 503);
            return _reply({}, code);
          }),
        );
        addTearDown(provider.close);
        final now = DateTime.utc(2027, 1, 2);
        final result = await provider.rereadCandidate(
          candidate: PublicWebCandidateDraft(
            fingerprint: 'prior',
            title: '标题',
            url: _one,
            sourceDomain: 'news.example.org',
            summary: '旧版本',
            provider: 'tavily',
            language: 'zh',
            driveKey: 'curiosity',
            intentAction: 'discover_interest',
            interestKey: 'autonomous',
            discoveredAt: now,
            expiresAt: now.add(const Duration(days: 1)),
          ),
          query: '公开资料',
          now: now,
        );
        expect(
          result.appraisalReason,
          code == 402 ? 'deepseek_access_unavailable' : 'deepseek_unconfirmed',
        );
        expect(result.pageBody, isEmpty);
        expect(paths, ['/extract', '/v1/tools/fetch']);
      }
    },
  );
}
