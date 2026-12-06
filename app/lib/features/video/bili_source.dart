import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

class BiliPartConflict extends FormatException {
  const BiliPartConflict() : super('分 P 冲突，请只保留一个分 P。');
}

class ShareTargetConflict extends FormatException {
  const ShareTargetConflict() : super('一次只能处理一个投稿，请只保留一个链接或 BV 号。');
}

/// Only explicit selectors count. Keep "unspecified" distinct from P1
/// until all selectors (including short-link redirects) have been checked.
class BiliParts {
  static final bv = RegExp(
    r'(?<![A-Za-z0-9_])BV[A-Za-z0-9]{10}(?![A-Za-z0-9_])',
  );
  static final urls = RegExp(
    r'''https?://(?:(?!https?://|[,+]BV[A-Za-z0-9]{10})[^\s<>"'【】「」《》，、＋。；！）])+''',
    caseSensitive: false,
  );
  static final marker = RegExp(
    r'(?<![A-Za-z0-9._])[Pp]\s*(-?\d+)(?![A-Za-z0-9_])|第\s*(-?\d+)\s*[Pp]',
  );
  static int? merge(int? a, int? b) {
    if (a != null && b != null && a != b) throw const BiliPartConflict();
    return a ?? b;
  }

  static int _number(String raw) {
    final n = int.tryParse(raw);
    if (n == null || n <= 0 || !RegExp(r'^\d+$').hasMatch(raw)) {
      throw const FormatException('分 P 编号无效');
    }
    return n;
  }

  static int? query(Uri uri) {
    int? part;
    for (final raw in uri.queryParametersAll['p'] ?? const <String>[]) {
      part = merge(part, _number(raw));
    }
    return part;
  }

  static String cleanLink(String link) =>
      link.replaceFirst(RegExp(r'[)\].,!;，。；！）]+$'), '');

  /// Check identities before combining selectors. A missing selector is
  /// distinct from an explicit P1. Unresolved short links are opaque.
  static int? sharePart(String text) {
    final outside = text.replaceAll(urls, ' ');
    final ids = bv.allMatches(outside).map((m) => m[0]!).toSet();
    final links = <Uri>[];
    var other = false;
    for (final m in urls.allMatches(text)) {
      final u = Uri.tryParse(cleanLink(m[0]!));
      if (u == null || u.userInfo.isNotEmpty || u.hasPort) {
        throw const FormatException('无效的分享链接');
      }
      if (u.host == 'b23.tv') {
        if (!RegExp(r'^/[A-Za-z0-9_-]+/?$').hasMatch(u.path)) {
          throw const FormatException('无效的 B 站短链');
        }
        ids.add('short:${u.pathSegments.first}');
      } else if (const {'www.bilibili.com','bilibili.com','m.bilibili.com'}.contains(u.host)) {
        final match = RegExp(r'^/video/(BV[0-9A-Za-z]{10})/?$').firstMatch(u.path);
        if (match == null) throw const FormatException('请粘贴带 BV 号的投稿链接');
        ids.add(match[1]!);
      } else {
        other = true;
        continue;
      }
      links.add(u);
    }
    if (ids.length > 1 || (ids.isNotEmpty && other)) {
      throw const ShareTargetConflict();
    }
    if (ids.isEmpty) return null;
    int? page = inText(text);
    for (final link in links) {
      page = merge(page, query(link));
    }
    return page;
  }

  static int? inText(String text) {
    var rest = text
        .replaceAll(urls, ' ')
        .replaceAll(RegExp(r'【[^】]*】|《[^》]*》'), ' ');
    int? part;
    rest = rest
        .replaceAllMapped(
          RegExp(r'BV[A-Za-z0-9]{10}(\?[A-Za-z0-9_?%=&.+-]+)'),
          (m) {
            part = merge(part, query(Uri.parse(m[1]!)));
            return ' ';
          },
        )
        .replaceAll(bv, ' ');
    for (final m in marker.allMatches(rest)) {
      part = merge(part, _number((m[1] ?? m[2])!));
    }
    return part;
  }
}

