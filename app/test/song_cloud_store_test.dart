import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/features/singing/song_cloud_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

const _repo = '/repos/catkiss62/little-whale-songs';
const _tag = 'little-whale-songs-v1';
const _token = 'fake-value-for-test';
final _bytes = utf8.encode('RIFF-data-whl1');
final _sha = sha256.convert(_bytes).toString();

class _Server extends http.BaseClient {
  final requests = <http.BaseRequest>[];
  final release = {'id': 9, 'tag_name': _tag, 'draft': false};
  final asset = <String, Object>{
    'id': 33,
    'state': 'uploaded',
    'digest': 'sha256:$_sha',
    'name': '$_sha.wav',
    'size': _bytes.length,
  };
  bool empty = false, published = true, uploaded = false;
  bool collision = false, private = true, corrupt = false, paginate = false;
  String? redirect;
  int? denied;
  Map<String, String> denialHeaders = const {};
  List<int>? received;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    final uri = request.url;
    final path = uri.path.replaceFirst(_repo, '');
    final body = await request.finalize().toBytes();
    http.StreamedResponse reply(int code, Object value) =>
        http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(value))), code);
    http.StreamedResponse binary() => http.StreamedResponse(
      Stream.value(corrupt ? _bytes.reversed.toList() : _bytes), 200,
    );
    if (denied != null) {
      return http.StreamedResponse(Stream.value(utf8.encode(_token)), denied!,
          headers: denialHeaders);
    }
    if (uri.host == 'release-assets.githubusercontent.com') return binary();
    if (uri.host == 'uploads.github.com') {
      received = body;
      uploaded = true;
      if (collision) return reply(422, {});
      return reply(201, asset);
    }
    switch (path) {
      case '':
        return reply(200, {
          'private': private,
          'visibility': private ? 'private' : 'public',
          'id': 1505878366,
          'full_name': 'catkiss62/little-whale-songs',
        });
      case '/releases/tags/$_tag':
        return published ? reply(200, release) : reply(404, {});
      case '/commits':
        return empty ? reply(409, {}) : reply(200, [{'sha': 'abc'}]);
      case '/contents/README.md':
        empty = false;
        return reply(201, {});
      case '/releases':
        if (request.method == 'GET') return reply(200, []);
        published = true;
        return reply(201, release);
      case '/releases/9/assets':
        if (paginate && uri.queryParameters['page'] == '1') {
          return reply(200, List.filled(100, {'name': 'unrelated.wav'}));
        }
        return reply(200, uploaded ? [asset] : []);
      case '/releases/assets/33':
        if (redirect == null) return binary();
        return http.StreamedResponse(
          const Stream.empty(), 302, headers: {'location': redirect!},
        );
      default:
        return reply(500, {});
    }
  }
}

