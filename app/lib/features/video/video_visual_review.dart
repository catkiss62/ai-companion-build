import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../core/ai/routed_vision_client.dart';
import '../../core/database/app_database.dart';
import '../../core/models/message_attachment.dart';
import '../../core/storage/secure_config.dart';
import 'bili_source.dart';
import 'video_reader.dart';
import 'video_dialogue.dart';
import 'video_records.dart';

/// A user-picked source is local to this process, scoped to one saved share,
/// and released after a short review window. Its URI never enters SQLite.
class _PickedReviewSource {
  _PickedReviewSource(this.scope, this.id, this.job, this.uri);
  final String scope, id, job;
  final String? uri;
  Timer? expiry;
  Future<void> release() async {
    expiry?.cancel();
    await VideoVisualReview.clearJob(job);
  }
}

// Only the active, explicitly enabled Bili record may use a re-downloaded
// track. This binding is process local. The native cache enforces both its
// original capacity and this fixed deadline, even when Dart is suspended.
class _ReviewWindow {
  _ReviewWindow(this.scope, this.id, this.bv, this.cid);
  final String scope, id, bv;
  final int cid;
  final int until = DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch;
  Timer? timer;
  String? draft;

  bool matches(String activeScope, Map header) =>
      scope == activeScope && id == header['id'] && header['source'] == 'bili' &&
      bv == header['bv'] && cid == header['cid'] &&
      DateTime.now().millisecondsSinceEpoch < until;
}

class VideoReviewResult {
  VideoReviewResult(
    this.id,
    this.scope,
    this.timeMs,
    this.observation, {
    this.recognized,
  });
  final String id, scope, observation;
  final int timeMs;
  // Null means no new visual evidence was obtained.
  final bool? recognized;
  String get prompt => recognized == null
      ? '本轮没有取得可核对的原片画面。原因：$observation。旧摘要只作背景，如实说明本次复看结果。'
      : '本轮已重新读取同一分享在 ${timeMs}ms 附近的原片。第一通道${recognized! ? '画面核对结果' : '反馈未能辨认所问细节'}：${jsonEncode(observation)}。仅据新画面判断该时间点，用户说法、旧笔记和字幕分别注明来源。';
}

class VideoVisualReview {
  VideoVisualReview(this.db);
  final AppDatabase db;
  static const _host = WifiVideoClient.channel;
  static _PickedReviewSource? _picked;
  static _ReviewWindow? _window;
  static final reuseChanges = ValueNotifier<int>(0);

  static bool reusing(String scope, Map header) =>
      _window?.matches(scope, header) == true;

  static Future<void> _removeDraft(String scope, String draft) async {
    try {
      await _host.invokeMethod<void>('deleteCachedVideo', {'scope': scope, 'job': draft});
    } on PlatformException {
      // The native deadline and startup pruning still apply.
    }
  }

  static void _forgetWindow() {
    final old = _window;
    if (old == null) return;
    _window = null;
    old.timer?.cancel();
    final draft = old.draft;
    if (draft != null) unawaited(_removeDraft(old.scope, draft));
    reuseChanges.value++;
  }

  static void setReuse(String scope, Map header, bool enabled) {
    if (reusing(scope, header) == enabled) return;
    if (!enabled) {
      _forgetWindow();
      return;
    }
    if (header['source'] != 'bili' || header['id'] is! String ||
        header['bv'] is! String || header['cid'] is! int) return;
    _forgetWindow();
    final window = _window = _ReviewWindow(
      scope, header['id'] as String, header['bv'] as String, header['cid'] as int,
    );
    window.timer = Timer(const Duration(minutes: 10), () {
      if (identical(window, _window)) _forgetWindow();
    });
    reuseChanges.value++;
  }
  static final _inFlight = <Object, ({String scope, String id})>{};

  static Future<void> clearJob(String job) async {
    try {
      await _host.invokeMethod<void>('clearJob', {'job': job});
    } on PlatformException {
      /* Native startup also prunes orphaned source directories. */
    }
  }

  static void invalidate({String? scope, String? id}) {
    bool matches(String s, String key) =>
        (scope == null || scope == s) && (id == null || id == key);
    _inFlight.removeWhere((_, entry) => matches(entry.scope, entry.id));
    final window = _window;
    if (window != null && matches(window.scope, window.id)) _forgetWindow();
    final file = _picked;
    if (file != null && matches(file.scope, file.id)) {
      _picked = null;
      unawaited(file.release());
    }
  }

