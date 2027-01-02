import 'dart:async';
import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/generation_cancellation.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/autonomy/layered_public_web_provider.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_deepseek_appraiser.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_first_channel.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_read_service.dart';
import 'package:ai_companion_localfirst/core/autonomy/web_read_failure.dart';
import 'package:ai_companion_localfirst/core/autonomy/public_web_topic.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/desire/desire_engine.dart';
import 'package:ai_companion_localfirst/core/diagnostics/provider_health.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:ai_companion_localfirst/core/models/public_web_candidate.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

PublicWebCandidateDraft _page(String id, String state) =>
    PublicWebCandidateDraft(
      fingerprint: id,
      title: '海洋研究',
      summary: '线索（不能当作原文）',
      url: 'https://example.org/$id',
      sourceDomain: 'example.org',
      provider: 'tavily',
      language: 'zh',
      driveKey: 'curiosity',
      intentAction: 'discover_interest',
      interestKey: 'curiosity:whales',
      discoveredAt: DateTime.utc(2027),
      expiresAt: DateTime.utc(2027, 2),
      readState: state,
      semanticState: 'pending_appraisal',
      pageBody: '原文$id：长期追踪观察只覆盖部分区域，结论不适用于未调查海域。' * 5,
      readAt: DateTime.utc(2027),
      appraisalReason: state == 'summary_failed' ? 'agnes_http_503' : '',
    );

