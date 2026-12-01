import 'dart:convert';
import 'package:ai_companion_localfirst/features/video/bili_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const bv = 'BV17x411w7KC';
  http.Response ok(Object value) => http.Response.bytes(
    utf8.encode(jsonEncode({'code': 0, 'data': value})),
    200,
  );

  test(
    'subtitle segments retain overlaps and expose missing minutes for ASR',
    () {
      const items = [
        VideoSubtitle(66, 67, '下'),
        VideoSubtitle(59, 61, '跨分钟'),
        VideoSubtitle(180, 181, '超出片长'),
        VideoSubtitle(119, 120, '末句'),
      ];
      final windows = VideoSubtitle.byMinute(items, 180000);
      expect(windows[0]!.single.text, '跨分钟');
      expect(windows[1]!.map((s) => s.text), ['跨分钟', '下', '末句']);
      expect(windows.containsKey(2), isFalse);
      expect(windows.containsKey(3), isFalse);
    },
  );
  test('BV defaults to P1, an explicit part survives normal share text', () {
    expect(VideoInput.parse(bv).page, 1);
    final link = VideoInput.parse(
      '来看【演示】 https://www.bilibili.com/video/$bv/?p=2&t=95',
    );
    expect(link.bvid, bv);
    expect(link.page, 2);
    expect(
      () => VideoInput.parse('https://other.invalid/video/$bv'),
      throwsFormatException,
    );
    expect(
      () => VideoInput.parse('https://www.bilibili.com/video/$bv?p=none'),
      throwsFormatException,
    );
  });

  test(
    'short link selects the real second CID for subtitles and both media tracks',
    () async {
      final calls = <String>[];
      final source = BiliSource(
        MockClient((request) async {
          calls.add(request.url.path);
          switch (request.url.path) {
            case '/sample':
              return http.Response(
                '',
                302,
                headers: {'location': 'https://www.bilibili.com/video/$bv?p=2'},
              );
            case '/x/web-interface/view':
              return ok({
                'bvid': bv,
                'title': '演示',
                'pages': [
                  {'page': 1, 'cid': 101, 'duration': 46, 'part': '上'},
                  {'page': 2, 'cid': 202, 'duration': 51, 'part': '下'},
                ],
              });
            case '/x/player/playurl':
              expect(request.url.queryParameters['cid'], '202');
              return ok({
                'dash': {
                  'video': [
                    {
                      'baseUrl': 'https://media.bilivideo.com/p2',
                      'codecid': 7,
                      'bandwidth': 8000,
                    },
                  ],
                  'audio': [
                    {
                      'baseUrl': 'https://media.bilivideo.com/a2',
                      'bandwidth': 800,
                    },
                  ],
                },
              });
            case '/x/player/v2':
              expect(request.url.queryParameters['cid'], '202');
              return ok({
                'cid': 202,
                'subtitle': {
                  'subtitles': [
                    {'lan': 'zh-CN', 'subtitle_url': '//i.hdslb.com/sub'},
                  ],
                },
              });
            case '/sub':
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode({
                    'body': [
                      {'from': 0, 'to': 2, 'content': '第二集'},
                    ],
                  }),
                ),
                200,
              );
          }
          fail('unexpected request');
        }),
      );
      final video = await source.resolve('https://b23.tv/sample');
      expect(video.initial!.title, '下');
      final tracks = await source.tracks(bv, video.initial!);
      expect(tracks.video.single, endsWith('/p2'));
      expect(tracks.audio.single, endsWith('/a2'));
      expect(tracks.videoBytes, 51000);
      expect(tracks.audioBytes, 5100);
      expect(tracks.estimated, true);
      expect((await source.subtitles(bv, video.initial!)).single.text, '第二集');
      expect(calls, contains('/sub'));
    },
  );

  test('a single muxed download uses its source byte count once', () async {
    final source = BiliSource(
      MockClient(
        (r) async => ok({
          'durl': [
            {'url': 'https://example.com/clip', 'size': 43210},
          ],
        }),
      ),
    );
    final tracks = await source.tracks(bv, const VideoPart(2, 42, '片尾', 51));
    expect(tracks.videoBytes, 43210);
    expect(tracks.audioBytes, isNull);
    expect(tracks.estimated, false);
  });

  test(
    'a missing selected part requires a new choice and fragmented media is not passed off as complete',
    () async {
      final source = BiliSource(
        MockClient(
          (r) async => r.url.path.endsWith('view')
              ? ok({
                  'bvid': bv,
                  'pages': [
                    {'page': 1, 'cid': 12, 'part': '一', 'duration': 30},
                  ],
                })
              : ok({
                  'durl': [
                    {'url': 'https://media.bilivideo.com/1'},
                    {'url': 'https://media.bilivideo.com/2'},
                  ],
                }),
        ),
      );
      final video = await source.resolve(
        'https://www.bilibili.com/video/$bv?p=3',
      );
      expect(video.initial, isNull);
      await expectLater(source.tracks(bv, video.parts.first), throwsStateError);
    },
  );
}
