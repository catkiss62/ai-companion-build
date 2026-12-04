part of 'song_source.dart';

const _neteaseHosts = {'music.163.com', 'y.music.163.com'};
const _biliHosts = {'bilibili.com', 'www.bilibili.com', 'm.bilibili.com'};

Uri _biliPage(String id, int part) => Uri.https(
  'www.bilibili.com',
  '/video/$id',
  part == 1 ? null : {'p': '$part'},
);

Uri _neteasePage(int id) => Uri.https('music.163.com', '/song', {'id': '$id'});

Uri? _songShareUri(Uri input) {
  if (!{'https', 'http'}.contains(input.scheme) ||
      input.userInfo.isNotEmpty ||
      input.hasPort) {
    return null;
  }
  final host = input.host.toLowerCase();
  if (host == 'b23.tv' || host == '163cn.tv') {
    if (!RegExp(r'^/[A-Za-z0-9_-]+/?$').hasMatch(input.path)) return null;
    final page = input.queryParameters['p'];
    if (host == 'b23.tv' && page != null && (int.tryParse(page) ?? 0) < 1) {
      return null;
    }
    return Uri.https(
      host,
      input.path,
      host == 'b23.tv' && page != null ? {'p': page} : null,
    );
  }
  if (_biliHosts.contains(host)) {
    final match = RegExp(
      r'^/video/(BV[0-9A-Za-z]{10})/?$',
    ).firstMatch(input.path);
    final part = int.tryParse(input.queryParameters['p'] ?? '1');
    if (match == null || part == null || part < 1) return null;
    return _biliPage(match.group(1)!, part);
  }
  if (!_neteaseHosts.contains(host)) return null;
  final location = input.fragment.startsWith('/')
      ? Uri.tryParse(input.fragment)
      : input;
  if (location == null) return null;
  final route = RegExp(
    r'^/(?:m/)?song(?:/([0-9]+))?/?$',
  ).firstMatch(location.path);
  if (route == null) return null;
  final key = location.queryParameters['id'] ?? route.group(1) ?? '';
  if (!RegExp(r'^[1-9][0-9]{0,15}$').hasMatch(key)) return null;
  return _neteasePage(int.parse(key));
}

String _normalizeShare(String pasted) {
  const invalid = FormatException('请粘贴网易云单曲、B 站投稿链接或 BV 号');
  if (pasted.length > 6000) throw invalid;
  final urls = RegExp(
    r'''https?://[^\s<>"'【】「」《》，。；！）]+''',
    caseSensitive: false,
  ).allMatches(pasted).toList();
  if (urls.isEmpty) {
    final ids = RegExp(
      r'(?<![a-zA-Z0-9_])BV[0-9A-Za-z]{10}(?![a-zA-Z0-9_])',
    ).allMatches(pasted).map((m) => m.group(0)!).toSet();
    if (ids.length == 1) return _biliPage(ids.single, 1).toString();
    throw invalid;
  }
  final found = <String>{};
  for (final m in urls) {
    final uri = Uri.tryParse(
      m.group(0)!.replaceFirst(RegExp(r'[)\].,!;]+$'), ''),
    );
    final page = uri == null ? null : _songShareUri(uri);
    if (page != null) found.add(page.toString());
  }
  if (found.length != 1) throw invalid;
  return found.single;
}

Future<Uri> _resolveSongLink(
  http.Client client,
  Uri start,
  void Function() check,
) async {
  var cursor = start;
  final isBili = cursor.host == 'b23.tv';
  final explicitPart = cursor.queryParameters['p'];
  for (
    var hop = 0;
    cursor.host == '163cn.tv' || cursor.host == 'b23.tv';
    hop++
  ) {
    check();
    if (hop == 4) throw const SongSourceException('分享短链跳转过多，请粘贴完整单曲或投稿链接。');
    final response = await client
        .send(http.Request('GET', cursor)..followRedirects = false)
        .timeout(SongSource._timeout);
    final location = response.headers['location'];
    await response.stream.listen((_) {}).cancel();
    if (response.statusCode < 300 ||
        response.statusCode >= 400 ||
        location == null) {
      throw const SongSourceException('未能展开分享短链，请粘贴完整单曲或投稿链接。');
    }
    final resolved = _songShareUri(cursor.resolve(location));
    if (resolved == null ||
        isBili !=
            (resolved.host == 'b23.tv' || _biliHosts.contains(resolved.host))) {
      throw const SongSourceException('短链没有指向同平台的单曲或投稿，请检查分享链接。');
    }
    cursor = resolved;
  }
  if (isBili &&
      explicitPart != null &&
      !cursor.queryParameters.containsKey('p')) {
    cursor = cursor.replace(queryParameters: {'p': explicitPart});
  }
  return cursor;
}