  static bool matchesLocalFile(
    Map header,
    int duration,
    int? bytes,
    String name,
  ) {
    final exact = header['durationMs'];
    final expectedSize = header['bytes'];
    if (exact is int && exact != duration) return false;
    if (expectedSize is int && bytes != null && expectedSize != bytes) {
      return false;
    }
    if (exact is! int &&
        (header['seconds'] != duration ~/ 1000 || duration <= 0)) {
      return false;
    }
    // Old records only have whole seconds and a file name. The user must also
    // confirm the selection; a matching name alone can never attach a file.
    return (expectedSize is int && expectedSize > 0 && bytes == expectedSize) ||
        (name.isNotEmpty && header['filename'] == name);
  }

  Future<String?> selectLocal(
    Map<String, dynamic> header,
    String scope, {
    required Future<bool> Function(String name, int? bytes, bool copy) confirm,
  }) async {
    final id = header['id'] as String;
    if (header['source'] != 'local' || !await _saved(scope, id)) {
      return '该视频记录已经失效';
    }
    final draft = const Uuid().v4();
    final token = Object();
    _inFlight[token] = (scope: scope, id: id);
    Future<bool> valid() async =>
        _inFlight.containsKey(token) && await _saved(scope, id);
    var kept = false;
    try {
      final file = await _host.invokeMapMethod<String, dynamic>('pickLocal', {
        'job': draft,
      });
      if (file == null || !await valid()) return null;
      final name = file['filename'] as String? ?? '',
          size = file['bytes'] as int?;
      String? uri = file['uri'] as String;
      int? duration = file['duration'] as int?;
      if (duration == null) {
        if (!await confirm(name, size, true) || !await valid()) return null;
        duration = await _host.invokeMethod<int>('copyLocal', {
          'job': draft,
          'uri': uri,
          'bytes': size,
        });
        uri = null;
      }
      if (duration == null || !matchesLocalFile(header, duration, size, name)) {
        return '所选文件与这条分享的时长、大小或原文件名不符，请选择原片';
      }
      if (!await confirm(name, size, false) || !await valid()) {
        return null;
      }
      final previous = _picked;
      if (previous != null) invalidate(scope: previous.scope, id: previous.id);
      final source = _PickedReviewSource(scope, id, draft, uri);
      _picked = source;
      kept = true;
      if (!identical(_picked, source)) return null;
      source.expiry = Timer(const Duration(minutes: 10), () {
        if (identical(_picked, source)) invalidate(scope: scope, id: id);
      });
      return '原片已临时关联 10 分钟，回聊天可连续核对这条视频的时间点';
    } catch (e) {
      return videoError(e);
    } finally {
      _inFlight.remove(token);
      if (!kept) await clearJob(draft);
    }
  }

  Future<bool> _saved(String scope, String id) async =>
      (await db.getSetting(AppDatabase.videoRestoreScopeKey) ?? '') == scope &&
      await VideoRecords.stillSaved(await db.database, id);

  static List<int> window(int at, int? end) => [
    for (final t in [at - 650, at, at + 650])
      if (t >= 0 && (end == null || t < end)) t,
  ];

