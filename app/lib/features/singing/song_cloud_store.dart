import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Only fixed messages may reach UI/diagnostics. Never include request headers,
/// signed URLs, exception text or remote response bodies.
class SongCloudFailure implements Exception {
  const SongCloudFailure(this.message, {
    this.missing = false,
    this.invalidRecording = false,
  });
  final String message;
  final bool missing;
  // Only errors confined to one asset may be skipped by a batch.
  final bool invalidRecording;

  @override
  String toString() => message;
}

class _WaveRequest extends http.BaseRequest {
  _WaveRequest(Uri url, this.file, int bytes) : super('POST', url) {
    contentLength = bytes;
    headers['Content-Type'] = 'audio/wav';
  }

  final File file;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(file.openRead());
  }
}

/// One instance per operation/batch. The archive key is the SHA-256 of the
/// original file (including whl1), never a local path, song title or signed URL.
class SongCloudStore {
  SongCloudStore(String token, {http.Client? client})
    : _token = token.trim(),
      _client = client ??
          IOClient(HttpClient()..connectionTimeout = const Duration(seconds: 15));

  static const _repo = 'catkiss62/little-whale-songs';
  static const _root = '/repos/$_repo';
  static const _tag = 'little-whale-songs-v1';
  static const _binary = 'application/octet-stream';
  static const _wait = Duration(seconds: 30);
  static const _missing = SongCloudFailure('云端没有对应的歌曲', missing: true);
  static const _invalid = SongCloudFailure(
    '云端歌曲不完整或校验不一致，未覆盖任何文件',
    invalidRecording: true,
  );
  static const _network = SongCloudFailure('连接 GitHub 失败，请检查网络或 VPN');
  final String _token;
  final http.Client _client;
  bool _closed = false;

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close();
  }

  Future<void> _guard(Future<void> Function() action) async {
    try {
      if (_closed) throw const SongCloudFailure('传输已取消');
      if (_token.isEmpty || _token.contains(RegExp(r'[^!-~]'))) {
        throw const SongCloudFailure('请检查 GitHub Token');
      }
      await action();
    } on SongCloudFailure {
      rethrow;
    } on FileSystemException {
      throw const SongCloudFailure('歌曲文件读写失败，请检查存储空间');
    } catch (_) {
      throw _network;
    }
  }

  Future<http.StreamedResponse> _send(
    http.BaseRequest request, {
    bool signed = false,
    bool binary = false,
  }) {
    if (_closed) throw const SongCloudFailure('传输已取消');
    final uri = request.url;
    request.followRedirects = false;
    if (!signed) {
      if (uri.scheme != 'https' ||
          !const {'api.github.com', 'uploads.github.com'}.contains(uri.host) ||
          !uri.path.startsWith(_root)) {
        throw const SongCloudFailure('歌曲仓库地址无效');
      }
      request.headers['Authorization'] = 'Bearer $_token';
      request.headers['Accept'] = binary ? _binary : 'application/vnd.github+json';
    }
    request.headers['User-Agent'] = 'Little-Whale-Songs';
    return _client.send(request).timeout(
      request is _WaveRequest ? const Duration(minutes: 8) : _wait,
      onTimeout: () {
        close();
        throw _network;
      },
    );
  }

  Never _fail(http.StreamedResponse response) {
    final status = response.statusCode;
    if (status == 401) throw const SongCloudFailure('GitHub Token 无效或已过期');
    if (status == 429 || (status == 403 &&
        (response.headers['x-ratelimit-remaining'] == '0' ||
         response.headers.containsKey('retry-after')))) {
      throw const SongCloudFailure('GitHub 暂时限制了请求频率，请稍后再试');
    }
    if (status == 404) {
      throw const SongCloudFailure('找不到歌曲仓库或资源（404），请确认 Token 已授权 little-whale-songs');
    }
    if (status == 403) {
      throw const SongCloudFailure('GitHub 拒绝访问（403），请检查歌曲仓库的 Contents 读写权限或稍后重试');
    }
    if (status >= 500) throw _network;
    throw const SongCloudFailure('GitHub 未接受请求，请检查歌曲仓库和 Token 权限');
  }

  Future<Object?> _json(
    String path, {
    String method = 'GET',
    Map<String, Object>? body,
    Set<int> allow = const {},
    _WaveRequest? wave,
  }) async {
    final request = http.Request(method, Uri.parse('https://api.github.com$_root$path'));
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final response = await _send(wave ?? request);
    final status = response.statusCode;
    if (status != 200 && status != 201) {
      await response.stream.timeout(_wait).drain<void>();
      if (allow.contains(status)) return null;
      _fail(response);
    }
    return jsonDecode(await response.stream.timeout(_wait).transform(utf8.decoder).join());
  }

  Future<void> _private() async {
    final data = await _json('') as Map;
    if (data['id'] != 1505878366 ||
        data['full_name'] != _repo ||
        data['private'] != true ||
        data['visibility'] != 'private') {
      throw const SongCloudFailure('请确认歌曲仓库仍是原来的私有仓库');
    }
  }

  /// Read-only even on a repository with no commits yet.
  Future<void> check() => _guard(() async {
    await _private();
    await _json('/releases?per_page=1');
  });

  Future<int> _release({required bool create}) async {
    await _private();
    const path = '/releases/tags/$_tag';
    var data = await _json(path, allow: const {404});
    if (data == null) {
      if (!create) throw _missing;
      // A tag needs a commit. Contents without a sha can only create,
      // never replace. A second phone can win either creation race.
      const commits = '/commits?per_page=1';
      if (await _json(commits, allow: const {409}) == null) {
        await _json(
          '/contents/README.md',
          method: 'PUT',
          body: {
            'message': 'Initialize private song archive',
            'content': base64Encode(utf8.encode('# Little Whale Songs\n')),
          },
          allow: const {409, 422},
        );
        await _json(commits);
      }
      data = await _json(
        '/releases',
        method: 'POST',
        body: const {'tag_name': _tag, 'name': 'Little Whale Songs', 'draft': false},
        allow: const {422},
      ) ?? await _json(path);
    }
    if (data is! Map || data['tag_name'] != _tag || data['draft'] != false) {
      throw const SongCloudFailure('歌曲备份版本不匹配');
    }
    return data['id'] as int;
  }

  static void _validateDigest(String digest) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) throw _invalid;
  }

  static void _validateAsset(Map asset, String digest, [int? size]) {
    final length = asset['size'];
    if (asset['name'] != '$digest.wav' ||
        asset['state'] != 'uploaded' ||
        asset['digest'] != 'sha256:$digest' ||
        asset['id'] is! int ||
        length is! int ||
        length <= 0 ||
        length > 256 * 1024 * 1024 ||
        (size != null && length != size)) {
      throw _invalid;
    }
  }

  Future<Map?> _find(int release, String digest) async {
    for (var page = 1; ; page++) {
      final assets = await _json(
        '/releases/$release/assets?per_page=100&page=$page',
      ) as List;
      for (final asset in assets.whereType<Map>()) {
        if (asset['name'] == '$digest.wav') return asset;
      }
      if (assets.length < 100) return null;
    }
  }

  Future<void> upload(String digest, File source) => _guard(() async {
    _validateDigest(digest);
    final length = await source.length();
    if (length <= 0 || length > 256 * 1024 * 1024) throw _invalid;
    final release = await _release(create: true);
    final existing = await _find(release, digest);
    if (existing != null) {
      _validateAsset(existing, digest, length);
      return;
    }
    final uri = Uri.https('uploads.github.com', '$_root/releases/$release/assets', {
      'name': '$digest.wav',
    });
    final result = await _json(
      '',
      wave: _WaveRequest(uri, source, length),
      allow: const {422},
    );
    // A concurrent upload may have finished after listing. Never overwrite
    // or delete an existing object, including a failed "starter" upload.
    final asset = result ?? await _find(release, digest);
    if (asset is! Map) throw _invalid;
    _validateAsset(asset, digest, length);
  });

  Future<http.StreamedResponse> _openAsset(int id) async {
    var response = await _send(
      http.Request('GET', Uri.https('api.github.com', '$_root/releases/assets/$id')),
      binary: true,
    );
    if (response.statusCode == 302) {
      await response.stream.timeout(_wait).drain<void>();
      final uri = Uri.tryParse(response.headers['location'] ?? '');
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          uri.port != 443 ||
          !uri.host.endsWith('.githubusercontent.com')) {
        throw const SongCloudFailure('歌曲下载地址异常');
      }
      response = await _send(http.Request('GET', uri), signed: true);
    }
    if (response.statusCode != 200) {
      await response.stream.timeout(_wait).drain<void>();
      if (response.statusCode == 404) throw _missing;
      _fail(response);
    }
    return response;
  }

  /// Destination must be a fresh staging path. The caller validates WAV
  /// structure and recording ownership before promoting it to local playback.
  Future<void> download(String digest, File destination) => _guard(() async {
    _validateDigest(digest);
    final release = await _release(create: false);
    final asset = await _find(release, digest);
    if (asset == null) throw _missing;
    _validateAsset(asset, digest);
    await destination.create(exclusive: true);
    var complete = false;
    try {
      final response = await _openAsset(asset['id'] as int);
      final length = asset['size'] as int;
      var received = 0;
      await response.stream.timeout(_wait).map((bytes) {
        received += bytes.length;
        if (_closed || received > length) throw _invalid;
        return bytes;
      }).pipe(destination.openWrite());
      if (_closed || received != length ||
          (await sha256.bind(destination.openRead()).first).toString() != digest) {
        throw _invalid;
      }
      complete = true;
    } finally {
      if (!complete && await destination.exists()) await destination.delete();
    }
  });
}
