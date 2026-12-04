import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/features/singing/song_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late Directory work;
  setUp(
    () async => work = await Directory.systemTemp.createTemp('sing-source-'),
  );
  tearDown(() async => work.delete(recursive: true));

  http.Response json(Object data) =>
      http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
  final sample = [...ascii.encode('ID3'), ...List<int>.filled(2048, 0)];
  Map<String, Object> qq(
    String id,
    String title,
    String artist, [
    int pay = 0,
  ]) => {
    'songmid': id,
    'songname': title,
    'singer': [
      {'name': artist},
    ],
    'pay': {'payplay': pay},
  };

  test('找歌匹配整首和点名歌手，保留歌名中的“的”，不点错伴奏、片段或其它歌曲', () async {
    const title = '夜空中最亮的星';
    final client = MockClient((r) async {
      switch (r.url.host) {
        case 'c.y.qq.com':
          return json({
            'data': {
              'song': {
                'list': [
                  qq('other', '夜空中最亮的星星', '某歌手'),
                  qq('cover', title, '其他人'),
                  qq('sample', '$title（试听）', '某歌手'),
                  qq('karaoke', '$title（伴奏）', '某歌手'),
                  qq('vip', title, '某歌手', 1),
                  qq('live', '$title（Live）', '某歌手'),
                  qq('best', title, '某歌手'),
                ],
              },
            },
          });
        case 'u.y.qq.com':
          expect(
            jsonDecode(
              r.url.queryParameters['data']!,
            )['req_0']['param']['songmid'],
            ['best', 'live'],
          );
          return json({
            'req_0': {
              'data': {
                'sip': ['http://media.qq.com/'],
                'midurlinfo': [
                  {'songmid': 'best', 'result': 0, 'purl': 'C400best.m4a'},
                  {'songmid': 'live', 'result': 0, 'purl': 'C400live.m4a'},
                ],
              },
            },
          });
        case 'media.qq.com':
          expect(r.url.scheme, 'https');
          expect(r.url.path, '/C400best.m4a');
          return http.Response.bytes(sample, 200);
        default:
          fail('意外访问 ${r.url}');
      }
    });
    final got = await SongSource(
      clientFactory: () => client,
    ).download(title: '某歌手的$title', directory: work, isCancelled: () => false);
    expect(got.title, title);
    expect(got.artist, '某歌手');
    expect(got.isPreview, isFalse);
    expect(await got.file.readAsBytes(), sample);
  });

  test('播放返回网页和试听时顺序换源，核对档案的单曲、文件头与实际字节数', () async {
    const song = '月亮代表我的心';
    final visited = <String>[];
    final client = MockClient((r) async {
      visited.add(r.url.path);
      switch (r.url.host) {
        case 'c.y.qq.com':
          return json({
            'data': {
              'song': {
                'list': [qq('abc', song, '原唱')],
              },
            },
          });
        case 'u.y.qq.com':
          return json({
            'req_0': {
              'data': {
                'sip': ['https://cdn.qq.com/'],
                'midurlinfo': [
                  {'songmid': 'abc', 'result': 0, 'purl': 'C400abc.m4a'},
                ],
              },
            },
          });
        case 'cdn.qq.com':
          return http.Response(
            '<html>Login</html>',
            200,
            headers: {'content-type': 'application/octet-stream'},
          );
        case 'music.163.com':
          if (r.url.path.endsWith('/get')) {
            return json({
              'result': {
                'songs': [
                  {
                    'name': song,
                    'id': 17,
                    'fee': 8,
                    'artists': [
                      {'name': '原唱'},
                    ],
                  },
                ],
              },
            });
          }
          return json({
            'data': [
              {
                'id': 17,
                'code': 200,
                'freeTrialInfo': {'end': 30},
                'url': 'https://cdn.126.net/clip.mp3',
              },
            ],
          });
        case 'api.bilibili.com':
          return http.Response('Unavailable in this region', 412);
        case 'archive.org':
          if (r.url.path == '/advancedsearch.php') {
            return json({
              'response': {
                'docs': [
                  {'identifier': 'set', 'title': song},
                ],
              },
            });
          }
          if (r.url.path == '/metadata/set') {
            return json({
              'metadata': {'mediatype': 'audio'},
              'files': [
                {
                  'name': 'wrong.mp3',
                  'title': '别的歌',
                  'size': '${sample.length}',
                },
                {
                  'name': 'recording.mp3',
                  'title': song,
                  'artist': '某人',
                  'size': '${sample.length}',
                },
              ],
            });
          }
          expect(r.url.path, '/download/set/recording.mp3');
          return http.Response.bytes(sample, 200);
        default:
          fail('意外访问 ${r.url}');
      }
    });
    final result = await SongSource(
      clientFactory: () => client,
    ).download(title: song, directory: work, isCancelled: () => false);
    expect(result.provider, 'Internet Archive');
    expect(result.pageUrl, 'https://archive.org/details/set');
    expect(visited, contains('/C400abc.m4a'));
    expect(await File('${work.path}/song-source.part').exists(), isFalse);
  });

  test('B站数据缺少主 CDN 时按该录音的备用音轨重试，文件名不参与解码判断', () async {
    const id = 'BV1234567890';
    const title = '测试歌曲';
    final trackBytes = [
      0,
      0,
      0,
      24,
      ...ascii.encode('ftypM4A '),
      ...List.filled(2048, 0),
    ];
    final client = MockClient((r) async {
      if (r.url.host == 'c.y.qq.com') return json({'data': '来源格式暂已改变'});
      if (r.url.host == 'music.163.com') return json({'result': {}});
      if (r.url.path == '/x/web-interface/search/type') {
        return json({
          'code': 0,
          'data': {
            'result': [
              {'bvid': id, 'title': '官方 MV《测试歌曲》'},
            ],
          },
        });
      }
      if (r.url.path == '/x/web-interface/view') {
        return json({
          'code': 0,
          'data': {
            'bvid': id,
            'videos': 1,
            'title': '官方 MV《测试歌曲》',
            'pages': [
              {'page': 1, 'duration': 200, 'cid': 12, 'part': title},
            ],
          },
        });
      }
      if (r.url.path == '/x/player/playurl') {
        return json({
          'code': 0,
          'data': {
            'cid': 12,
            'timelength': 200000,
            'dash': {
              'video': [
                {'baseUrl': 'https://test.bilivideo.com/video'},
              ],
              'audio': [
                {
                  'baseUrl': 'https://test.bilivideo.com/bad',
                  'backupUrl': ['https://test.bilivideo.com/good'],
                },
              ],
            },
          },
        });
      }
      if (r.url.path == '/bad') return http.Response('gone', 403);
      expect(r.url.path, '/good');
      expect(r.headers['Referer'], 'https://www.bilibili.com');
      return http.Response.bytes(trackBytes, 200);
    });
    final result = await SongSource(
      clientFactory: () => client,
    ).download(title: title, directory: work, isCancelled: () => false);
    expect(result.provider, '哔哩哔哩');
    expect(result.file.path, endsWith('.audio'));
    expect(await result.file.readAsBytes(), trackBytes);
  });

  // Place the track table after the media data, as progressive MP4 can do.
  List<int> container(String handler) {
    List<int> box(String name, List<int> data) {
      final size = 8 + data.length;
      return [
        size >> 24,
        (size >> 16) & 255,
        (size >> 8) & 255,
        size & 255,
        ...ascii.encode(name),
        ...data,
      ];
    }

    return [
      ...box('ftyp', ascii.encode('isom0000')),
      ...box('mdat', [...List.filled(1500, 0), ...ascii.encode('soun')]),
      ...box(
        'moov',
        box(
          'trak',
          box(
            'mdia',
            box('hdlr', [...List.filled(8, 0), ...ascii.encode(handler)]),
          ),
        ),
      ),
    ];
  }

  for (final scenario in [
    'bad CDN',
    'video only',
    'valid combined',
    'HTML5 combined',
    'oversized',
    'none',
    'cancel',
  ]) {
    test('B站找到实际可用录音才结束：$scenario', () async {
      const title = '测试歌曲';
      const ids = [
        'BV1000000001',
        'BV1000000002',
        'BV1000000003',
        'BV1000000004',
      ];
      final resolved = <String>[], downloads = <String>[];
      final audio = container('soun');
      var cancelled = false;
      final client = MockClient((r) async {
        if (r.url.host != 'api.bilibili.com' && r.url.host != 'media.test') {
          return json({});
        }
        final path = r.url.path, id = r.url.queryParameters['bvid'];
        if (path.endsWith('/search/type')) {
          return json({
            'code': 0,
            'data': {
              'result': [
                for (final id in ids) {'bvid': id, 'title': title},
              ],
            },
          });
        }
        if (path.endsWith('/view')) {
          resolved.add(id!);
          return json({
            'code': 0,
            'data': {
              'bvid': id,
              'videos': 1,
              'pages': [
                {'page': 1, 'cid': 2, 'duration': 32, 'part': title},
              ],
            },
          });
        }
        if (path.endsWith('/playurl')) {
          if (scenario == 'HTML5 combined' &&
              r.url.queryParameters['platform'] != 'html5') {
            return json({
              'code': 0,
              'data': {
                'cid': 2,
                'dash': {
                  'video': [
                    {'baseUrl': 'https://media.test/never-fetch-silent-dash'},
                  ],
                },
              },
            });
          }
          final size = scenario == 'oversized' && id == ids.first
              ? 150000000
              : audio.length;
          return json({
            'code': 0,
            'data': {
              'cid': 2,
              'durl': [
                {'url': 'https://media.test/$id', 'size': size},
              ],
            },
          });
        }
        final bv = path.substring(1);
        downloads.add(bv);
        if (scenario == 'cancel') cancelled = true;
        if (scenario == 'none' || scenario == 'bad CDN' && bv == ids.first) {
          return http.Response('gone', 403);
        }
        return http.Response.bytes(
          scenario == 'video only' && bv == ids.first
              ? container('vide')
              : audio,
          200,
        );
      });
      final request = SongSource(
        clientFactory: () => client,
      ).download(title: title, directory: work, isCancelled: () => cancelled);
      if (scenario == 'none' || scenario == 'cancel') {
        await expectLater(
          request,
          throwsA(
            isA<SongSourceException>().having(
              (e) => e.message,
              'reason',
              scenario == 'cancel' ? equals('已取消找歌') : contains('没有找到'),
            ),
          ),
        );
        expect(await work.list().toList(), isEmpty);
        expect(resolved, scenario == 'cancel' ? ids.take(1) : ids.take(3));
        expect(downloads, resolved);
      } else {
        final got = await request;
        final count =
            scenario == 'valid combined' || scenario == 'HTML5 combined'
            ? 1
            : 2;
        expect(resolved, ids.take(count));
        expect(downloads, scenario == 'oversized' ? [ids[1]] : ids.take(count));
        expect(got.pageUrl, endsWith(ids[count - 1]));
        expect(await got.file.readAsBytes(), audio);
      }
    });
  }

  test('取消时清除半个音频且没有可播放成品', () async {
    var cancelled = false;
    final client = MockClient((r) async {
      if (r.url.host == 'c.y.qq.com') {
        return json({
          'data': {
            'song': {
              'list': [qq('id', '雨', '演唱者')],
            },
          },
        });
      }
      if (r.url.host == 'u.y.qq.com') {
        return json({
          'req_0': {
            'data': {
              'sip': ['https://cdn.qq.com/'],
              'midurlinfo': [
                {'songmid': 'id', 'result': 0, 'purl': 'C400id.m4a'},
              ],
            },
          },
        });
      }
      cancelled = true;
      return http.Response.bytes(sample, 200);
    });
    await expectLater(
      SongSource(
        clientFactory: () => client,
      ).download(title: '雨', directory: work, isCancelled: () => cancelled),
      throwsA(
        isA<SongSourceException>().having((e) => e.message, 'reason', '已取消找歌'),
      ),
    );
    expect(await work.list().toList(), isEmpty);
  });
}
