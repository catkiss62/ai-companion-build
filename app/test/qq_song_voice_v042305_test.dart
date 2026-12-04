import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ai_companion_localfirst/integrations/qq_private/qq_song_voice.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qq_private_bridge/qq_private_bridge.dart';

Uint8List _wave(int frames, {int channels = 2, int hz = 300}) {
  final samples = Uint8List(44 + frames * channels * 2);
  for (final tag in {0: 'RIFF', 8: 'WAVE', 12: 'fmt ', 36: 'data'}.entries) {
    samples.setAll(tag.key, ascii.encode(tag.value));
  }
  final d = ByteData.sublistView(samples);
  void u32(int p, int v) => d.setUint32(p, v, Endian.little);
  void u16(int p, int v) => d.setUint16(p, v, Endian.little);
  u32(4, samples.length - 8);
  u32(16, 16);
  u16(20, 1);
  u16(22, channels);
  u32(24, 44100);
  u32(28, 44100 * channels * 2);
  u16(32, channels * 2);
  u16(34, 16);
  u32(40, samples.length - 44);
  for (int f = 0; f < frames; f++) {
    final a = (math.sin(2 * math.pi * hz * f / 44100) * 12000).round();
    for (int c = 0; c < channels; c++) {
      d.setInt16(
        44 + (f * channels + c) * 2,
        c == 0 ? a : a ~/ 2,
        Endian.little,
      );
    }
  }
  return samples;
}

class _DirectHttp extends HttpOverrides {}

class _LocalClient implements HttpClient {
  _LocalClient(this.base);
  final Uri base;
  final real = _DirectHttp().createHttpClient(null);
  @override
  Future<HttpClientRequest> openUrl(String verb, Uri url) => real.openUrl(
    verb,
    url.host == 'media.cos.myqcloud.com' ? base.resolve('/part') : url,
  );
  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('PUT', url);
  @override
  void close({bool force = false}) => real.close(force: force);
  @override
  dynamic noSuchMethod(Invocation call) => super.noSuchMethod(call);
}

void main() {
  late Directory dir;
  late File song;
  setUp(() {
    dir = Directory.systemTemp.createTempSync();
    song = File('${dir.path}/song.wav');
  });
  tearDown(() => dir.deleteSync(recursive: true));
  test(
    'complete waveform survives original, folded and decimated delivery budgets',
    () {
      const frames = 65539;
      final original = _wave(frames);
      song.writeAsBytesSync(original);
      expect(QqSongWave.read(song), original);
      for (final divider in [1, 2, 4]) {
        final count = (frames + divider - 1) ~/ divider;
        final r = QqSongWave.read(song, budget: 44 + count * 2);
        final d = ByteData.sublistView(r);
        expect(r.length, 44 + count * 2);
        expect(d.getUint16(22, Endian.little), 1);
        expect(d.getUint32(24, Endian.little), 44100 ~/ divider);
        expect(d.getUint32(40, Endian.little), count * 2);
        final input = ByteData.sublistView(original);
        for (final f in [
          300,
          32760 ~/ divider,
          32768 ~/ divider,
          count - 200,
        ]) {
          final expected =
              (input.getInt16(44 + f * divider * 4, Endian.little) +
                  input.getInt16(46 + f * divider * 4, Endian.little)) ~/
              2;
          expect(d.getInt16(44 + f * 2, Endian.little), closeTo(expected, 40));
        }
      }
      expect(
        () => QqSongWave.read(song, budget: 200),
        throwsA(
          isA<QqApiException>().having(
            (e) => e.code,
            'size',
            'song_voice_too_large',
          ),
        ),
      );
      song.writeAsBytesSync(original.sublist(0, original.length - 2));
      expect(
        () => QqSongWave.read(song),
        throwsA(
          isA<QqApiException>().having(
            (e) => e.code,
            'damaged',
            'song_audio_invalid',
          ),
        ),
      );
    },
  );

  for (final outcome in ['ok', 'missing', 'reject', 'expired', 'noanchor']) {
    test('official multipart and passive message/$outcome', () async {
      final bytes = _wave(120);
      song.writeAsBytesSync(bytes);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = Uri.parse('http://127.0.0.1:${server.port}');
      var uploaded = false, announced = false, posts = 0, requests = 0;
      final errors = <Object>[];
      server.listen((req) async {
        try {
          requests++;
          final payload = await req.fold<List<int>>(
            [],
            (sum, b) => sum..addAll(b),
          );
          final path = req.uri.path;
          Object result = {};
          if (path == '/app/getAppAccessToken') {
            result = {'access_token': 'stub', 'expires_in': 600};
          } else if (path == '/v2/groups/group/upload_prepare') {
            final p = jsonDecode(utf8.decode(payload));
            expect(p['file_type'], 3);
            expect(p['file_size'], bytes.length);
            result = {
              'upload_id': 'up',
              'block_size': bytes.length,
              'parts': [
                {
                  'index': 1,
                  'presigned_url': 'https://media.cos.myqcloud.com/part',
                },
              ],
            };
          } else if (path == '/part') {
            expect(req.method, 'PUT');
            expect(payload, bytes);
          } else if (path == '/v2/groups/group/upload_part_finish') {
            expect(jsonDecode(utf8.decode(payload))['part_index'], 1);
          } else if (path == '/v2/groups/group/files') {
            uploaded = true;
            result = {'file_info': 'file-info', 'ttl': 120};
          } else if (path == '/v2/groups/group/messages') {
            posts++;
            expect(announced, true);
            final p = jsonDecode(utf8.decode(payload));
            expect(p['msg_type'], 7);
            expect(p['msg_id'], 'anchor');
            expect(p['msg_seq'], 4);
            expect(p['media'], {'file_info': 'file-info'});
            if (outcome == 'reject') {
              req.response.statusCode = 403;
            }
            if (outcome == 'ok') {
              result = {'id': 'delivered'};
            }
          } else {
            throw StateError('unexpected $path');
          }
          req.response.write(jsonEncode(result));
        } catch (e) {
          errors.add(e);
          req.response.statusCode = 500;
        }
        await req.response.close();
      });
      final api = QqApi(
        appId: 'a',
        secret: 'b',
        apiBase: '$base',
        tokenBase: '$base',
        client: _LocalClient(base),
      );
      try {
        final task = QqSongVoice(api).send(
          groupId: 'group',
          messageId: outcome == 'noanchor' ? '' : 'anchor',
          sequence: 4,
          recording: song,
          current: () async => outcome != 'expired' || !uploaded,
          beforeSend: () async {
            expect(uploaded, true);
            announced = true;
          },
        );
        if (outcome == 'ok') {
          expect((await task).id, 'delivered');
        } else {
          await expectLater(
            task,
            throwsA(
              isA<QqApiException>().having(
                (e) => e.uncertain,
                'uncertain',
                outcome == 'missing',
              ),
            ),
          );
        }
        expect(posts, ['expired', 'noanchor'].contains(outcome) ? 0 : 1);
        expect(errors, isEmpty);
        if (outcome == 'noanchor') expect(requests, 0);
      } finally {
        api.close();
        await server.close(force: true);
      }
    });
  }
}
