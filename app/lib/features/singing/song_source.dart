import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../video/bili_source.dart';

class SongRecording {
  const SongRecording({
    required this.file,
    required this.title,
    required this.artist,
    required this.provider,
    required this.pageUrl,
  });
  final File file;
  final String title, artist, provider, pageUrl;
  // All adapters request the public full recording. Trial streams are skipped.
  bool get isPreview => false;
}

class SongSourceException implements Exception {
  const SongSourceException(this.message);
  final String message;
  @override
  String toString() => message;
}

class _Track {
  const _Track(
    this.title,
    this.artist,
    this.url,
    this.page, [
    this.bytes,
    this.muxed = false,
  ]);
  final String title, artist;
  final Uri url, page;
  final int? bytes;
  final bool muxed;
}

class SongSource {
  SongSource({http.Client Function()? clientFactory})
    : _clientFactory = clientFactory ?? http.Client.new;

  final http.Client Function() _clientFactory;
  static const _timeout = Duration(seconds: 15);
  static const _maxSize = 128 * 1024 * 1024;
  static final _extra = RegExp(r'[（(【\[].*?[）)】\]]');
  static final _nonVocal = RegExp(
    r'伴奏|伴唱|卡拉[OoＯｏ]?[KkＫｋ]|纯音乐|純音樂|纯钢琴|钢琴曲|鋼琴曲|纯器乐|无人声|無人聲|消音|'
    r'オルゴール|カラオケ|オーケストラストーリーズ|instrumental|karaoke|off[\s-]*vocal|backing track|music box|orchestral suite',
    caseSensitive: false,
  );
  static final _wrongVersion = RegExp(
    r'串烧|串燒|串燴|合集|教学|教學|讲解|解说|解說|哼吟版|微醺版|加速版|慢速版|变速版|改编版|改編版|抖音版|片段|鈴聲|铃声|試聽|试听|'
    r'\b(?:medley|tutorial|snippet|preview|ringtone|remix|sped up|slowed)\b',
    caseSensitive: false,
  );
  static final _live = RegExp(r'\blive\b|现场|現場', caseSensitive: false);

  Future<SongRecording> download({
    required String title,
    required Directory directory,
    required bool Function() isCancelled,
  }) async {
    final query = title.trim();
    if (query.isEmpty) throw const SongSourceException('请告诉我想听的歌名');
    final client = _clientFactory();
    final timer = Timer.periodic(const Duration(milliseconds: 350), (_) {
      if (isCancelled()) client.close();
    });
    void check() {
      if (isCancelled()) throw const SongSourceException('已取消找歌');
    }

    try {
      await directory.create(recursive: true);
      final partial = File('${directory.path}/song-source.part');
      final file = File('${directory.path}/song-source.audio');
      try {
        Stream<_Track> catalog(Future<List<_Track>> tracks) =>
            tracks.asStream().expand((list) => list);
        final loaders = <String, Stream<_Track> Function()>{
          'QQ 音乐': () => catalog(_qq(client, query)),
          '网易云音乐': () => catalog(_netease(client, query)),
          '哔哩哔哩': () => _bili(client, query, check),
          'Internet Archive': () => catalog(_archive(client, query)),
        };
        var successfulSearch = false;
        for (final provider in loaders.entries) {
          check();
          try {
            await for (final track in provider.value().take(4)) {
              check();
              try {
                await _downloadAudio(client, track, partial, check);
              } on FileSystemException {
                rethrow;
              } on Exception {
                check();
                continue;
              }
              check();
              await partial.rename(file.path);
              return SongRecording(
                file: file,
                title: track.title,
                artist: track.artist,
                provider: provider.key,
                pageUrl: track.page.toString(),
              );
            }
            successfulSearch = true;
          } on FileSystemException {
            rethrow;
          } on Exception {
            check();
          }
        }
        throw SongSourceException(
          successfulSearch
              ? '没有找到《$query》可用的完整人声录音。可以补充歌手后重试。'
              : '暂时连不上音乐来源，请检查网络后重试。',
        );
      } finally {
        if (await partial.exists()) await partial.delete();
      }
    } finally {
      timer.cancel();
      client.close();
    }
  }

