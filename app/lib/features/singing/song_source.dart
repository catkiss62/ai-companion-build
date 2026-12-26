import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../video/bili_source.dart';
import 'song_title_match.dart';

part 'song_lookup.dart';
part 'song_source_link.dart';

class SongRecording {
  const SongRecording({
    required this.file,
    required this.title,
    required this.artist,
    required this.provider,
    required this.pageUrl,
    this.durationMs,
  });
  final File file;
  final String title, artist, provider, pageUrl;
  final int? durationMs;
  // All adapters request the public full recording. Trial streams are skipped.
  bool get isPreview => false;
}

class SongSourceException implements Exception {
  const SongSourceException(this.message);
  final String message;
  @override
  String toString() => message;
}

class SongSourceConfirmation extends SongSourceException {
  const SongSourceConfirmation(
    super.message, {
    required this.title,
    required this.artist,
    required this.sourceLink,
    this.allowMuxed = false,
  });
  final String title, artist, sourceLink;
  final bool allowMuxed;
}

class _SongHttpFailure implements Exception {
  const _SongHttpFailure(this.code);
  final int code;
}

class _Track {
  const _Track(
    this.title,
    this.artist,
    this.url,
    this.page, {
    this.bytes,
    this.durationMs,
    this.muxed = false,
  });
  final String title, artist;
  final Uri url, page;
  final int? bytes, durationMs;
  final bool muxed;
}

class SongSource {
  SongSource({http.Client Function()? clientFactory})
    : _clientFactory = clientFactory ?? http.Client.new;

  final http.Client Function() _clientFactory;
  static const _timeout = Duration(seconds: 15);
  static const _maxSize = 128 * 1024 * 1024;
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

  static String normalizeShare(String pasted) => _normalizeShare(pasted);

  /// An old source alias is not proof of which Bilibili part was recorded.
  static bool agreesWithRecording(String requested, String recorded) {
    final uri = Uri.tryParse(requested);
    if (uri == null ||
        (!_biliHosts.contains(uri.host) && uri.host != 'b23.tv')) {
      return true;
    }
    try {
      final wanted = VideoInput.parse(requested);
      if (wanted.shortUrl != null && BiliParts.query(uri) == null) return true;
      final actual = VideoInput.parse(recorded);
      return actual.bvid.isNotEmpty &&
          (wanted.bvid.isEmpty || actual.bvid == wanted.bvid) &&
          actual.page == wanted.page;
    } on FormatException {
      return false;
    }
  }

  static bool isShortLink(String link) =>
      {'163cn.tv', 'b23.tv'}.contains(Uri.tryParse(link)?.host);

  Future<String> catalogLink(String link) async {
    if (!isShortLink(link)) return link;
    final client = _clientFactory();
    try {
      final uri = await _resolveSongLink(client, Uri.parse(link), () {})
          .timeout(const Duration(seconds: 4));
      return uri.toString();
    } on Exception {
      // An old exact short-link match remains usable without its redirect service.
      return link;
    } finally {
      client.close();
    }
  }

  Future<SongRecording> download({
    required String title,
    required Directory directory,
    required bool Function() isCancelled,
  }) => _load(_SongLookup(title.trim(), ''), directory, isCancelled);

  Future<SongRecording> downloadSelection({
    required String title,
    String artist = '',
    String sourceLink = '',
    bool allowMuxed = false,
    bool preferChorus = false,
    required Directory directory,
    required bool Function() isCancelled,
  }) {
    if (!preferChorus && artist.trim().isEmpty && sourceLink.trim().isEmpty) {
      return download(
        title: title,
        directory: directory,
        isCancelled: isCancelled,
      );
    }
    return _load(
      _SongLookup(title.trim(), artist.trim()),
      directory,
      isCancelled,
      sourceLink: sourceLink.trim(),
      allowMuxed: allowMuxed,
      preferChorus: preferChorus,
    );
  }

  static const _help = '请输入歌曲的准确信息，或粘贴分享链接。';