http.Response _response(Map data) => http.Response(
  jsonEncode({
    'choices': [
      {
        'finish_reason': 'stop',
        'message': {'content': jsonEncode(data)},
      },
    ],
  }),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const plan = FirstChannelPlan(enabled: true, apiKey: 'synthetic-plan');
  const endpoint = DeepSeekClient.defaultEndpoint;
  const key = 'synthetic-first';
  late SecureConfig secure;
  late AppDatabase db;
  late List<WebStage> stages;
  late List<http.Request> calls;
  late Future<http.Response> Function(http.Request) reply;
  late DeepSeekClient ai;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    secure = SecureConfig.forTesting(const FlutterSecureStorage());
    await secure.saveFirstProfile(key, endpoint);
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    stages = [];
    calls = [];
    reply = (_) async => _response({
      'reader_summary': '仅有局部观察。',
      'uncertainties': ['不适用未调查海域'],
    });
    http.Client transport() => MockClient((request) async {
      calls.add(request);
      return reply(request);
    });
    ai = DeepSeekClient(
      client: transport(),
      jsonClientFactory: transport,
      secureConfig: secure,
    );
  });
  tearDown(() async {
    ai.close();
    await db.closeForTesting();
  });

  Future<List<PublicWebCandidateDraft>> compact(
    List<PublicWebCandidateDraft> pages, {
    bool allowed = true,
    GenerationCancellationToken? token,
  }) => WebFirstCompaction.recover(
    db: db,
    secure: secure,
    query: '鲸类研究',
    pages: pages,
    current: () async => allowed,
    stages: stages,
    client: ai,
    cancellation: token,
  );

  Future<List<PublicWebCandidateDraft>> appraise(
    List<PublicWebCandidateDraft> pages,
  ) =>
      DeepSeekPublicWebAppraiser(
        model: DeepSeekModelProfile.flash,
        apiKey: key,
        endpoint: endpoint,
        client: ai,
        secure: secure,
        stages: stages,
      ).appraise(
        query: '鲸类研究',
        candidates: pages,
        sourceIntent: const DesireIntent(
          drive: DriveKey.curiosity,
          score: .8,
          reason: 'test',
          wantAction: 'discover_interest',
        ),
        socialExcess: 0,
      );

  test(
    'only failed or unconfigured summaries use first; no old snippets or appraisal',
    () async {
      final verified = _page('A', 'verified');
      final failed = _page('B', 'summary_failed');
      final disabled = _page('C', 'extracted');
      final blocked = _page(
        'D',
        'extracted',
      ).copyWith(pageBody: '登录后才能查看' * 20);
      final snippet = _page('E', 'snippet_only');
      final result = await compact([
        verified,
        failed,
        disabled,
        blocked,
        snippet,
      ]);
      expect(calls, hasLength(2));
      expect(calls.first.body, contains('原文B'));
      expect(calls.last.body, contains('原文C'));
      expect(calls.first.body, isNot(contains('原文A')));
      expect(calls.first.body, isNot(contains('线索')));
      expect(result.first, same(verified));
      expect(result[1].provider, 'tavily+extract+first');
      expect(result[1].summary, '仅有局部观察。');
      expect(result[1].uncertainties, ['不适用未调查海域']);
      expect(result[1].pageBody, failed.pageBody);
      expect(result[1].appraisalReason, isEmpty);
      expect(result[2].isVerifiedRead, isTrue);
      expect(PublicWebReadService.usable(result[2]), isFalse);
      expect(result[3], same(blocked));
      expect(result[4], same(snippet));
      expect(PublicWebReadService.hasBody(snippet), isFalse);
      expect(PublicWebReadService.hasBody(failed), isTrue);
      expect(PublicWebReadService.usable(failed), isFalse);
      expect(
        stages.every(
          (s) => s.stage == 'compact' && s.recovery && s.output == 1,
        ),
        isTrue,
      );
    },
  );

  test(
    'empty first summary preserves source and never becomes a candidate',
    () async {
      reply = (_) async => _response({'reader_summary': ' '});
      final source = _page('F', 'summary_failed');
      final result = await compact([source]);
      expect(result.single.readState, 'summary_failed');
      expect(result.single.pageBody, source.pageBody);
      expect((await appraise(result)).single.appraisalState, 'discard');
      expect(calls, hasLength(1));
      expect(stages.single.error, 'invalid_response');
    },
  );

  test(
    'failure of plan JSON goes to configured first once; real history-only is terminal',
    () async {
      await plan.save(secure);
      reply = (request) async => request.url.host == 'api.minimax.cn'
          ? _response({'items': []})
          : _response({
              'items': [
                {'id': 0, 'semantic_state': 'history_only'},
              ],
            });
      final result = await appraise([_page('A', 'verified')]);
      expect(calls.map((c) => c.url.host), [
        'api.minimax.cn',
        'api.deepseek.com',
      ]);
      expect(stages.map((s) => s.error), ['invalid_response', '']);
      expect(stages.last.recovery, isTrue);
      expect(result.single.appraisalState, 'history_only');
      expect(result.single.semanticState, 'history_only');
      calls.clear();
      reply = (_) async => _response({
        'items': [
          {'id': 0, 'semantic_state': 'history_only'},
        ],
      });
      final declined = await appraise([_page('B', 'verified')]);
      expect(declined.single.appraisalState, 'history_only');
      expect(calls.single.url.host, 'api.minimax.cn');
    },
  );

  test('a partial judgement does not replay an explicit decline', () async {
    await plan.save(secure);
    reply = (_) async => _response({
      'items': [
        {'id': 0, 'semantic_state': 'history_only'},
        {'id': 'bad', 'semantic_state': 'valid'},
      ],
    });
    final result = await appraise([
      _page('A', 'verified'),
      _page('B', 'verified'),
    ]);
    expect(result.first.semanticState, 'history_only');
    expect(result.last.semanticState, 'pending_appraisal');
    expect(calls, hasLength(1));
    expect(stages.single.error, 'partial_response');
  });

  test(
    'unknown paid result is never retried on the subscription or official endpoint',
    () async {
      await plan.save(secure);
      reply = (_) async => throw TimeoutException('synthetic');
      final result = await compact([
        _page('A', 'extracted'),
        _page('B', 'extracted'),
      ]);
      expect(result.every((p) => p.readState == 'summary_failed'), isTrue);
      expect(result.last.appraisalReason, 'deepseek_unconfirmed');
      expect(WebReadFailure.failedRead(result.last.appraisalReason), isTrue);
      expect(WebReadFailure.retryable(result.last.appraisalReason), isFalse);
      expect(calls, hasLength(1));
      expect(stages.single.error, 'timeout');
    },
  );

  test(
    'source revoked or user stopped before compaction makes zero posts',
    () async {
      final page = _page('A', 'extracted');
      await expectLater(
        compact([page], allowed: false),
        throwsA(isA<GenerationSourceChangedException>()),
      );
      await expectLater(
        compact([page], token: GenerationCancellationToken()..cancel()),
        throwsA(isA<GenerationCancelledByUserException>()),
      );
      expect(calls, isEmpty);
    },
  );

  test(
    'access rejection stops the batch and keeps processed material separate',
    () async {
      reply = (_) async => http.Response('{}', 402);
      final result = await compact([
        _page('A', 'verified'),
        _page('B', 'extracted'),
        _page('C', 'extracted'),
      ]);
      expect(result.first.isVerifiedRead, isTrue);
      expect(result.last.appraisalReason, 'deepseek_access_unavailable');
      expect(WebReadFailure.retryable(result.last.appraisalReason), isFalse);
      final judged = await appraise(result);
      expect(judged.first.semanticState, 'pending_appraisal');
      expect(calls, hasLength(1));
      expect(stages.single.statusCode, 402);
    },
  );

  test('two versions of one URL retain their own summaries', () async {
    final original = _page('A', 'extracted');
    final changed = original.copyWith(pageBody: '第二版正文' * 30);
    reply = (request) async => _response({
      'reader_summary': request.body.contains('第二版正文') ? '版本二' : '版本一',
    });
    final result = await compact([original, changed]);
    expect(result.map((page) => page.summary), ['版本一', '版本二']);
    expect(result.map((page) => page.pageBody), [
      original.pageBody,
      changed.pageBody,
    ]);
  });

  test(
    'explicit source restrictions survive query rewriting and respect changes',
    () {
      final sites = PublicWebTopic.requiredDomains;
      expect(sites('请只查B站的微博直播回放'), ['bilibili.com']);
      expect(sites('来源仅限：docs.Example.org 和 B站'), [
        'docs.example.org',
        'bilibili.com',
      ]);
      expect(sites('仅用 https://archive.example.org/detail'), [
        'archive.example.org',
      ]);
      expect(sites('只在微博查，改成只查 Steam'), ['store.steampowered.com']);
      expect(sites('只查B站，不要改成全网搜索'), ['bilibili.com']);
      expect(sites('只查微博，现在不限来源了'), isEmpty);
      expect(sites('只查微博，其他网站也可以'), isEmpty);
      expect(sites('不用只查B站'), isEmpty);
      expect(sites('看看微博、B站和网页的不同说法'), isEmpty);
      expect(sites('这次只查游戏公告，顺便比较微博和B站'), isEmpty);
    },
  );

  test('provider health records Agnes failure and actual recovering route', () {
    final event = ProviderHealth.webCompactionEvent(
      result: const PublicWebProviderResult(
        provider: 'tavily',
        candidates: [],
        compactionAttempted: true,
        compactionConfigured: true,
        compactionEnabled: true,
        compactionFailureReason: 'agnes_http_503',
      ),
      context: 'autonomous',
      elapsed: Duration.zero,
      resultCount: 1,
      stages: const [
        WebStage(
          stage: 'compact',
          service: 'agnes',
          error: 'agnes_http_503',
          input: 1,
        ),
        WebStage(
          stage: 'compact',
          service: 'minimax_plan',
          input: 1,
          output: 1,
          recovery: true,
        ),
      ],
    );
    expect(event.primaryOutcome, 'failed');
    expect(event.primaryErrorCategory, 'server_http');
    expect(event.fallbackOutcome, 'success');
    expect(event.finalProvider, 'minimax_plan');
    expect(event.resultCount, 1);
  });
}
