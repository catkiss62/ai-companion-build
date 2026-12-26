import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/features/singing/song_chorus.dart';
import 'package:ai_companion_localfirst/features/singing/song_source.dart';
import 'package:crypto/crypto.dart';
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

  test('副歌优先选有标记的音源，指定版本不换歌，不能借用同名版本时间', () async {
    const title = '同一首歌';
    final seen = <String>[];
    var available = true;
    Map<String, Object> version(int id) => {
      'name': title,
      'id': id,
      'duration': 180000,
      'artists': [{'name': '演唱者'}],
    };
    final source = SongSource(clientFactory: () => MockClient((r) async {
      seen.add(r.url.host);
      switch (r.url.path) {
        case '/api/search/get':
          return json({
            'result': {
              'songs': [if (available) version(12)],
            },
          });
        case '/api/song/detail':
          expect(r.url.queryParameters['id'], '13');
          return json({'songs': [version(13)]});
        case '/api/song/enhance/player/url':
          final id = (jsonDecode(r.url.queryParameters['ids']!) as List).single;
          return json({
            'data': [
              {'id': id, 'code': 200, 'size': sample.length,
                'url': 'https://audio.126.net/$id.mp3'},
            ],
          });
      }
      switch (r.url.host) {
        case 'c.y.qq.com':
          return json({
            'data': {'song': {'list': [qq('other', title, '演唱者')]}},
          });
        case 'u.y.qq.com':
          return json({
            'req_0': {
              'data': {
                'sip': ['https://media.qq.com/'],
                'midurlinfo': [
                  {'songmid': 'other', 'result': 0, 'purl': 'C400other.m4a'},
                ],
              },
            },
          });
        case 'media.qq.com':
        case 'audio.126.net':
          return http.Response.bytes(sample, 200);
        default:
          fail('意外访问 ${r.url}');
      }
    }));
    final markers = <String>[];
    final chorus = SongChorusSource(clientFactory: () => MockClient((r) async {
      expect(r.url.path, '/api/song/chorus');
      markers.add(r.url.queryParameters['ids']!);
      return json({
        'code': 200,
        'chorus': [
          {'id': 12, 'startTime': 31000, 'endTime': 67000},
        ],
      });
    }));
    Future<SongRecording> run({bool prefer = true, String link = ''}) {
      seen.clear();
      return source.downloadSelection(
        title: title,
        sourceLink: link,
        preferChorus: prefer,
        directory: work,
        isCancelled: () => false,
      );
    }
    final full = await run(prefer: false);
    expect(full.provider, 'QQ 音乐');
    expect(seen.first, 'c.y.qq.com');
    final best = await run();
    expect(seen.first, 'music.163.com');
    expect(best.pageUrl, 'https://music.163.com/song?id=12');
    expect(
      await chorus.resolveChorus(best, isCancelled: () => false),
      (startMs: 31000, endMs: 67000),
    );
    const pinned = 'https://music.163.com/song?id=13';
    final other = await run(link: pinned);
    expect(other.pageUrl, pinned);
    expect(await chorus.resolveChorus(other, isCancelled: () => false), isNull);
    available = false;
    final fallback = await run();
    expect(fallback.provider, 'QQ 音乐');
    expect(await chorus.resolveChorus(fallback, isCancelled: () => false), isNull);
    expect(markers, ['[12]', '[13]']);
  });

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
    expect(
      result.pageUrl,
      'https://archive.org/download/set/recording.mp3#sha256=${sha256.convert(sample)}',
    );
    expect(visited, contains('/C400abc.m4a'));
    expect(await File('${work.path}/song-source.part').exists(), isFalse);
  });

  test('档案缓存丢失只重取最初的文件，内容被替换、限制公开或移除时不换歌', () async {
    const name = '2025/02 作品.mp3';
    final locator = Uri(
      scheme: 'https',
      host: 'archive.org',
      pathSegments: ['download', 'collection', ...name.split('/')],
      fragment: 'sha256=${sha256.convert(sample)}',
    );
    final paths = <String>[];
    var restricted = false, changed = false, missing = false;
    final source = SongSource(
      clientFactory: () => MockClient((r) async {
        expect(r.url.host, 'archive.org');
        paths.add(r.url.path);
        if (r.url.path == '/metadata/collection') {
          return json({
            'metadata': {'identifier': 'collection', 'mediatype': 'audio'},
            'files': [
              {'name': '同名.mp3', 'title': '歌名', 'size': sample.length},
              if (!missing)
                {
                  'name': name,
                  'title': '歌名',
                  'size': sample.length,
                  'private': restricted,
                },
            ],
          });
        }
        expect(r.url.pathSegments, [
          'download',
          'collection',
          '2025',
          '02 作品.mp3',
        ]);
        expect(r.url.hasFragment, isFalse);
        final bytes = List<int>.of(sample);
        if (changed) bytes[bytes.length - 1] ^= 1;
        return http.Response.bytes(bytes, 200);
      }),
    );
    Future<SongRecording> resume() => source.downloadSelection(
      title: '歌名',
      sourceLink: locator.toString(),
      directory: work,
      isCancelled: () => false,
    );
    expect((await resume()).pageUrl, locator.toString());
    expect(paths.length, 2);
    changed = true;
    await expectLater(
      resume(),
      throwsA(
        isA<SongSourceException>().having(
          (e) => e.message,
          '文件变动',
          contains('内容已更换'),
        ),
      ),
    );
    changed = false;
    expect(await File('${work.path}/song-source.part').exists(), isFalse);
    for (var n = 0; n < 2; n++) {
      paths.clear();
      restricted = n == 0;
      missing = n == 1;
      await expectLater(
        resume(),
        throwsA(
          isA<SongSourceException>().having(
            (e) => e.message,
            '明确选歌',
            contains('重新点歌'),
          ),
        ),
      );
      expect(paths, ['/metadata/collection']);
    }
  });

  test('旧档案合集及没有有效指纹的直链需重新点歌，不自动搜索同名歌曲', () async {
    final source = SongSource(
      clientFactory: () => MockClient((r) async => fail('不应联网 ${r.url}')),
    );
    for (final link in [
      'https://archive.org/details/collection',
      'https://archive.org/download/collection/file.mp3',
      'https://archive.org/download/collection/file.mp3#sha256=123',
    ]) {
      expect(() => SongSource.normalizeShare(link), throwsFormatException);
      await expectLater(
        source.downloadSelection(
          title: '歌名',
          sourceLink: link,
          directory: work,
          isCancelled: () => false,
        ),
        throwsA(
          isA<SongSourceException>().having(
            (e) => e.message,
            '无法确定原录音',
            contains('重新点歌'),
          ),
        ),
      );
    }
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
    'combined CDN',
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
      final combined = scenario != 'bad CDN' && scenario != 'none';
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
              'title': title,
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
              if (combined)
                'durl': [
                  {
                    'url': 'https://media.test/$id',
                    'size': size,
                    if (scenario == 'combined CDN')
                      'backup_url': ['https://media.test/$id-backup'],
                  },
                ]
              else
                'dash': {
                  'audio': [
                    {'baseUrl': 'https://media.test/$id'},
                  ],
                },
            },
          });
        }
        final bv = path.substring(1);
        downloads.add(bv);
        if (scenario == 'cancel') cancelled = true;
        if (scenario == 'none' ||
            (scenario == 'bad CDN' || scenario == 'combined CDN') &&
                bv == ids.first) {
          return http.Response('gone', 403);
        }
        return http.Response.bytes(
          scenario == 'video only' && bv == ids.first
              ? container('vide')
              : audio,
          200,
        );
      });
      final source = SongSource(clientFactory: () => client);
      var request = source.download(
        title: title,
        directory: work,
        isCancelled: () => cancelled,
      );
      final chosen = scenario == 'oversized' ? ids[1] : ids.first;
      if (combined) {
        try {
          await request;
          fail('按歌名找到合流时必须先征求同意');
        } on SongSourceConfirmation catch (e) {
          expect(e.allowMuxed, isTrue);
          expect(e.sourceLink, endsWith(chosen));
          expect(downloads, isEmpty);
          expect(resolved, ids.take(scenario == 'oversized' ? 2 : 1));
          resolved.clear();
          request = source.downloadSelection(
            title: title,
            sourceLink: e.sourceLink,
            allowMuxed: true,
            directory: work,
            isCancelled: () => cancelled,
          );
        }
      }
      if (scenario == 'video only') {
        await expectLater(request, throwsA(isA<SongSourceException>()));
        expect(await work.list().toList(), isEmpty);
        expect(resolved, [chosen]);
        expect(downloads, [chosen], reason: '不能将确认转给另一条投稿');
        return;
      }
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
        expect(resolved, combined ? [chosen] : ids.take(2));
        expect(downloads, scenario == 'combined CDN'
            ? [chosen, '$chosen-backup']
            : resolved);
        expect(got.pageUrl, endsWith(resolved.last));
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
  test('分享文案提取唯一歌曲并保留明确分 P，屏蔽无效地址', () {
    expect(
      SongSource.normalizeShare(
        '分享一首歌《歌》 https://y.music.163.com/m/song?id=83&userid=12。',
      ),
      'https://music.163.com/song?id=83',
    );
    expect(
      SongSource.normalizeShare('https://music.163.com/#/song?id=81'),
      endsWith('id=81'),
    );
    expect(
      SongSource.normalizeShare('看这段 BV1234567890'),
      endsWith('/BV1234567890'),
    );
    expect(
      SongSource.normalizeShare(
        'https://m.bilibili.com/video/BV1234567890/?p=3&spm=0',
      ),
      'https://www.bilibili.com/video/BV1234567890?p=3',
    );
    for (final bad in [
      'https://example.com/video/BV1234567890',
      'https://music.163.com/#/playlist?id=81',
      'https://music.163.com@other.example/song?id=22',
      'https://music.163.com/song?id=22 https://music.163.com/song?id=33',
    ]) {
      expect(() => SongSource.normalizeShare(bad), throwsFormatException);
    }
  });

  test('网易云指定短链只取指定的完整录音，绝不换至同名歌曲', () async {
    var trial = true;
    final downloads = <String>[];
    final source = SongSource(
      clientFactory: () => MockClient((request) async {
        final path = request.url.path;
        if (request.url.host == '163cn.tv') {
          expect(request.followRedirects, isFalse);
          return http.Response(
            '',
            302,
            headers: {'location': 'https://music.163.com/song?id=37'},
          );
        }
        if (path == '/api/song/detail') {
          expect(request.url.queryParameters['id'], '37');
          return json({
            'songs': [
              {'name': '误导', 'id': 99},
              {
                'name': '指定的歌',
                'id': 37,
                'duration': 176543,
                'artists': [
                  {'name': '歌手'},
                ],
              },
            ],
          });
        }
        if (path == '/api/song/enhance/player/url') {
          expect(request.url.queryParameters['ids'], '[37]');
          return json({
            'data': [
              {
                'id': 37,
                'code': 200,
                'size': sample.length,
                'url': 'https://audio.126.net/selected.mp3',
                if (trial) 'freeTrialInfo': {'end': 20},
              },
            ],
          });
        }
        expect(request.url.host, 'audio.126.net');
        downloads.add(path);
        return http.Response.bytes(sample, 200);
      }),
    );
    Future<SongRecording> run() => source.downloadSelection(
      title: '',
      sourceLink: 'https://163cn.tv/publicSong',
      directory: work,
      isCancelled: () => false,
    );
    await expectLater(
      run(),
      throwsA(
        isA<SongSourceException>().having(
          (e) => e.message,
          '仅提供试听',
          contains('试听'),
        ),
      ),
    );
    expect(downloads, isEmpty);
    trial = false;
    final result = await run();
    expect(result.artist, '歌手');
    expect(result.pageUrl, 'https://music.163.com/song?id=37');
    expect(result.durationMs, 176543);
    expect(downloads, ['/selected.mp3']);
  });

  test('公开短链跳转离开所属来源即停止解析', () async {
    final visited = <String>[];
    final source = SongSource(
      clientFactory: () => MockClient((req) async {
        visited.add(req.url.host);
        return http.Response(
          '',
          302,
          headers: {'location': 'https://other.example/web'},
        );
      }),
    );
    await expectLater(
      source.downloadSelection(
        title: '',
        directory: work,
        isCancelled: () => false,
        sourceLink: 'https://b23.tv/Clip123',
      ),
      throwsA(isA<SongSourceException>()),
    );
    expect(visited, ['b23.tv']);
  });

  for (final muxed in [false, true]) {
    test('指定 B 站分 P 用实际标题，合流在传输前征求同意：$muxed', () async {
      final downloads = <String>[];
      const id = 'BV1234567890';
      final audio = container('soun');
      final src = SongSource(
        clientFactory: () => MockClient((req) async {
          if (req.url.host == 'b23.tv') {
            return http.Response(
              '',
              302,
              headers: {'location': 'https://www.bilibili.com/video/$id'},
            );
          }
          switch (req.url.path) {
            case '/x/web-interface/view':
              return json({
                'code': 0,
                'data': {
                  'bvid': id,
                  'videos': 2,
                  'title': '自制',
                  'pages': [
                    {'page': 1, 'cid': 42, 'duration': 20, 'part': '前言'},
                    {'page': 2, 'cid': 43, 'duration': 31, 'part': '小演唱'},
                  ],
                },
              });
            case '/x/player/playurl':
              expect(req.url.queryParameters['cid'], '43');
              return json({
                'code': 0,
                'data': {
                  'cid': 43,
                  if (muxed)
                    'durl': [
                      {
                        'url': 'https://media.test/combined',
                        'size': audio.length,
                      },
                    ]
                  else
                    'dash': {
                      'audio': [
                        {'baseUrl': 'https://media.test/audio'},
                      ],
                    },
                },
              });
            default:
              expect(req.url.host, 'media.test');
              downloads.add(req.url.path);
              return http.Response.bytes(audio, 200);
          }
        }),
      );
      Future<SongRecording> run(String link, {bool allow = false}) =>
          src.downloadSelection(
            title: '',
            sourceLink: link,
            allowMuxed: allow,
            directory: work,
            isCancelled: () => false,
          );
      const link = 'https://b23.tv/Example?p=2';
      late final SongRecording recording;
      if (muxed) {
        try {
          await run(link);
          fail('未询问合流确认');
        } on SongSourceConfirmation catch (e) {
          expect(e.allowMuxed, isTrue);
          expect(e.title, '小演唱');
          expect(e.sourceLink, endsWith('$id?p=2'));
          expect(downloads, isEmpty);
          recording = await run(e.sourceLink, allow: e.allowMuxed);
        }
      } else {
        recording = await run(link);
      }
      expect(recording.title, '小演唱');
      expect(recording.pageUrl, endsWith('$id?p=2'));
      expect(downloads, [muxed ? '/combined' : '/audio']);
    });
  }

  for (final outcome in [
    'near',
    'exact',
    'paid exact',
    'ambiguous',
    'network',
  ]) {
    test('搜索时只在没有精确匹配时保留单个真实候选：$outcome', () async {
      var officialSearches = 0;
      final src = SongSource(
        clientFactory: () => MockClient((req) async {
          if (req.url.host == 'c.y.qq.com') {
            if (outcome == 'network') return http.Response('unavailable', 500);
            return json({
              'data': {
                'song': {'list': []},
              },
            });
          }
          if (req.url.path == '/api/search/get') {
            officialSearches++;
            expect(req.url.queryParameters['s'], '烂奇绩 杨羊烊');
            Map row(int id, String title, String artist, {int fee = 0}) => {
              'id': id,
              'name': title,
              'artists': [
                {'name': artist},
              ],
              'fee': fee,
            };
            return json({
              'result': {
                'songs': [
                  row(45, '烂奇迹 (不小心惹了上帝)', '杨羊烊'),
                  row(46, '烂奇绩', '其他歌手'),
                  if (outcome == 'exact' || outcome == 'paid exact')
                    row(47, '烂奇绩', '杨羊烊', fee: outcome == 'exact' ? 0 : 1),
                  if (outcome == 'ambiguous') row(48, '烂奇祭', '杨羊烊'),
                ],
              },
            });
          }
          if (req.url.path == '/api/song/detail') {
            expect(req.url.queryParameters['id'], '45');
            return json({
              'songs': [
                {
                  'id': 45,
                  'name': '烂奇迹 (不小心惹了上帝)',
                  'artists': [
                    {'name': '杨羊烊'},
                  ],
                },
              ],
            });
          }
          if (req.url.path == '/api/song/enhance/player/url') {
            final id = outcome == 'exact' ? 47 : 45;
            expect(req.url.queryParameters['ids'], '[$id]');
            return json({
              'data': [
                {
                  'id': id,
                  'url': 'https://audio.126.net/$id.mp3',
                  'size': sample.length,
                  'code': 200,
                },
              ],
            });
          }
          if (req.url.host == 'audio.126.net') {
            return http.Response.bytes(sample, 200);
          }
          if (req.url.host == 'api.bilibili.com') {
            return json({
              'code': 0,
              'data': {'result': []},
            });
          }
          if (req.url.host == 'archive.org') {
            return json({
              'response': {'docs': []},
            });
          }
          fail('Unexpected request ${req.url.path}');
        }),
      );
      final run = src.downloadSelection(
        title: '烂奇绩',
        artist: '杨羊烊',
        directory: work,
        isCancelled: () => false,
      );
      if (outcome == 'near') {
        try {
          await run;
          fail('typo should request confirmation');
        } on SongSourceConfirmation catch (e) {
          expect(e.sourceLink, endsWith('id=45'));
          expect(e.allowMuxed, isFalse);
          expect(await work.list().isEmpty, isTrue);
          final song = await src.downloadSelection(
            title: e.title,
            artist: e.artist,
            sourceLink: e.sourceLink,
            directory: work,
            isCancelled: () => false,
          );
          expect(song.title, '烂奇迹 (不小心惹了上帝)');
          expect(officialSearches, 1);
        }
      } else if (outcome == 'exact') {
        expect((await run).title, '烂奇绩');
      } else {
        await expectLater(
          run,
          throwsA(
            isA<SongSourceException>()
                .having((e) => e is SongSourceConfirmation, '不误提问', isFalse)
                .having(
                  (e) => e.message,
                  '原因',
                  contains(
                    outcome == 'paid exact'
                        ? '已找到'
                        : outcome == 'network'
                        ? 'HTTP 500'
                        : '多个',
                  ),
                ),
          ),
        );
      }
    });
  }
  test('指定投稿若受限直接说明权限且不访问其他平台', () async {
    final hosts = <String>[];
    final src = SongSource(
      clientFactory: () => MockClient((req) async {
        hosts.add(req.url.host);
        return json({'code': 62012});
      }),
    );
    await expectLater(
      src.downloadSelection(
        title: '',
        sourceLink: 'BV1234567890',
        directory: work,
        isCancelled: () => false,
      ),
      throwsA(
        isA<SongSourceException>().having(
          (e) => e.message,
          '限制原因',
          contains('仅 UP 主可见'),
        ),
      ),
    );
    expect(hosts, ['api.bilibili.com']);
  });

  test('同名优先完整歌名，保留实质版本，原文按歌手和全名查询', () async {
    final src = SongSource(
      clientFactory: () => MockClient((r) async {
        if (r.url.host == 'c.y.qq.com') {
          return json({
            'data': {
              'song': {
                'list': [
                  qq('language', '烂奇迹（日语版）', '某歌手'),
                  qq('subtitle', '烂奇迹(不小心惹了上帝)', '某歌手'),
                  qq('full', '烂奇迹', '某歌手'),
                ],
              },
            },
          });
        }
        if (r.url.host == 'u.y.qq.com') {
          expect(
            jsonDecode(
              r.url.queryParameters['data']!,
            )['req_0']['param']['songmid'],
            ['full', 'subtitle'],
          );
          return json({
            'req_0': {
              'data': {
                'sip': ['https://cdn.qq.com/'],
                'midurlinfo': [
                  {'songmid': 'full', 'result': 0, 'purl': 'C400full.m4a'},
                ],
              },
            },
          });
        }
        expect(r.url.path, '/C400full.m4a');
        return http.Response.bytes(sample, 200);
      }),
    );
    final song = await src.downloadSelection(
      title: '某歌手的烂奇迹',
      directory: work,
      isCancelled: () => false,
    );
    expect(song.title, '烂奇迹');
  });
}