  Future<SongRecording> _load(
    _SongLookup lookup,
    Directory directory,
    bool Function() isCancelled, {
    String sourceLink = '',
    bool allowMuxed = false,
    bool preferChorus = false,
  }) async {
    if (lookup.title.isEmpty && sourceLink.isEmpty) {
      throw const SongSourceException('请告诉我想听的歌名');
    }
    final client = _clientFactory();
    final timer = Timer.periodic(const Duration(milliseconds: 350), (_) {
      if (isCancelled()) client.close();
    });
    void check() {
      if (isCancelled()) throw const SongSourceException('已取消找歌');
    }

    try {
      check();
      await directory.create(recursive: true);
      final partial = File('${directory.path}/song-source.part');
      final file = File('${directory.path}/song-source.audio');
      try {
        final Map<String, Stream<_Track> Function()> loaders;
        if (sourceLink.isEmpty) {
          // Only NetEase supplies version-specific chorus markers. Prefer it
          // for new chorus searches, never attach its timing to another take.
          Stream<_Track> qq() =>
              Stream.fromFuture(_qq(client, lookup)).expand((list) => list);
          loaders = {
            if (!preferChorus) 'QQ 音乐': qq,
            '网易云音乐': () => Stream.fromFuture(
              _netease(client, lookup),
            ).expand((list) => list),
            if (preferChorus) 'QQ 音乐': qq,
            '哔哩哔哩': () => _bili(client, lookup, check),
            'Internet Archive': () => Stream.fromFuture(
              _archive(client, lookup),
            ).expand((list) => list),
          };
        } else {
          final direct = await _specified(
            client,
            sourceLink,
            lookup,
            check,
            allowMuxed,
          );
          loaders = {direct.provider: () => direct.tracks};
        }
        final stages = <String>[];
        var mediaFailed = false, searched = false;
        for (final provider in loaders.entries) {
          check();
          var attempted = false;
          var lastHttp = '';
          lookup.providerMatch = false;
          try {
            await for (final track in provider.value().take(4)) {
              check();
              attempted = true;
              late final Uri recordingPage;
              try {
                recordingPage = await _downloadAudio(
                  client,
                  track,
                  partial,
                  check,
                );
              } on SongSourceException {
                rethrow;
              } on FileSystemException {
                rethrow;
              } on Exception catch (error) {
                check();
                lastHttp = error is _SongHttpFailure
                    ? ' HTTP ${error.code}'
                    : '';
                mediaFailed = true;
                continue;
              }
              check();
              await partial.rename(file.path);
              return SongRecording(
                file: file,
                title: track.title,
                artist: track.artist,
                provider: provider.key,
                pageUrl: recordingPage.toString(),
                durationMs: track.durationMs,
              );
            }
            searched = true;
            if (attempted) stages.add('${provider.key}下载失败$lastHttp');
          } on SongSourceConfirmation {
            check();
            rethrow;
          } on FileSystemException {
            rethrow;
          } on Object catch (error) {
            check();
            if (error is! Exception && error is! StateError) rethrow;
            if (sourceLink.isNotEmpty && error is SongSourceException) rethrow;
            final stage = lookup.providerMatch ? '取址失败' : '查询失败';
            final http = error is _SongHttpFailure ? ' HTTP ${error.code}' : '';
            stages.add('${provider.key}$stage$http');
            if (!lookup.providerMatch &&
                (provider.key == 'QQ 音乐' || provider.key == '网易云音乐')) {
              lookup.incompleteCatalog = true;
            }
          }
        }
        check();
        if (sourceLink.isEmpty && !mediaFailed && lookup.suggestion != null) {
          throw lookup.suggestion!;
        }
        final reason = lookup.failure(
          mediaFailed: mediaFailed,
          searched: searched,
          specified: sourceLink.isNotEmpty,
        );
        final detail = stages.isEmpty ? '' : '（${stages.join('、')}）';
        throw SongSourceException('$reason$detail。$_help');
      } finally {
        if (await partial.exists()) await partial.delete();
      }
    } finally {
      timer.cancel();
      client.close();
    }
  }

