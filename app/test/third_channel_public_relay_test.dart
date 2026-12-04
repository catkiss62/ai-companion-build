import 'dart:convert';

import 'package:ai_companion_localfirst/core/ai/third_channel_client.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_config.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_event.dart';
import 'package:ai_companion_localfirst/core/ai/third_channel_models.dart';
import 'package:ai_companion_localfirst/core/diagnostics/third_channel_test_status.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const config = ThirdChannelConfig(
  baseUrl: 'https://relay.invalid/proxy/v1/chat/completions/',
  apiKey: ' sample-key ',
  modelName: 'my-choice',
);

void main() {
  for (final code in [404, 405]) {
    test(
      'optional health HTTP $code proceeds to the authenticated chat',
      () async {
        final calls = <String>[], events = <ThirdChannelEvent>[];
        final client = ThirdChannelClient(
          clientFactory: () => MockClient((r) async {
            calls.add('${r.method} ${r.url.path}');
            if (r.method == 'GET') {
              expect(r.headers.containsKey('authorization'), isFalse);
              return http.Response('unsupported', code);
            }
            expect(r.headers['authorization'], 'Bearer sample-key');
            expect(jsonDecode(r.body)['model'], 'my-choice');
            return http.Response(
              jsonEncode({
                'usage': {'prompt_tokens': 1, 'completion_tokens': 1},
                'choices': [
                  {
                    'message': {'role': 'assistant', 'content': 'OK'},
                    'finish_reason': 'stop',
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
        );
        addTearDown(client.close);
        final result = await client.complete(
          config: config,
          stream: false,
          messages: const [],
          onDiagnostic: events.add,
        );
        expect(result.content, 'OK');
        expect(calls, ['GET /health', 'POST /proxy/v1/chat/completions']);
        expect(events.single.healthHttpStatus, code);
        expect(events.single.modelHttpStatus, 200);
        expect(
          ThirdChannelTestStatus.timing(events.single),
          contains('未提供探活接口'),
        );
      },
    );
  }

  test('relay streaming requests usage on first and pooled calls', () async {
    var probes = 0;
    final client = ThirdChannelClient(
      clientFactory: () => MockClient((request) async {
        if (request.method == 'GET') {
          probes++;
          return http.Response('', 404);
        }
        expect(jsonDecode(request.body)['stream_options'], {
          'include_usage': true,
        });
        return http.Response(
          'data: {"choices":[{"delta":{"content":"OK"},"finish_reason":"stop"}]}\n\n'
          'data: {"choices":[],"usage":{"prompt_tokens":1,"completion_tokens":1}}\n\n'
          'data: [DONE]\n\n',
          200,
          headers: {'content-type': 'text/event-stream'},
        );
      }),
    );
    addTearDown(client.close);
    for (var i = 0; i < 2; i++) {
      expect(
        (await client.complete(config: config, messages: const [])).content,
        'OK',
      );
    }
    expect(probes, 1);
  });

  test('a real chat HTTP 404 is reported at the model stage', () async {
    final events = <ThirdChannelEvent>[];
    final client = ThirdChannelClient(
      clientFactory: () =>
          MockClient((_) async => http.Response('no such route', 404)),
    );
    addTearDown(client.close);
    await expectLater(
      client.complete(
        config: config,
        messages: const [],
        onDiagnostic: events.add,
      ),
      throwsA(
        isA<ThirdChannelFailure>().having((e) => e.code, 'code', 'http_404'),
      ),
    );
    expect(events.single.stage, 'model');
  });

  test(
    'root, /v1, full endpoint and proxy prefix share the correct model path',
    () {
      for (final entry in {
        'https://relay.invalid': '/v1/models',
        'https://relay.invalid/v1/': '/v1/models',
        'https://relay.invalid/v1/chat/completions': '/v1/models',
        config.baseUrl: '/proxy/v1/models',
      }.entries) {
        expect(
          ThirdChannelConfig(baseUrl: entry.key).modelsEndpoint.path,
          entry.value,
        );
      }
    },
  );

  test(
    'model list uses the draft key and returns ordered distinct identifiers',
    () async {
      final client = MockClient((r) async {
        expect(r.method, 'GET');
        expect(r.url.path, '/proxy/v1/models');
        expect(r.headers['authorization'], 'Bearer sample-key');
        expect(r.followRedirects, isFalse);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'data': [
                {'id': '模型乙'},
                {'id': 'alpha '},
                {'id': 'alpha'},
                {'id': 42},
                null,
              ],
            }),
          ),
          200,
        );
      });
      expect(await fetchThirdChannelModels(config, client), ['模型乙', 'alpha']);
    },
  );

  for (final item in [
    (401, 'private upstream detail'),
    (404, 'missing'),
    (200, '<html>'),
    (200, '{"data":[]}'),
  ]) {
    test('unavailable catalogue keeps manual configuration: $item', () async {
      await expectLater(
        fetchThirdChannelModels(
          config,
          MockClient((_) async => http.Response(item.$2, item.$1)),
        ),
        throwsA(
          isA<FormatException>()
              .having((e) => e.message, 'message', contains('手填'))
              .having(
                (e) => e.toString(),
                'safe',
                isNot(contains('private upstream detail')),
              ),
        ),
      );
    });
  }
}