void main() {
  late _Server server;
  late SongCloudStore store;
  late Directory directory;
  late File source, output;

  setUp(() async {
    server = _Server();
    store = SongCloudStore(_token, client: server);
    directory = await Directory.systemTemp.createTemp('cloud-store-test');
    source = await File('${directory.path}/local.wav').writeAsBytes(_bytes);
    output = File('${directory.path}/unique.tmp');
  });

  tearDown(() async {
    store.close();
    await directory.delete(recursive: true);
  });

  test('check is read-only, first upload initializes once and retries deduplicate', () async {
    server
      ..empty = true
      ..published = false;
    await store.check();
    expect(server.requests.every((r) => r.method == 'GET'), isTrue);
    await store.upload(_sha, source);
    await store.upload(_sha, source);
    expect(server.received, _bytes);
    final writes = server.requests.where((r) => r.method != 'GET');
    expect(writes.map((r) => r.url.path), [
      '$_repo/contents/README.md',
      '$_repo/releases',
      '$_repo/releases/9/assets',
    ]);
    expect(writes.last.url.queryParameters['name'], '$_sha.wav');
    expect(writes.last.contentLength, _bytes.length);
    expect(server.requests.every((r) => !r.followRedirects), isTrue);
    expect(server.requests.every((r) => r.headers['Authorization'] == 'Bearer $_token'), isTrue);
  });

  test('two devices can race, only a matching completed asset counts', () async {
    server.collision = true;
    await store.upload(_sha, source);
    expect(server.requests.last.method, 'GET');
    server.asset['state'] = 'starter';
    final rejected = throwsA(isA<SongCloudFailure>()
        .having((error) => error.invalidRecording, 'isolated asset error', isTrue));
    await expectLater(store.upload(_sha, source), rejected);
    await expectLater(store.download(_sha, output), rejected);
    expect(await output.exists(), isFalse);
    server.asset['state'] = 'uploaded';
    server.asset['digest'] = 'incorrect';
    await expectLater(store.upload(_sha, source), rejected);
    expect(server.requests.where((r) => r.method == 'POST'), hasLength(1));
    expect(server.requests.any((r) => r.method == 'DELETE'), isFalse);
  });

  test('paginated download accepts direct content and verifies exact bytes', () async {
    server
      ..uploaded = true
      ..paginate = true;
    await store.download(_sha, output);
    expect(await output.readAsBytes(), _bytes);
    expect(server.requests.last.headers['Accept'], 'application/octet-stream');
    await expectLater(store.download(_sha, output), throwsA(isA<SongCloudFailure>()));
    expect(await output.readAsBytes(), _bytes);
  });

  test('a signed redirect never receives the private bearer', () async {
    server
      ..uploaded = true
      ..redirect = 'https://release-assets.githubusercontent.com/file?sig=short';
    await store.download(_sha, output);
    expect(await output.readAsBytes(), _bytes);
    expect(server.requests.last.headers['Authorization'], isNull);
    expect(server.requests.last.followRedirects, isFalse);
    await output.delete();
    server.redirect = 'https://example.com/invalid';
    await expectLater(store.download(_sha, output), throwsA(isA<SongCloudFailure>()));
    expect(server.requests.last.url.host, 'api.github.com');
    expect(await output.exists(), isFalse);
  });

  test('missing or corrupted assets leave no partial file and cannot create a release', () async {
    await expectLater(
      store.download(_sha, output),
      throwsA(isA<SongCloudFailure>().having((e) => e.missing, 'missing', true)),
    );
    server
      ..uploaded = true
      ..corrupt = true;
    await expectLater(store.download(_sha, output), throwsA(isA<SongCloudFailure>()));
    expect(await output.exists(), isFalse);
    expect(server.requests.every((r) => r.method == 'GET'), isTrue);
  });

  test('connection hints distinguish repository selection, permissions and rate limits', () async {
    for (final (status, hint) in [
      (404, 'little-whale-songs'), (403, 'Contents'), (429, '请求频率'),
      (401, 'Token 无效'),
    ]) {
      server.denied = status;
      await expectLater(store.check(), throwsA(isA<SongCloudFailure>()
          .having((e) => e.message, 'hint', contains(hint))
          .having((e) => e.message, 'private', isNot(contains(_token)))));
    }
    server.denied = 403;
    for (final headers in [{'x-ratelimit-remaining': '0'}, {'retry-after': '60'}]) {
      server.denialHeaders = headers;
      await expectLater(store.check(), throwsA(isA<SongCloudFailure>()
          .having((e) => e.message, 'rate limit', contains('请求频率'))));
    }
  });

  test('private guard fails closed and remote errors never expose secrets', () async {
    server.private = false;
    await expectLater(store.upload(_sha, source), throwsA(isA<SongCloudFailure>()));
    expect(server.requests, hasLength(1));
    server.denied = 401;
    await expectLater(
      store.check(),
      throwsA(isA<SongCloudFailure>().having((e) => e.message, 'message', isNot(contains(_token)))),
    );
    store.close();
    await expectLater(store.check(), throwsA(isA<SongCloudFailure>()));
    expect(server.requests, hasLength(2));
  });
}