  static String _norm(String text) => SongTitleMatch.normalize(text);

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
    return _matchesForm(query, _norm(title), artists) ||
        _matchesForm(
          query,
          SongTitleMatch.base(title, allowLive: true),
          artists,
        );
  }

  static bool _matchesForm(String query, String form, List<String> artists) {
    if (form.isEmpty) return false;
    final wanted = _norm(query);
    if (form == wanted) return true;
    return artists
        .where((name) => name.trim().isNotEmpty)
        .any(
          (name) =>
              _norm('$name的$form') == wanted ||
              query.contains(' - ') &&
                  (_norm('$name$form') == wanted ||
                      _norm('$form$name') == wanted),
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
      throw _SongHttpFailure(response.statusCode);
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

  static List<Map> _rank(
    List<Map> matches,
    String nameKey,
    _SongLookup lookup,
  ) {
    // Stable partition, retaining the catalogue's relevance order within each group.
    return [
      for (final live in [false, true])
        for (final full in [true, false])
          ...matches.where((s) {
            final name = '${s[nameKey]}';
            return _live.hasMatch(name) == live &&
                _matchesForm(
                      lookup.title,
                      _norm(name),
                      _artists(s['singer'] ?? s['artists'] ?? s['ar']),
                    ) ==
                    full;
          }),
    ];
  }

  static Future<List<_Track>> _qq(
    http.Client client,
    _SongLookup lookup,
  ) async {
    const headers = {'Referer': 'https://y.qq.com/'};
    final result = await _json(
      client,
      Uri.https('c.y.qq.com', '/soso/fcgi-bin/client_search_cp', {
        'w': lookup.terms,
        'format': 'json',
        'p': '1',
        'n': '18',
      }),
      headers,
    );
    final rows = _map(_map(result['data'])['song'])['list'];
    if (rows is! List) throw const FormatException('QQ 音乐搜索暂不可用');
    final songs = _rows(rows).where((song) {
      final id = song['songmid'], pay = song['pay'];
      if (id is! String || !RegExp(r'^[a-zA-Z0-9]+$').hasMatch(id)) {
        return false;
      }
      return lookup.catalogSong(
        '${song['songname'] ?? ''}',
        _artists(song['singer']),
        Uri.https('y.qq.com', '/n/ryqq/songDetail/$id'),
        pay is! Map || pay['payplay'] != 1,
      );
    }).toList();
    return _qqPlayback(
      client,
      _rank(songs, 'songname', lookup).take(8).toList(),
    );
  }

  static Future<List<_Track>> _qqPlayback(
    http.Client client,
    List<Map> ranked,
  ) async {
    if (ranked.isEmpty) return [];
    const headers = {'Referer': 'https://y.qq.com/'};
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

  static Future<List<_Track>> _netease(
    http.Client client,
    _SongLookup lookup,
  ) async {
    const headers = {'Referer': 'https://music.163.com/'};
    final result = await _json(
      client,
      Uri.https('music.163.com', '/api/search/get', {
        's': lookup.terms,
        'type': '1',
        'limit': '18',
      }),
      headers,
    );
    final body = result['result'];
    if (body is! Map || body['songs'] != null && body['songs'] is! List) {
      throw const FormatException('网易云搜索暂不可用');
    }
    final songs = _rows(body['songs']).where((song) {
      final id = song['id'];
      if (id is! int || id <= 0) return false;
      return lookup.catalogSong(
        '${song['name'] ?? ''}',
        _artists(song['artists'] ?? song['ar']),
        _neteasePage(id),
        song['fee'] != 1 && song['fee'] != 4,
      );
    }).toList();
    return _neteasePlayback(
      client,
      _rank(songs, 'name', lookup).take(8).toList(),
      lookup,
    );
  }

  static Future<List<_Track>> _neteasePlayback(
    http.Client client,
    List<Map> songs,
    _SongLookup lookup,
  ) async {
    const headers = {'Referer': 'https://music.163.com/'};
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
      if (record?['freeTrialInfo'] != null) {
        lookup.restricted = true;
        continue;
      }
      final url = Uri.tryParse('${record?['url'] ?? ''}');
      if (record?['code'] != 200 ||
          url == null ||
          !url.host.endsWith('.126.net') ||
          url.userInfo.isNotEmpty) {
        continue;
      }
      tracks.add(
        _Track(
          song['name'],
          _artists(song['artists'] ?? song['ar']).join(' / '),
          url.replace(scheme: 'https'),
          Uri.https('music.163.com', '/song', {'id': '${song['id']}'}),
          bytes: int.tryParse('${record?['size']}'),
          durationMs: int.tryParse(
            '${song['duration'] ?? song['dt'] ?? record?['time']}',
          ),
        ),
      );
    }
    return tracks;
  }

  static Future<List<_Track>> _archive(
    http.Client client,
    _SongLookup lookup,
  ) async {
    final query = lookup.title;
    final terms = {query};
    final qualified = RegExp(r'^.{1,20}?的(.{2,60})$').firstMatch(query);
    if (qualified != null) terms.add(qualified.group(1)!);
    if (query.contains(' - ')) terms.addAll(query.split(' - '));
    for (final term in terms) {
      final tracks = await _archiveTitle(client, lookup, term);
      if (tracks.isNotEmpty) return tracks;
    }
    return [];
  }

  static Future<List<_Track>> _archiveTitle(
    http.Client client,
    _SongLookup lookup,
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
    final docs = _map(search['response'])['docs'];
    if (docs is! List) throw const FormatException('录音档案搜索暂不可用');
    final items = _rows(docs);
    final results = await Future.wait(
      items.map((item) async {
        final id = '${item['identifier'] ?? ''}';
        if (!RegExp(r'^[\w.-]+$').hasMatch(id) ||
            !_validArchivePart(id) ||
            _nonVocal.hasMatch('${item['title']}')) {
          return null;
        }
        Map data;
        try {
          data = await _json(client, Uri.https('archive.org', '/metadata/$id'));
        } on Exception {
          return null;
        }
        return _archiveFile(data, id, lookup);
      }),
    );
    return results.whereType<_Track>().toList();
  }

  static bool _validArchivePart(String part) =>
      part.isNotEmpty &&
      part != '.' &&
      part != '..' &&
      !RegExp(r'[\x00-\x1f\x7f/\\]').hasMatch(part);

  static _Track? _archiveFile(
    Map data,
    String id,
    _SongLookup lookup, {
    Uri? pinned,
  }) {
    final meta = data['metadata'];
    if (meta is! Map ||
        (meta['identifier'] != null && meta['identifier'] != id) ||
        meta['mediatype'] != 'audio' ||
        '${meta['access-restricted-item']}' == 'true' ||
        '${data['is_dark']}' == 'true' ||
        ('${meta['licenseurl']}'.contains('-nd/') ||
            '${meta['licenseurl']}'.contains('/nd/'))) {
      return null;
    }
    final requiredName = pinned?.pathSegments.skip(2).join('/');
    for (final file in _rows(data['files'])) {
      final name = '${file['name'] ?? ''}';
      if ((requiredName != null && name != requiredName) ||
          !name.toLowerCase().endsWith('.mp3') ||
          !name.split('/').every(_validArchivePart) ||
          '${file['private']}' == 'true') {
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
      if (pinned == null &&
          (!lookup.matches(title, [artist]) ||
              _nonVocal.hasMatch('${file['album'] ?? ''} $filename') ||
              _wrongVersion.hasMatch(filename))) {
        continue;
      }
      lookup.noteExact();
      final url = Uri(
        scheme: 'https',
        host: 'archive.org',
        pathSegments: ['download', id, ...name.split('/')],
      );
      return _Track(title, artist, url, pinned ?? url, bytes: size);
    }
    return null;
  }

  static Stream<_Track> _resumeArchive(
    http.Client client,
    Uri locator,
    _SongLookup lookup,
  ) async* {
    final parts = locator.pathSegments;
    const unknown = SongSourceException('原参考录音已清理，旧记录没有保存具体档案文件。请重新点歌选择录音。');
    if (locator.scheme != 'https' ||
        locator.hasPort ||
        locator.userInfo.isNotEmpty ||
        locator.hasQuery ||
        parts.length < 3 ||
        parts.first != 'download' ||
        !RegExp(r'^[\w.-]+$').hasMatch(parts[1]) ||
        !parts.skip(1).every(_validArchivePart) ||
        !parts.last.toLowerCase().endsWith('.mp3') ||
        !RegExp(r'^sha256=[0-9a-f]{64}$').hasMatch(locator.fragment)) {
      throw unknown;
    }
    final id = parts[1];
    final data = await _json(client, Uri.https('archive.org', '/metadata/$id'));
    final track = _archiveFile(data, id, lookup, pinned: locator);
    if (track == null) {
      throw const SongSourceException('档案里的原录音文件已不可用，请重新点歌选择录音。');
    }
    yield track;
  }

  static Stream<_Track> _bili(
    http.Client client,
    _SongLookup lookup,
    void Function() check,
  ) async* {
    final query = lookup.artist.isEmpty
        ? lookup.title
        : '${lookup.artist}的${lookup.title}';
    final data = await _json(
      client,
      Uri.https('api.bilibili.com', '/x/web-interface/search/type', {
        'search_type': 'video',
        'keyword': lookup.terms,
      }),
      BiliSource.headers,
    );
    if (data['code'] != 0 || data['data'] is! Map) {
      throw const FormatException('B 站搜索暂不可用');
    }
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
      lookup.noteExact();
      if (probed.contains(id)) continue;
      if (probed.length == 3) break;
      probed.add(id);
      check();
      try {
        final listing = await api.resolve(id).timeout(_timeout);
        if (listing.parts.length != 1) continue;
        check();
        final part = listing.parts.single;
        await for (final track in _biliTracks(
          api,
          listing,
          part,
          name,
          check,
          // Search can never carry download consent for an unknown part.
          // An affirmative answer pins the returned URL in _specified.
          allowMuxed: false,
        )) {
          yield track;
        }
      } on SongSourceConfirmation {
        rethrow;
      } on StateError {
        check();
      } on Exception {
        check();
      }
    }
  }

  static Stream<_Track> _biliTracks(
    BiliSource api,
    VideoListing listing,
    VideoPart part,
    String name,
    void Function() check, {
    required bool allowMuxed,
  }) async* {
    BiliTracks? media;
    try {
      media = await api
          .tracks(listing.bvid, part, audioOnly: true)
          .timeout(_timeout);
    } on BiliFormatUnavailable {
      // Some recordings only expose a combined HTML5 stream.
    }
    if (media == null || !media.muxed && media.audio.isEmpty) {
      check();
      media = await api
          .tracks(listing.bvid, part, html5: true)
          .timeout(_timeout);
    }
    final size = media.muxed && !media.estimated ? media.videoBytes : null;
    if (size != null && size > _maxSize) {
      throw const SongSourceException('该投稿的音视频文件超过 128 MiB，请换一个链接。');
    }
    final urls = (media.muxed ? media.video : media.audio)
        .map(Uri.tryParse)
        .whereType<Uri>()
        .where((url) => url.scheme == 'https')
        .toSet();
    final page = _biliPage(listing.bvid, part.number);
    if (media.muxed && !allowMuxed && urls.isNotEmpty) {
      final length = size != null && size > 0
          ? '（约 ${(size / 1048576).toStringAsFixed(1)} MiB）'
          : '';
      throw SongSourceConfirmation(
        '这个投稿只有音视频合流，需要下载合流文件$length才能取出声音。要继续吗？',
        title: name,
        artist: '',
        sourceLink: page.toString(),
        allowMuxed: true,
      );
    }
    for (final url in urls.take(3)) {
      check();
      yield _Track(
        name,
        '',
        url,
        page,
        bytes: (size ?? 0) > 0 ? size : null,
        muxed: media.muxed,
      );
    }
  }

  static Future<({String provider, Stream<_Track> tracks})> _specified(
    http.Client client,
    String input,
    _SongLookup lookup,
    void Function() check,
    bool allowMuxed,
  ) async {
    // A QQ candidate comes from a previously confirmed catalogue row. The
    // public paste field accepts NetEase and Bilibili, not arbitrary QQ URLs.
    final qq = RegExp(
      r'^https://y\.qq\.com/n/ryqq/songDetail/([a-zA-Z0-9]+)$',
    ).firstMatch(input);
    if (qq != null && lookup.title.isNotEmpty) {
      final row = {
        'songmid': qq.group(1),
        'songname': lookup.title,
        'singer': [
          {'name': lookup.artist},
        ],
      };
      return (
        provider: 'QQ 音乐',
        tracks: Stream.fromFuture(
          _qqPlayback(client, [row]),
        ).expand((list) => list),
      );
    }
    final internal = Uri.tryParse(input);
    if (internal?.host == 'archive.org') {
      return (
        provider: 'Internet Archive',
        tracks: _resumeArchive(client, internal!, lookup),
      );
    }
    final start = Uri.parse(normalizeShare(input));
    Uri page;
    try {
      page = await _resolveSongLink(client, start, check);
    } on SongSourceException {
      rethrow;
    } on Exception {
      check();
      throw const SongSourceException('分享短链解析失败，请检查网络或粘贴完整链接。');
    }
    check();
    if (_biliHosts.contains(page.host)) {
      Stream<_Track> selected() async* {
        final api = BiliSource(client);
        late final VideoListing listing;
        try {
          listing = await api.resolve(page.toString()).timeout(_timeout);
        } on StateError catch (error) {
          if (error.message.contains('仅 UP 主可见')) {
            throw const SongSourceException('这条 B 站投稿仅 UP 主可见，无法取得音频。$_help');
          }
          rethrow;
        }
        final part = listing.initial;
        if (part == null) {
          throw const SongSourceException('这个投稿没有指定的分 P，请检查链接。');
        }
        final name = listing.parts.length > 1 && part.title.isNotEmpty
            ? part.title
            : listing.title;
        yield* _biliTracks(
          api,
          listing,
          part,
          name,
          check,
          allowMuxed: allowMuxed,
        );
      }

      return (provider: '哔哩哔哩', tracks: selected());
    }
    final id = int.parse(page.queryParameters['id']!);
    Stream<_Track> selectedSong() async* {
      final info = await _json(
        client,
        Uri.https('music.163.com', '/api/song/detail', {
          'id': '$id',
          'ids': '[$id]',
        }),
        const {'Referer': 'https://music.163.com/'},
      );
      final song = _rows(
        info['songs'],
      ).where((item) => item['id'] == id && item['name'] is String).firstOrNull;
      if (song == null) {
        throw const SongSourceException('网易云没有返回链接指定的录音。$_help');
      }
      if (song['fee'] == 1 || song['fee'] == 4) {
        throw const SongSourceException('这份网易云录音需要付费或会员权限。$_help');
      }
      check();
      lookup.noteExact();
      yield* Stream.fromIterable(
        await _neteasePlayback(client, [song], lookup),
      );
    }

    return (provider: '网易云音乐', tracks: selectedSong());
  }

  static Future<Uri> _downloadAudio(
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
      if (response.statusCode != 200) {
        throw _SongHttpFailure(response.statusCode);
      }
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
    if (track.page.host != 'archive.org') return track.page;
    final digest = await sha256
        .bind(
          part.openRead().map((chunk) {
            check();
            return chunk;
          }),
        )
        .single;
    final locator = track.url.replace(fragment: 'sha256=$digest');
    if (track.page.hasFragment && track.page != locator) {
      throw const SongSourceException('档案中的文件内容已更换，无法继续使用之前的录音。请重新点歌选择录音。');
    }
    return locator;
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