class VideoInput {
  const VideoInput(this.bvid, this.page, [this.shortUrl]);
  final String bvid;
  final int page;
  final Uri? shortUrl;
  static VideoInput parse(String input) {
    final raw = BiliParts.urls.firstMatch(input)?.group(0);
    final hint = BiliParts.sharePart(input);
    if (raw != null) {
      final uri = Uri.tryParse(BiliParts.cleanLink(raw));
      if (uri == null || uri.userInfo.isNotEmpty || uri.hasPort) {
        throw const FormatException('无效的视频链接');
      }
      final page = BiliParts.merge(BiliParts.query(uri), hint) ?? 1;
      if (uri.host == 'b23.tv' && uri.path.length > 1) {
        return VideoInput(
          '',
          page,
          uri.replace(
            scheme: 'https',
            queryParameters: hint == null
                ? null
                : {...uri.queryParameters, 'p': '$page'},
          ),
        );
      }
      if (![
        'www.bilibili.com',
        'bilibili.com',
        'm.bilibili.com',
      ].contains(uri.host)) {
        throw const FormatException('请粘贴 B 站视频链接或 BV 号');
      }
      final m = RegExp(
        r'^/video/(BV[0-9A-Za-z]{10})(?:/|$)',
      ).firstMatch(uri.path);
      if (m != null) return VideoInput(m[1]!, page);
      throw const FormatException('当前入口支持带 BV 号的 B 站投稿视频');
    }
    final ids = BiliParts.bv.allMatches(input).map((m) => m[0]!).toSet();
    if (ids.length > 1) throw const FormatException('请指定一个 BV 号');
    if (ids.isEmpty) throw const FormatException('没有找到视频链接或 BV 号');
    return VideoInput(ids.single, hint ?? 1);
  }
}

class VideoPart {
  const VideoPart(this.number, this.cid, this.title, this.seconds);
  final int number, cid, seconds;
  final String title;
}

class VideoListing {
  const VideoListing(
    this.bvid,
    this.title,
    this.parts,
    this.requested, [
    this.author = '',
  ]);
  final String bvid, title, author;
  final List<VideoPart> parts;
  final int requested;
  VideoPart? get initial {
    for (final p in parts) {
      if (p.number == requested) return p;
    }
    return null;
  }
}

class BiliTracks {
  const BiliTracks(
    this.video,
    this.audio,
    this.muxed, {
    this.videoBytes,
    this.audioBytes,
    this.durationMs,
    this.estimated = true,
  });
  final int? videoBytes, audioBytes, durationMs;
  final bool estimated;
  final List<String> video, audio;
  final bool muxed;
}

class VideoSubtitle {
  const VideoSubtitle(
    this.start,
    this.end,
    this.text, {
    this.language = '',
    this.endKnown = true,
  });
  final double start, end;
  final String text;
  final String language;
  final bool endKnown;

  static Map<int, List<VideoSubtitle>> byMinute(
    List<VideoSubtitle> items,
    int durationMs,
  ) {
    final windows = <int, List<VideoSubtitle>>{};
    for (final item in items) {
      if (!item.start.isFinite ||
          !item.end.isFinite ||
          item.text.trim().isEmpty) {
        continue;
      }
      final from = math.max(0, (item.start * 1000).floor());
      final until = math.min(durationMs, (item.end * 1000).ceil());
      if (until <= from) continue;
      for (
        var minute = from ~/ 60000;
        minute <= (until - 1) ~/ 60000;
        minute++
      ) {
        (windows[minute] ??= []).add(item);
      }
    }
    for (final entries in windows.values) {
      entries.sort((a, b) => a.start.compareTo(b.start));
    }
    return windows;
  }
}

class BiliFormatUnavailable extends StateError {
  BiliFormatUnavailable(super.message);
}

bool isBiliFormatFailure(Object error) =>
    error is BiliFormatUnavailable ||
    error is _BiliHttpError &&
        (const {403, 404, 408, 410}.contains(error.status) ||
            error.status >= 500 && error.status <= 599);

class _BiliHttpError extends StateError {
  _BiliHttpError(this.status) : super('B 站返回 HTTP $status');
  final int status;
}