  static String _norm(String text) => text.toLowerCase().replaceAll(
    RegExp(r'''[\s《》「」『』〈〉"'“”‘’·・，,。.！!？?~～：:&＋+、_\-]'''),
    '',
  );

  static Map _map(dynamic data) => data is Map ? data : const {};

  static List<Map> _rows(dynamic data) =>
      data is List ? data.whereType<Map>().toList() : [];

  static List<String> _artists(dynamic data) =>
      _rows(data).map((a) => a['name']).whereType<String>().toList();

  // Keep titles like “夜空中最亮的星” intact. Treat “歌手的歌名” as
  // qualified only when the provider independently confirms both parts.
  static bool _matches(String query, String title, List<String> artists) {
    if (title.isEmpty || _nonVocal.hasMatch(title)) return false;
    if (_wrongVersion.hasMatch(title) && !_wrongVersion.hasMatch(query)) {
      return false;
    }
    final wanted = _norm(query);
    final forms = {_norm(title), _norm(title.replaceAll(_extra, ''))};
    forms.remove('');
    return forms.any(
      (t) =>
          t == wanted ||
          artists.any(
            (a) =>
                a.trim().isNotEmpty &&
                (_norm('$a的$t') == wanted ||
                    (query.contains(' - ') &&
                        (_norm('$a$t') == wanted || _norm('$t$a') == wanted))),
          ),
    );
  }

  static Future<Map> _json(
    http.Client client,
    Uri uri, [
    Map<String, String> headers = const {},
  ]) async {
    final response = await client
        .send(http.Request('GET', uri)..headers.addAll(headers))
        .timeout(_timeout);
    if (response.statusCode != 200) {
      await response.stream.listen((_) {}).cancel();
      throw const FormatException('来源没有返回资料');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final block in response.stream.timeout(_timeout)) {
      if (bytes.length + block.length > 4 * 1024 * 1024) {
        throw const FormatException('来源资料过大');
      }
      bytes.add(block);
    }
    final data = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (data is! Map) throw const FormatException('来源资料格式已变');
    return data;
  }

  static List<Map> _rank(List<Map> matches, String nameKey) {
    // Stable partition, retaining the catalogue's relevance order within each group.
    return [
      for (final live in [false, true])
        ...matches.where((s) => _live.hasMatch('${s[nameKey]}') == live),
    ];
  }

