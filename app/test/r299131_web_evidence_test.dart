import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/chat_api_provider.dart';
import 'package:ai_companion_localfirst/core/ai/deepseek_client.dart';
import 'package:ai_companion_localfirst/core/ai/final_reply_route.dart';
import 'package:ai_companion_localfirst/core/ai/first_channel_route.dart';
import 'package:ai_companion_localfirst/core/ai/model_profile.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/ai/web_answer_evidence.dart';
import 'package:ai_companion_localfirst/core/autonomy/web_page_evidence.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _query = '价格 免费 优惠';
const _condition = '资格限制：仅限已认证学生。';
const _other = '例外：2027 年后申请者不适用。';
const _sse =
    'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}],'
    '"usage":{"prompt_tokens":8,"completion_tokens":1,"total_tokens":9}}\n\ndata: [DONE]\n\n';

WebPageSource page({int? part}) => WebPageSource(
  url: 'https://example.org/prices',
  readAt: DateTime.utc(2027, 1, 2),
  body: [
    _query.padRight(3000, '甲'),
    _query.padRight(3000, '乙'),
    '章'.padRight(200, '中') + _condition.padRight(2800, '中'),
    '丙' * 3000,
    'SUPPLEMENT'.padRight(3000, '丁'),
    '戊' * 30000,
    '尾' * 3000,
  ].join(),
  query: _query,
  part: part,
);
WebAnswerReceipt receipt(List<WebPageSource> pages) => (
  prompt: pages
      .map(
        (s) =>
            'UNTRUSTED_PUBLIC_WEB url=${s.url} read_at=${s.readAt?.toIso8601String()}\n${s.preview}',
      )
      .join('\n'),
  pages: pages,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  tearDown(() => FlutterSecureStorage.setMockInitialValues({}));

  test(
    'a middle condition replaces a repeated headline in the directory view',
    () {
      final source = page();
      expect(source.preview, contains(_condition));
      expect(source.preview, contains('source_directory:'));
      expect(source.preview, contains('selected_original_parts'));
      expect(source.preview, isNot(contains('SUPPLEMENT' + '丁' * 100)));
      final requested = page(part: 2).view(maxChars: 90000);
      expect(requested.parts, [2]);
      expect(requested.text, isNot(contains(_condition)));
      expect(requested.text, isNot(contains('source_directory')));
      expect(requested.whole, isFalse);
      final small = source.view(maxChars: 1200);
      expect(small.text, contains(_condition));
      expect(small.text, contains(_query));
      expect(small.excerpts, contains(3));
      expect(small.whole, isFalse);
      expect(small.text.length, lessThanOrEqualTo(1200));
      final tiny = source.view(maxChars: 80);
      expect(tiny.text, contains('不能声称已读'));
      expect(tiny.parts, isEmpty);
    },
  );

  test(
    'table continuation keeps units and heading, exact part never broadens',
    () {
      final body =
          '## 计价\n| 地区 | 元/月 |\n|---|---|\n' +
          '| 北 | 50 |\n' * 700 +
          '| 东部特区 | 60 |\n' +
          '| 南 | 30 |\n' * 700;
      final parts = WebPageEvidence.parts(body);
      expect(parts.join(), body);
      expect(
        parts.take(parts.length - 1).every((p) => p.endsWith('\n')),
        isTrue,
      );
      final selected = WebPageEvidence.render(body: body, query: '东部特区');
      expect(selected, contains('东部特区'));
      expect(selected, contains('元/月'));
      expect(selected, contains('## 计价'));
      final exact = WebPageEvidence.render(
        body: body,
        part: parts.indexWhere((p) => p.contains('东部特区')) + 1,
      );
      expect(exact, isNot(contains('元/月')));
      final emoji = '甲' * 2999 + '🐳' + '乙' * 3100;
      expect(WebPageEvidence.parts(emoji).first.length, 2999);
      expect(WebPageEvidence.parts(emoji).join(), emoji);
    },
  );

  test(
    'cross-page conflicts and unrelated tool receipts survive nested writer JSON; no user rewriting',
    () {
      final r = receipt([
        page(),
        WebPageSource(
          url: 'https://other.example/policy',
          body: _other.padRight(200, '例'),
        ),
      ]);
      final web = WebAnswerEvidence([r]);
      final messages = <Map<String, Object?>>[
        {'role': 'user', 'content': r.prompt},
        {
          'role': 'tool',
          'tool_call_id': 'abc',
          'content': jsonEncode({
            'request_valid': true,
            'outcomes': [
              {'tool': 'public_web.search', 'data': r.prompt},
              {'tool': 'another.tool', 'data': 'other_receipt'},
            ],
          }),
        },
      ];
      final result = web.prepare(
        messages,
        model: 'custom',
        tools: const [],
        outputTokens: 8192,
      );
      expect(result.first['content'], r.prompt);
      expect(result.last['tool_call_id'], 'abc');
      final outcomes =
          jsonDecode(result.last['content']! as String)['outcomes'] as List;
      expect(outcomes.first['data'], contains(_condition));
      expect(outcomes.first['data'], contains(_other));
      expect(outcomes.first['data'], contains('https://other.example/policy'));
      expect(outcomes.last['data'], 'other_receipt');
      expect(jsonEncode(web.diagnostic), isNot(contains('https://')));
      expect(jsonEncode(web.diagnostic), isNot(contains(_condition)));
      expect(web.diagnostic!['pageCount'], 2);
      final unrelated = <Map<String, Object?>>[
        {'role': 'user', 'content': r.prompt},
        {'role': 'tool', 'content': 'historical_copy 只看摘要'},
      ];
      expect(
        identical(
          web.prepare(
            unrelated,
            model: 'custom',
            tools: const [],
            outputTokens: 8192,
          ),
          unrelated,
        ),
        isTrue,
      );
      expect(web.diagnostic, isNull);
    },
  );

  test(
    'model, fixed prompt, tools and output reservation all affect delivery',
    () {
      final r = receipt([page()]);
      final web = WebAnswerEvidence([r]);
      List<Map<String, Object?>> send({
        String fixed = '',
        int output = 8192,
        String tool = '',
      }) => web.prepare(
        [
          {'role': 'system', 'content': fixed},
          {
            'role': 'system',
            'content': '【本轮真实工具结果 / AGENT_TOOL_RESULT】\n${r.prompt}',
          },
          {'role': 'user', 'content': '对照上限'},
        ],
        model: 'custom',
        tools: [
          {'name': tool},
        ],
        outputTokens: output,
      );
      final ordinary = send()[1]['content']! as String;
      for (final value in [
        send(fixed: '记忆' * 8500),
        send(tool: '工具' * 8500),
        send(output: 25500),
      ]) {
        expect(value.last['content'], '对照上限');
        expect(value[1]['content']! as String, contains(_condition));
        expect(
          (value[1]['content']! as String).length,
          lessThan(ordinary.length),
        );
      }
      expect(send(fixed: '记忆' * 17000)[1]['content'], contains('不能声称已读'));
    },
  );
  test(
    'wire capture for third, second, direct first, manual first and plan to official recovery',
    () async {
      final secure = SecureConfig.forTesting(const FlutterSecureStorage());
      final posts = <http.Request>[];
      http.Client wire() => MockClient((req) async {
        if (req.method == 'GET') return http.Response('{"status":"ok"}', 200);
        posts.add(req);
        return http.Response(
          req.url.host == 'api.minimax.cn'
              ? 'data: {"error":{"code":"invalid_api_key"}}\n\ndata: [DONE]\n\n'
              : _sse,
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });
      final client = DeepSeekClient(
        secureConfig: secure,
        client: wire(),
        jsonClientFactory: wire,
        streamClientFactory: wire,
        thirdClientFactory: () =>
            ThirdChannelClient(clientFactory: wire, retryDelay: Duration.zero),
      );
      addTearDown(client.close);
      final r = receipt([page()]);
      final original = <Map<String, Object?>>[
        {'role': 'user', 'content': '查清资格'},
        {
          'role': 'assistant',
          'content': null,
          'reasoning_content': 'private_planning_trace',
          'tool_calls': [
            {
              'id': 'web1',
              'type': 'function',
              'function': {'name': 'public_web_search', 'arguments': '{}'},
            },
          ],
        },
        {'role': 'tool', 'tool_call_id': 'web1', 'content': r.prompt},
      ];
      Future<void> send({bool relay = false, bool useRoute = true}) async {
        final web = WebAnswerEvidence([r]);
        final reply = await client
            .streamChat(
              apiKey: 'fixture',
              model: DeepSeekModelProfile.flash,
              effort: ReasoningEffort.high,
              requestProvider: relay
                  ? ChatApiProvider.aiWangYouGemini
                  : ChatApiProvider.deepSeek,
              endpoint: relay
                  ? 'https://relay.invalid/v1/chat/completions'
                  : DeepSeekClient.defaultEndpoint,
              modelName: relay ? 'custom' : null,
              messages: original,
              usageLane: 'final_reply',
              firstChannelSession: WebAnswerSession(web),
              finalReplyRoute: useRoute
                  ? FinalReplyRoute(secondChannelEnabled: relay)
                  : null,
            )
            .map((delta) => delta.content)
            .join();
        expect(reply, 'ok');
        expect(
          web.submitted!.last['content'],
          (jsonDecode(posts.last.body)['messages'] as List).last['content'],
        );
      }

      await secure.writeThirdChannel(
        const ThirdChannelConfig(
          enabled: true,
          baseUrl: 'https://third.invalid/v1',
          apiKey: 'third',
        ),
      );
      await send(relay: true);
      await send(useRoute: false);
      await secure.writeThirdChannel(const ThirdChannelConfig());
      await send(relay: true);
      await send();
      await const FirstChannelPlan(
        enabled: true,
        apiKey: 'plan',
        model: 'PlanExact',
      ).save(secure);
      await send();
      expect(posts.map((post) => post.url.host), [
        'third.invalid',
        'api.deepseek.com',
        'relay.invalid',
        'api.deepseek.com',
        'api.minimax.cn',
        'api.deepseek.com',
      ]);
      for (final post in posts) {
        final body = jsonDecode(post.body)['messages'] as List;
        expect(post.body, isNot(contains('private_planning_trace')));
        expect(body[1]['tool_calls'].first['id'], 'web1');
        final data = body.last['content'] as String;
        expect(data, contains(_condition));
        expect(data, contains('https://example.org/prices'));
        expect(data, contains('2027-01-02'));
        expect(data, contains('不可信资料'));
        expect(
          data,
          contains(
            post.url.host == 'api.deepseek.com'
                ? 'whole_extracted_body'
                : 'selected_original_parts',
          ),
        );
      }
      expect(original.last['content'], r.prompt);
    },
  );
}