class BiliSource {
  const BiliSource(this.client);
  final http.Client client;
  static const headers = {'Referer': 'https://www.bilibili.com/'};
  Future<dynamic> _data(String path, Map<String, String> query) async {
    final r = await client.get(
      Uri.https('api.bilibili.com', path, query),
      headers: headers,
    );
    if (r.statusCode != 200) throw _BiliHttpError(r.statusCode);
    final json = jsonDecode(utf8.decode(r.bodyBytes));
    if (json is Map && json['code'] == 62012) {
      throw StateError('B 站返回「仅 UP 主可见」（62012）');
    }
    if (json is! Map || json['code'] != 0) {
      throw StateError('B 站暂未提供此资料（${json is Map ? json['code'] : '响应异常'}）');
    }
    return json['data'];
  }

  Future<Map> api(String path, Map<String, String> query) async {
    final data = await _data(path, query);
    if (data is! Map) throw StateError('B 站返回的资料格式异常');
    return data;
  }

  Future<VideoListing> resolve(String text) async {
    var input = VideoInput.parse(text);
    int? explicit = input.shortUrl == null
        ? null
        : BiliParts.query(input.shortUrl!);
    for (var i = 0; input.shortUrl != null && i < 4; i++) {
      final source = input.shortUrl!;
      final r = await client.get(source);
      final location = r.headers['location'];
      if (r.statusCode < 300 ||
          r.statusCode >= 400 ||
          location == null ||
          location.isEmpty) {
        throw StateError('短链没有返回视频地址，可粘贴 BV 号');
      }
      final target = source.resolve(location);
      final next = VideoInput.parse(target.toString());
      explicit = BiliParts.merge(explicit, BiliParts.query(target));
      input = VideoInput(next.bvid, explicit ?? next.page, next.shortUrl);
    }
    if (input.bvid.isEmpty) throw StateError('视频短链跳转次数过多');
    final query = {'bvid': input.bvid};
    Map d = const {};
    try {
      d = await api('/x/web-interface/view', query);
      if (d['bvid'] != input.bvid) throw StateError('返回的稿件与分享链接不一致');
    } on _BiliHttpError catch (e) {
      if (e.status < 500 || e.status > 599) rethrow;
    }
    final declared = d['videos'];
    var parts = _parts(d['pages']);
    if (parts.isEmpty || (declared is int && declared != parts.length)) {
      final cid = d['cid'], seconds = d['duration'];
      if (declared == 1 &&
          cid is int &&
          cid > 0 &&
          seconds is int &&
          seconds > 0) {
        parts = [VideoPart(1, cid, d['title']?.toString() ?? '', seconds)];
      } else {
        parts = _parts(await _data('/x/player/pagelist', query));
        if (declared is int && declared > 0 && parts.length != declared) {
          throw StateError('B 站返回的分 P 目录不完整');
        }
      }
    }
    if (parts.isEmpty) throw StateError('未取得该视频的分 P 目录');
    return VideoListing(
      input.bvid,
      d['title']?.toString() ?? input.bvid,
      parts,
      input.page,
      d['owner'] is Map ? d['owner']['name']?.toString() ?? '' : '',
    );
  }

  static List<VideoPart> _parts(dynamic rows) {
    if (rows is! List) return [];
    final parts = <VideoPart>[];
    final numbers = <int>{};
    for (final row in rows) {
      if (row is! Map) return [];
      final cid = row['cid'], page = row['page'], seconds = row['duration'];
      if (cid is! int ||
          cid <= 0 ||
          page is! int ||
          page <= 0 ||
          seconds is! int ||
          seconds <= 0 ||
          !numbers.add(page))
        return [];
      parts.add(VideoPart(page, cid, row['part']?.toString() ?? '', seconds));
    }
    return parts;
  }

  static List<String> urls(Map row) {
    final backups = row['backupUrl'] ?? row['backup_url'];
    return [
      for (final value in [
        row['baseUrl'] ?? row['base_url'] ?? row['url'],
        if (backups is List) ...backups,
      ])
        if (value is String && value.isNotEmpty)
          value.replaceFirst(RegExp(r'^http://'), 'https://'),
    ];
  }

  static int? _estimate(Map track, int seconds) {
    final rate = track['bandwidth'] as num?;
    return rate != null && rate > 0 && seconds > 0
        ? (rate * seconds / 8).ceil()
        : null;
  }

