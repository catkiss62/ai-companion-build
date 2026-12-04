import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'song_source.dart';

class SongChorusSource {
  SongChorusSource({http.Client Function()? clientFactory})
    : _clientFactory = clientFactory ?? http.Client.new;

  final http.Client Function() _clientFactory;

  Future<({int startMs, int endMs})?> resolveChorus(
    SongRecording track, {
    required bool Function() isCancelled,
  }) async {
    const cancelled = SongSourceException('已取消查找副歌');
    if (isCancelled()) throw cancelled;
    final duration = track.durationMs;
    final id = _recordingId(track);
    if (id == null || duration == null || duration <= 0) return null;

    final client = _clientFactory();
    final stop = Completer<Never>();
    final cancelTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!stop.isCompleted && isCancelled()) stop.completeError(cancelled);
    });
    try {
      final range = await Future.any([
        _lookup(client, id, duration),
        stop.future,
      ]).timeout(const Duration(seconds: 8));
      if (isCancelled()) throw cancelled;
      return range;
    } on SongSourceException {
      rethrow;
    } on Exception {
      if (isCancelled()) throw cancelled;
      return null;
    } finally {
      cancelTimer.cancel();
      client.close();
    }
  }

  // The playback adapter records this canonical page for the exact downloaded
  // master. Other providers and alternate recordings have different timelines.
  static int? _recordingId(SongRecording track) {
    if (track.isPreview || track.provider != '网易云音乐') return null;
    final match = RegExp(
      r'^https://music\.163\.com/song\?id=([1-9][0-9]{0,15})$',
    ).firstMatch(track.pageUrl);
    return match == null ? null : int.tryParse(match[1]!);
  }

  static Future<({int startMs, int endMs})?> _lookup(
    http.Client client,
    int id,
    int duration,
  ) async {
    final uri = Uri.https('music.163.com', '/api/song/chorus', {
      'ids': jsonEncode([id]),
    });
    final request = http.Request('GET', uri)
      ..followRedirects = false
      ..headers['Referer'] = 'https://music.163.com/';
    final response = await client.send(request);
    const maxBytes = 64 * 1024;
    if (response.statusCode != 200 ||
        (response.contentLength ?? 0) > maxBytes) {
      await response.stream.listen((_) {}).cancel();
      return null;
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > maxBytes) return null;
      bytes.add(chunk);
    }
    final body = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (body is! Map || body['code'] != 200) return null;

    // Providers may repeat the same list under both keys or mark multiple
    // refrains. Keep one whole interval, in chronological order.
    ({int startMs, int endMs})? first;
    for (final key in ['chorus', 'data']) {
      final rows = body[key];
      if (rows is! List) continue;
      for (final row in rows) {
        if (row is! Map || row['id'] != id) continue;
        final start = row['startTime'], end = row['endTime'];
        if (start is! int || end is! int || start < 0 || end > duration) {
          continue;
        }
        final length = end - start;
        // Protect against point markers, seconds misread as milliseconds,
        // and metadata describing essentially the full song.
        if (length < 3000 || length > 120000 || duration - length < 1000) {
          continue;
        }
        if (first == null ||
            start < first.startMs ||
            start == first.startMs && end < first.endMs) {
          first = (startMs: start, endMs: end);
        }
      }
    }
    return first;
  }
}