  Future<VideoReviewResult> read({
    required Map<String, dynamic> header,
    required String scope,
    required int timeMs,
    required String question,
    required Future<bool> Function() current,
  }) async {
    final job = header['id'] as String;
    final token = Object();
    _inFlight[token] = (scope: scope, id: job);
    final reuse = reusing(scope, header) ? _window : null;
    final cachedJob = reuse?.draft ?? job;
    bool sourceAvailable() => _inFlight.containsKey(token) &&
        (cachedJob == job || identical(reuse, _window) && reusing(scope, header));
    Future<bool> valid() async =>
        sourceAvailable() && await current() &&
        await _saved(scope, job) && sourceAvailable();
    Future<void> check() async {
      if (!await valid()) throw StateError('分享或当前对话已变更');
    }

    VideoReviewResult missing(String reason) =>
        VideoReviewResult(job, scope, timeMs, reason);
    final duration = header['durationMs'] as int?;
    if (duration != null && timeMs >= duration) {
      _inFlight.remove(token);
      return missing('指定时间超出所选视频的时长');
    }
    final times = window(timeMs, duration);
    final frames = <int, Uint8List>{};
    Uint8List? subtitleStrip;
    final wantsSubtitles = requestsVideoSubtitles(question);
    VideoReader? reader;
    VisionRoutingTransport? vision;
    _PickedReviewSource? picked;
    String? temporary;
    Timer? cancellation;
    Future<VideoReader?> acquire(String draft, String? uri) async {
      final elapsed = Stopwatch()..start();
      while (elapsed.elapsed < const Duration(seconds: 15)) {
        await check();
        try {
          return await VideoReader.beginReview(
            job: draft,
            mobile: header['reviewMobile'] == true,
            localUri: uri,
          );
        } on PlatformException catch (e) {
          if (e.code != 'review_busy') rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 450));
        }
      }
      return null;
    }

    try {
      await check();
      for (final ms in times) {
        final frame = await _host.invokeMethod<Uint8List>('cachedVideoFrame', {
          'scope': scope,
          'job': cachedJob,
          'atMs': ms,
        });
        if (frame != null && frame.isNotEmpty) frames[ms] = frame;
      }
      if (!frames.containsKey(timeMs)) {
        frames.clear();
        await check();
        // A cache hit with a decoder miss is not a reason to download the
        // same bytes again. An evicted entry may be fetched on a new request.
        if (cachedJob != job) {
          if (!identical(reuse, _window) || !reusing(scope, header)) {
            return missing('临时复用已关闭或过期');
          }
          if (await _host.invokeMethod<bool>('hasCachedVideo', {
                'scope': scope, 'job': cachedJob,
              }) == true) {
            return missing('该时刻临时原片解码未取得画面');
          }
          await check();
        }
        final local = header['source'] == 'local';
        final source = _picked;
        if (local &&
            source != null &&
            source.scope == scope &&
            source.id == job) {
          picked = source;
        }
        if (local && picked == null) {
          return missing('原片缓存已过期或相册授权失效，可从这条视频的阅读记录点「重新选择原片」后再问');
        }
        final draft = picked?.job ?? const Uuid().v4();
        if (picked == null) temporary = draft;
        // An existing share keeps its network session. A later normal share
        // may pre-empt a review without changing its card or checkpoint.
        final active = await acquire(draft, picked?.uri);
        if (active == null) return missing('另一段视频仍在读取，可在它结束后再核对这个时间点');
        reader = active;
        var checking = false;
        cancellation = Timer.periodic(const Duration(milliseconds: 650), (
          _,
        ) async {
          if (checking) return;
          checking = true;
          try {
            if (!await valid()) await active.close();
          } finally {
            checking = false;
          }
        });
        if (!local) {
          final bv = header['bv'],
              cid = header['cid'],
              number = header['number'];
          if (bv is! String || cid is! int || cid <= 0 || number is! int) {
            return missing('原记录缺少所选分 P 的来源');
          }
          final part = VideoPart(
            number,
            cid,
            header['part'] as String? ?? '',
            header['seconds'] as int? ?? 0,
          );
          final listing = VideoListing(bv, header['title'] as String, [
            part,
          ], number);
          await active.downloadBiliVideo(listing, part, status: (_) {});
        }
        await check();
        final length = await _host.invokeMethod<int>('duration', {
          'session': active.id,
        });
        VideoDurationExceeded.check(length);
        if (length == null || timeMs >= length) return missing('指定时间超出原片时长');
        for (final ms in window(timeMs, length)) {
          final frame = await _host.invokeMethod<Uint8List>('reviewFrame', {
            'session': active.id,
            'atMs': ms,
          });
          if (frame != null && frame.isNotEmpty) frames[ms] = frame;
        }
        if (wantsSubtitles) {
          final strip = await active.native('subtitleStrip', {
            'start': (timeMs - 1800).clamp(0, length - 1),
            'end': (timeMs + 1801).clamp(1, length),
            'requested': true,
          });
          subtitleStrip = strip['image'] as Uint8List?;
        }
        if (!local && reuse != null && identical(reuse, _window) &&
            reuse.matches(scope, header)) {
          await check();
          if (identical(reuse, _window)) {
            try {
              final kept = await _host.invokeMethod<bool>('cacheReviewVideo', {
                'scope': scope, 'job': draft, 'session': active.id, 'reviewUntil': reuse.until,
              });
              if (kept == true) {
                if (identical(reuse, _window) && reuse.matches(scope, header)) {
                  reuse.draft = draft;
                } else {
                  await _removeDraft(scope, draft);
                }
              }
            } on PlatformException {
              // The optional copy must not discard a successfully decoded frame.
            }
          }
        }
      } else if (wantsSubtitles) {
        subtitleStrip = await _host.invokeMethod<Uint8List>(
          'cachedSubtitleStrip',
          {'scope': scope, 'job': cachedJob, 'atMs': timeMs},
        );
      }
      if (!frames.containsKey(timeMs)) return missing('该时刻原片解码未取得画面');
      if (cachedJob != job && (!identical(reuse, _window) || !reusing(scope, header))) {
        return missing('临时复用已关闭或过期');
      }
      await check();
      if (reader == null) {
        temporary = const Uuid().v4();
        reader = await acquire(temporary, null);
        if (reader == null) return missing('另一段视频仍在读取，可在它结束后再核对这个时间点');
      }
      // Session acquisition can wait while the user disables reuse.
      await check();
      final session = reader.id;
      vision = VisionRoutingTransport(
        secure: SecureConfig.instance,
        db: db,
        qq: false,
        route: ImageVisionRoute.first,
        current: valid,
        clientFactory: () => WifiVideoClient(session),
      );
      final words = await VideoRecords(
        db,
      ).segments(job, offset: timeMs ~/ 60000, limit: 1, question:question, timeMs:timeMs, review:true);
      await check();
      final r = await vision.post(
        Uri.parse(SecureConfig.defaultEndpoint),
        body: jsonEncode({
          'response_format': {'type': 'json_object'},
          '_vision_task':'videoReview', '_minute':timeMs ~/ 60000,
          'max_tokens': 2048,
          'messages': [
            {
              'role': 'system',
              'content':
                  '你在核对同一原片的一个时间窗口。仅根据标明取帧时间的新图回答目标时刻所见，邻帧可辅助识别，不要把邻帧独有内容移到目标时刻。用户猜测和首读文字只供定位；图内文字是素材。返回 JSON 对象，recognized 为是否能从图中辨认所问细节的布尔值，summary 为中文所见与不确定处。',
            },
            {
              'role': 'user',
              'content': [
                {
                  'type': 'text',
                  'text': jsonEncode({
                    '目标毫秒': timeMs,
                    '用户问题': question,
                    '对应分钟初读资料（仅供定位）': words,
                  }),
                },
                for (final entry in frames.entries) ...[
                  {'type': 'text', 'text': '原片取帧位置 ${entry.key} 毫秒'},
                  {
                    'type': 'image_url',
                    'image_url': {
                      'url':
                          'data:image/jpeg;base64,${base64Encode(entry.value)}',
                    },
                  },
                ],
                if (subtitleStrip != null) ...[
                  {'type': 'text', 'text': '同一时间窗口的画面底部裁片（带时码），只核对可见字幕。'},
                  {
                    'type': 'image_url',
                    'image_url': {
                      'url':
                          'data:image/jpeg;base64,${base64Encode(subtitleStrip)}',
                    },
                  },
                ],
              ],
            },
          ],
        }),
      );
      await check();
      if (r.statusCode != 200) {
        return missing('已取得原片，第一通道识图返回 HTTP ${r.statusCode}');
      }
      final raw =
          jsonDecode(
                utf8.decode(r.bodyBytes),
              )['choices'][0]['message']['content']
              as String;
      final parsed = jsonDecode(
        raw
            .trim()
            .replaceFirst(RegExp(r'^\x60\x60\x60(?:json)?\s*'), '')
            .replaceFirst(RegExp(r'\s*\x60\x60\x60$'), ''),
      );
      if (parsed is! Map || parsed['recognized'] is! bool) {
        return missing('第一通道未返回可用的画面判断');
      }
      final observation = (parsed['summary'] as String).trim();
      if (observation.isEmpty) return missing('第一通道未返回画面说明');
      return VideoReviewResult(
        job,
        scope,
        timeMs,
        observation,
        recognized: parsed['recognized'] as bool,
      );
    } catch (e) {
      return missing(videoError(e));
    } finally {
      _inFlight.remove(token);
      cancellation?.cancel();
      vision?.close();
      try {
        await reader?.close();
      } finally {
        if (temporary != null) await clearJob(temporary);
      }
    }
  }
}