  Future<BiliTracks> tracks(
    String bv,
    VideoPart part, {
    bool html5 = false,
    bool audioOnly = false,
  }) async {
    final d = await api('/x/player/playurl', {
      'bvid': bv,
      'cid': '${part.cid}',
      'qn': '16',
      'fnval': html5 ? '0' : '16',
      if (html5) ...{
        'platform': 'html5',
        'high_quality': '1',
      } else
        'fnver': '0',
    });
    if (d['cid'] != null && d['cid'] != part.cid)
      throw StateError('媒体与所选分 P 不符');
    final ms = d['timelength'];
    final durationMs = ms is int && ms > 0 ? ms : null;
    final dash = d['dash'];
    if (!html5 && dash is Map) {
      List<Map> available(String key) =>
          (dash[key] as List? ?? const [])
              .whereType<Map>()
              .where((m) => urls(m).isNotEmpty)
              .toList()
            ..sort(
              (a, b) => ((a['bandwidth'] as num?) ?? 0).compareTo(
                (b['bandwidth'] as num?) ?? 0,
              ),
            );
      final audio = available('audio');
      if (audioOnly && audio.isNotEmpty) {
        return BiliTracks(
          const [],
          urls(audio.first),
          false,
          durationMs: durationMs,
          audioBytes: _estimate(audio.first, part.seconds),
        );
      }
      final videos = available('video');
      if (videos.isNotEmpty) {
        final video = videos.firstWhere(
          (v) => v['codecid'] == 7,
          orElse: () => videos.first,
        );
        return BiliTracks(
          urls(video),
          audio.isEmpty ? [] : urls(audio.first),
          false,
          durationMs: durationMs,
          videoBytes: _estimate(video, part.seconds),
          audioBytes: audio.isEmpty
              ? null
              : _estimate(audio.first, part.seconds),
        );
      }
    }
    final rows = d['durl'];
    if (rows is List &&
        rows.length == 1 &&
        rows.first is Map &&
        urls(rows.first).isNotEmpty) {
      return BiliTracks(
        urls(rows.first),
        [],
        true,
        durationMs: durationMs,
        videoBytes: (rows.first['size'] as num?)?.toInt(),
        estimated: false,
      );
    }
    throw BiliFormatUnavailable('当前分 P 未提供可完整解码的媒体轨');
  }

  Future<List<VideoSubtitle>> subtitles(String bv, VideoPart part) async {
    final d = await api('/x/player/v2', {'bvid': bv, 'cid': '${part.cid}'});
    if (d['cid'] != null && d['cid'] != part.cid) throw StateError('字幕分 P 不匹配');
    final rows = (d['subtitle']?['subtitles'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    bool chinese(Map row) =>
        (row['lan']?.toString().toLowerCase() ?? '').contains('zh');
    final seen = <Uri>{};
    for (final row in [
      ...rows.where(chinese),
      ...rows.where((r) => !chinese(r)),
    ]) {
      final address = row['subtitle_url']?.toString().trim() ?? '';
      if (address.isEmpty) continue;
      final path = Uri.tryParse(address);
      if (path == null) continue;
      final uri = Uri.parse('https://www.bilibili.com/').resolveUri(path);
      if (uri.scheme != 'https' ||
          !['hdslb.com', 'bilibili.com', 'bilivideo.com', 'bilivideo.cn'].any(
            (domain) => uri.host.endsWith('.$domain') || uri.host == domain,
          ) ||
          !seen.add(uri))
        continue;
      final response = await client.get(uri, headers: headers);
      if (response.statusCode != 200) continue;
      final dynamic data;
      try {
        data = jsonDecode(utf8.decode(response.bodyBytes));
      } on FormatException {
        continue;
      }
      if (data is! Map || data['body'] is! List) continue;
      final cues = [
        for (final e in (data['body'] as List).whereType<Map>())
          if (e['from'] is num &&
              e['to'] is num &&
              (e['to'] as num) > (e['from'] as num) &&
              e['content'] is String &&
              (e['content'] as String).trim().isNotEmpty)
            VideoSubtitle(
              (e['from'] as num).toDouble(),
              (e['to'] as num).toDouble(),
              e['content'],
              language: row['lan']?.toString() ?? '',
            ),
      ];
      if (cues.isNotEmpty) return cues;
    }
    return [];
  }
}