  static Future<List<_Track>> _qq(http.Client client, String query) async {
    const headers = {'Referer': 'https://y.qq.com/'};
    final result = await _json(
      client,
      Uri.https('c.y.qq.com', '/soso/fcgi-bin/client_search_cp', {
        'w': query,
        'format': 'json',
        'p': '1',
        'n': '18',
      }),
      headers,
    );
    final songs = _rows(_map(_map(result['data'])['song'])['list']).where((s) {
      final pay = s['pay'];
      return s['songmid'] is String &&
          (pay is! Map || pay['payplay'] != 1) &&
          _matches(query, '${s['songname'] ?? ''}', _artists(s['singer']));
    }).toList();
    final ranked = _rank(songs, 'songname').take(8).toList();
    if (ranked.isEmpty) return [];
    final ids = ranked.map((s) => s['songmid']).toList();
    final data = await _json(
      client,
      Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg', {
        'data': jsonEncode({
          'req_0': {
            'module': 'vkey.GetVkeyServer',
            'method': 'CgiGetVkey',
            'param': {
              'guid': Random.secure().nextInt(1 << 30).toString(),
              'songmid': ids,
              'songtype': List.filled(ids.length, 0),
              'uin': '0',
              'loginflag': 0,
              'platform': '20',
            },
          },
          'comm': {'format': 'json', 'ct': 24, 'cv': 0, 'uin': 0},
        }),
      }),
      headers,
    );
    final body = _map(data['req_0'])['data'];
    if (body is! Map || body['sip'] is! List) return [];
    final bases = (body['sip'] as List)
        .whereType<String>()
        .map(Uri.tryParse)
        .whereType<Uri>()
        .where((u) => u.host.endsWith('.qq.com') && u.userInfo.isEmpty);
    if (bases.isEmpty) return [];
    final byId = {for (final r in _rows(body['midurlinfo'])) r['songmid']: r};
    final tracks = <_Track>[];
    for (final song in ranked) {
      final id = song['songmid'] as String;
      final record = byId[id];
      final path = Uri.tryParse('${record?['purl'] ?? ''}');
      if (record?['result'] != 0 ||
          path == null ||
          path.hasScheme ||
          path.hasAuthority ||
          !RegExp(r'^[A-Z]\w+\.\w+$').hasMatch(path.path) ||
          path.path.startsWith('RS')) {
        continue;
      }
      tracks.add(
        _Track(
          song['songname'],
          _artists(song['singer']).join(' / '),
          bases.first.replace(scheme: 'https').resolveUri(path),
          Uri.https('y.qq.com', '/n/ryqq/songDetail/$id'),
        ),
      );
    }
    return tracks;
  }

  static Future<List<_Track>> _netease(http.Client client, String query) async {
    const headers = {'Referer': 'https://music.163.com/'};
    final result = await _json(
      client,
      Uri.https('music.163.com', '/api/search/get', {
        's': query,
        'type': '1',
        'limit': '18',
      }),
      headers,
    );
    final body = result['result'];
    if (body is! Map) return [];
    final songs = _rank(
      _rows(body['songs'])
          .where(
            (s) =>
                s['id'] is int &&
                s['fee'] != 1 &&
                s['fee'] != 4 &&
                _matches(query, '${s['name'] ?? ''}', _artists(s['artists'])),
          )
          .toList(),
      'name',
    ).take(8).toList();
    if (songs.isEmpty) return [];
    final playback = await _json(
      client,
      Uri.https('music.163.com', '/api/song/enhance/player/url', {
        'ids': jsonEncode(songs.map((s) => s['id']).toList()),
        'br': '128000',
      }),
      headers,
    );
    final byId = {for (final r in _rows(playback['data'])) r['id']: r};
    final tracks = <_Track>[];
    for (final song in songs) {
      final record = byId[song['id']];
      final url = Uri.tryParse('${record?['url'] ?? ''}');
      if (record?['code'] != 200 ||
          record?['freeTrialInfo'] != null ||
          url == null ||
          !url.host.endsWith('.126.net') ||
          url.userInfo.isNotEmpty) {
        continue;
      }
      tracks.add(
        _Track(
          song['name'],
          _artists(song['artists']).join(' / '),
          url.replace(scheme: 'https'),
          Uri.https('music.163.com', '/song', {'id': '${song['id']}'}),
          int.tryParse('${record?['size']}'),
        ),
      );
    }
    return tracks;
  }

  static Future<List<_Track>> _archive(http.Client client, String query) async {
    final terms = {query};
    final qualified = RegExp(r'^.{1,20}?的(.{2,60})$').firstMatch(query);
    if (qualified != null) terms.add(qualified.group(1)!);
    if (query.contains(' - ')) terms.addAll(query.split(' - '));
    for (final term in terms) {
      final tracks = await _archiveTitle(client, query, term);
      if (tracks.isNotEmpty) return tracks;
    }
    return [];
  }

  static Future<List<_Track>> _archiveTitle(
    http.Client client,
    String query,
    String term,
  ) async {
    final quoted = term.replaceAll(RegExp(r'["\\]'), ' ');
    final search = await _json(
      client,
      Uri.https('archive.org', '/advancedsearch.php', {
        'q': 'mediatype:audio AND title:"$quoted"',
        'output': 'json',
        'fl[]': 'identifier,title',
        'rows': '6',
      }),
    );
    final items = _rows(_map(search['response'])['docs']);
    final results = await Future.wait(
      items.map((item) async {
        final id = '${item['identifier'] ?? ''}';
        if (!RegExp(r'^[\w.-]+$').hasMatch(id) ||
            _nonVocal.hasMatch('${item['title']}')) {
          return null;
        }
        Map data;
        try {
          data = await _json(client, Uri.https('archive.org', '/metadata/$id'));
        } on Exception {
          return null;
        }
        final meta = data['metadata'];
        if (meta is! Map ||
            meta['mediatype'] != 'audio' ||
            meta['access-restricted-item'] == 'true' ||
            data['is_dark'] == true ||
            ('${meta['licenseurl']}'.contains('-nd/') ||
                '${meta['licenseurl']}'.contains('/nd/'))) {
          return null;
        }
        for (final file in _rows(data['files'])) {
          final name = '${file['name'] ?? ''}';
          if (!name.toLowerCase().endsWith('.mp3') ||
              file['private'] == 'true') {
            continue;
          }
          final size = int.tryParse('${file['size']}');
          if (size == null || size <= 0 || size > _maxSize) continue;
          final artist = '${file['artist'] ?? meta['creator'] ?? ''}'
              .replaceAll(RegExp(r'\s*\[(?:https?://|www\.)[^\]]*\]'), '')
              .trim();
          final filename = name
              .split('/')
              .last
              .replaceFirst(RegExp(r'\.mp3$', caseSensitive: false), '')
              .replaceFirst(RegExp(r'^\d{1,3}\s*[-._ ]+'), '');
          final title = '${file['title'] ?? filename}';
          if (!_matches(query, title, [artist]) ||
              _nonVocal.hasMatch('${file['album'] ?? ''} $filename') ||
              _wrongVersion.hasMatch(filename)) {
            continue;
          }
          final url = Uri(
            scheme: 'https',
            host: 'archive.org',
            pathSegments: ['download', id, ...name.split('/')],
          );
          return _Track(
            title,
            artist,
            url,
            Uri.https('archive.org', '/details/$id'),
            size,
          );
        }
        return null;
      }),
    );
    return results.whereType<_Track>().toList();
  }

  static Stream<_Track> _bili(
    http.Client client,
    String query,
    void Function() check,
  ) async* {
    final data = await _json(
      client,
      Uri.https('api.bilibili.com', '/x/web-interface/search/type', {
        'search_type': 'video',
        'keyword': query,
      }),
      BiliSource.headers,
    );
    if (data['code'] != 0 || data['data'] is! Map) return;
    final api = BiliSource(client);
    final badVideo = RegExp(
      r'解说|解說|反应|反應|教学|教學|混剪|翻跳|串烧|合集|舞蹈|跳舞|reaction|cover dance',
      caseSensitive: false,
    );
    final probed = <String>{};
    for (final entry in _rows(data['data']['result'])) {
      final id = '${entry['bvid'] ?? ''}';
      final name = '${entry['title'] ?? ''}'
          .replaceAll(RegExp(r'<[^>]*>'), '')
          .replaceAll('&amp;', '&');
      if (!RegExp(r'^BV[0-9A-Za-z]{10}$').hasMatch(id) ||
          _nonVocal.hasMatch(name) ||
          _wrongVersion.hasMatch(name) ||
          badVideo.hasMatch(name)) {
        continue;
      }
      // An upload can mention a popular song in the title without performing it.
      // Require a complete title segment plus an explicit music-performance label for longer titles.
      final marked = RegExp(
        r'官方|原唱|音樂錄影帶|音乐录影带|Official|\bMV\b|Music Video|Music Clip|主題歌',
        caseSensitive: false,
      ).hasMatch(name);
      final tokens = name.split(RegExp(r'[|《》〈〉「」『』【】]|\s+-\s+'));
      if (!_matches(query, name, []) &&
          !(marked &&
              tokens.any((token) => _matches(query, token.trim(), [])))) {
        continue;
      }
      if (probed.contains(id)) continue;
      if (probed.length == 3) break;
      probed.add(id);
      check();
      try {
        final listing = await api.resolve(id).timeout(_timeout);
        if (listing.parts.length != 1) continue;
        check();
        final part = listing.parts.single;
        BiliTracks? media;
        try {
          media = await api.tracks(id, part).timeout(_timeout);
        } on BiliFormatUnavailable {
          // Some videos only expose a combined file via the HTML5 format.
        }
        if (media == null || !media.muxed && media.audio.isEmpty) {
          check();
          media = await api.tracks(id, part, html5: true).timeout(_timeout);
        }
        final size = media.muxed && !media.estimated ? media.videoBytes : null;
        if (size != null && size > _maxSize) continue;
        final urls = (media.muxed ? media.video : media.audio)
            .map(Uri.tryParse)
            .whereType<Uri>()
            .where((url) => url.scheme == 'https');
        final page = Uri.https('www.bilibili.com', '/video/$id');
        for (final url in urls.toSet().take(3)) {
          check();
          yield _Track(
            name,
            '',
            url,
            page,
            (size ?? 0) > 0 ? size : null,
            media.muxed,
          );
        }
      } on StateError {
        check();
      } on Exception {
        check();
      }
    }
  }

  static Future<void> _downloadAudio(
    http.Client client,
    _Track track,
    File part,
    void Function() check,
  ) async {
    final request = http.Request('GET', track.url)
      ..headers['Referer'] = track.page.origin;
    final response = await client.send(request).timeout(_timeout);
    if (response.statusCode != 200 ||
        (response.contentLength ?? 0) > _maxSize ||
        response.headers['content-type']?.toLowerCase().contains('text/') ==
            true) {
      await response.stream.listen((_) {}).cancel();
      throw const FormatException('来源没有提供完整音频');
    }
    final output = await part.open(mode: FileMode.write);
    final first = BytesBuilder();
    var bytes = 0;
    try {
      await for (final data in response.stream.timeout(_timeout)) {
        check();
        bytes += data.length;
        if (bytes > _maxSize) throw const FormatException('原始录音过大');
        if (first.length < 32) first.add(data.take(32 - first.length).toList());
        await output.writeFrom(data);
      }
      await output.flush();
    } finally {
      await output.close();
    }
    final prefix = first.takeBytes();
    if (bytes < 1024 ||
        (track.bytes != null && track.bytes != bytes) ||
        (response.contentLength != null && bytes != response.contentLength) ||
        !_audioHeader(prefix) ||
        track.muxed && !await _hasMp4AudioTrack(part, bytes, check)) {
      throw const FormatException('下载不完整或该地址并非音频');
    }
  }

  // A combined Bilibili URL can also contain video alone. Read only MP4 box
  // headers, seeking past media payloads even when the track table is at EOF.
  static Future<bool> _hasMp4AudioTrack(
    File file,
    int bytes,
    void Function() check,
  ) async {
    final input = await file.open();
    const path = ['moov', 'trak', 'mdia', 'hdlr'];
    var visited = 0;
    Future<bool> find(int start, int end, int depth) async {
      for (var at = start; at + 8 <= end;) {
        check();
        if (++visited > 4096) return false;
        await input.setPosition(at);
        final head = await input.read(8);
        if (head.length != 8) return false;
        var size = ByteData.sublistView(head).getUint32(0);
        var header = 8;
        if (size == 1) {
          final extended = await input.read(8);
          if (extended.length != 8) return false;
          size = ByteData.sublistView(extended).getUint64(0);
          header = 16;
        } else if (size == 0) {
          size = end - at;
        }
        if (size < header || size > end - at) return false;
        if (String.fromCharCodes(head, 4) == path[depth]) {
          if (depth + 1 < path.length) {
            if (await find(at + header, at + size, depth + 1)) return true;
          } else if (size >= header + 12) {
            // FullBox flags and pre_defined precede the handler type.
            await input.setPosition(at + header + 8);
            if (String.fromCharCodes(await input.read(4)) == 'soun') {
              return true;
            }
          }
        }
        at += size;
      }
      return false;
    }

    try {
      return await find(0, bytes, 0);
    } finally {
      await input.close();
    }
  }

  static bool _audioHeader(Uint8List prefix) {
    final value = String.fromCharCodes(prefix);
    return value.startsWith('ID3') ||
        value.startsWith('fLaC') ||
        value.startsWith('OggS') ||
        (value.startsWith('RIFF') && value.startsWith('WAVE', 8)) ||
        value.startsWith('ftyp', 4) ||
        (prefix.length > 1 && prefix[0] == 0xff && (prefix[1] & 0xe0) == 0xe0);
  }
}
