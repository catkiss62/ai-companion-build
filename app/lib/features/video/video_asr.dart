import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;

import '../../core/ai/deepseek_client.dart';
import '../../core/ai/first_channel_route.dart';
import '../../core/ai/generation_cancellation.dart';
import '../../core/storage/secure_config.dart';

typedef VideoTranscript = ({String text, int durationMs});

/// One video task may reopen its reader after a network change. These limits
/// never leave memory or affect another task, vision or text requests.
class VideoAsrLimits {
  VideoAsrLimits({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;
  final DateTime Function() _clock;
  String? _subscription, _base;
  DateTime? _subscriptionRetry, _baseRetry;

  void clear() {
    _subscription = _base = null;
    _subscriptionRetry = _baseRetry = null;
  }

  bool _waiting(DateTime? until) => until == null || _clock().isBefore(until);
  bool _skipPlan(String key) => _subscription == key && _waiting(_subscriptionRetry);
  bool _skipBase(String key) => _base == key && _waiting(_baseRetry);

  DateTime _retryAfter(String? header) {
    final now = _clock();
    final value = header?.trim() ?? '';
    final seconds = int.tryParse(value);
    if (seconds != null && seconds >= 0) {
      // More than a day already exceeds the lifetime of this short task.
      return now.add(Duration(seconds: math.min(seconds, 86400)));
    }
    if (value.isNotEmpty) {
      try {
        return HttpDate.parse(value);
      } catch (_) {
        // Invalid HTTP date. Use the short local backoff below.
      }
    }
    return now.add(const Duration(seconds: 20));
  }
}

/// One reader owns one ASR transport. Each WAV is an independent request,
/// so a failure halfway through a video can still fall back for that clip.
class VideoAsr {
  VideoAsr({
    required this.secure,
    required this.clientFactory,
    required this.current,
    this.timeout = const Duration(seconds: 120),
    VideoAsrLimits? limits,
  }) : _limits = limits ?? VideoAsrLimits();

  final SecureConfig secure;
  final http.Client Function() clientFactory;
  final Future<bool> Function() current;
  final Duration timeout;
  final _clients = <http.Client>{};
  bool _closed = false;
  final VideoAsrLimits _limits;
  int uploads = 0;

  static String _baseKey(Uri uri, String key) =>
      sha256.convert(utf8.encode(jsonEncode([uri.toString(), key.trim()]))).toString();

  // Skip decoding the WAV as well as the upload only when both routes are
  // known unavailable. The router still checks the actual target at dispatch.
  Future<void> checkBeforeDecode() async {
    if (_limits._base == null || !_limits._waiting(_limits._baseRetry)) return;
    final base = await secure.readFirstProfile();
    if (!_limits._skipBase(_baseKey(_baseUri(base.endpoint), base.apiKey))) return;
    final plan = await FirstChannelPlan.read(secure);
    if (_closed || !await current()) {
      throw const GenerationSuspendedByRuntimeGateException();
    }
    if (!plan.active || _limits._skipPlan(plan.fingerprint)) _unavailable();
  }

  Never _unavailable() => throw StateError(_limits._baseRetry == null
      ? '本条视频的转写接口不可用，继续读取画面和字幕'
      : '转写接口限流，暂时跳过音轨');

  Never _rejectBase(int status, String baseKey, String? retryAfter) {
    if (const {401, 403, 404, 405, 410}.contains(status) || status == 429) {
      _limits._base = baseKey;
      _limits._baseRetry = status == 429 ? _limits._retryAfter(retryAfter) : null;
    }
    throw StateError('音轨转写失败（状态码 $status）');
  }

  // The subscription uses MiniMax's native multipart API, not DeepSeek's
  // /tools/asr. Never derive the subscription host from a user-editable URL.
  static final planUri = Uri.parse(FirstChannelPlan.endpoint)
      .replace(path: '/v1/speech_to_text');

  static Uri _baseUri(String address) {
    final endpoint = Uri.tryParse(address);
    const suffix = '/chat/completions';
    if (endpoint == null || endpoint.scheme != 'https' ||
        endpoint.host.isEmpty || endpoint.userInfo.isNotEmpty ||
        !endpoint.path.endsWith(suffix)) {
      throw StateError('当前第一通道未配置兼容的语音转写地址');
    }
    final prefix = endpoint.path.substring(0, endpoint.path.length - suffix.length);
    return Uri.https(endpoint.authority, DeepSeekClient.isOfficialEndpoint(address)
        ? '/v1/tools/asr' : '$prefix/tools/asr');
  }

  Future<VideoTranscript> transcribe(Uint8List wav) async {
    final base = await secure.readFirstProfile();
    if (base.apiKey.trim().isEmpty) throw StateError('第一通道缺少 API Key');
    final baseUri = _baseUri(base.endpoint);
    final baseKey = _baseKey(baseUri, base.apiKey);
    final plan = await FirstChannelPlan.read(secure);
    final fingerprint = plan.fingerprint;
    Future<bool> valid() async => !_closed && await current();
    Future<void> check() async {
      if (!await valid() || await secure.readFirstProfile() != base ||
          (await FirstChannelPlan.read(secure)).fingerprint != fingerprint || _closed) {
        throw const GenerationSuspendedByRuntimeGateException();
      }
    }

    return FirstChannelSession().request<VideoTranscript>(
      secure: secure, apiKey: base.apiKey, endpoint: base.endpoint,
      model: 'asr', usageLane: 'video_asr',
      timeout: timeout, current: valid,
      send: (target, remaining) async {
        if (target.isPlan && _limits._skipPlan(fingerprint)) {
          // Let the router perform its usual checks before using the base
          // profile, without another audio upload to an unsupported endpoint.
          throw const FormatException('订阅接口暂时无法转写');
        }
        await check();
        final subscription = target.isPlan;
        if (!subscription && _limits._skipBase(baseKey)) _unavailable();
        if (subscription && (!plan.active || target.endpoint != FirstChannelPlan.endpoint ||
            target.apiKey != plan.apiKey)) {
          throw const GenerationSuspendedByRuntimeGateException();
        }
        final request = http.MultipartRequest('POST', subscription ? planUri : baseUri)
          ..followRedirects = false
          ..headers['Authorization'] = 'Bearer ${target.apiKey.trim()}'
          ..files.add(http.MultipartFile.fromBytes('file', wav, filename: 'clip.wav'));
        if (subscription) {
          request.fields.addAll(const {
            'model': 'asr-1.0', 'response_format': 'json', 'stream': 'false',
          });
        }
        final client = clientFactory();
        _clients.add(client);
        final attempt = target.trace?.begin(plan: subscription,
            official: DeepSeekClient.isOfficialEndpoint(target.endpoint), mode: 'json');
        String? retryAfter;
        try {
          uploads++;
          final response = await client.send(request)
              .then(http.Response.fromStream).timeout(remaining);
          attempt?.status(response.statusCode);
          await check();
          retryAfter = response.headers['retry-after'];
          final result = _decode(response, subscription, wav.length, baseKey);
          attempt?.output();
          attempt?.complete();
          return result;
        } on FirstChannelFailure catch (error) {
          attempt?.failed(error);
          // Only an explicit account-wide denial belongs in the shared
          // cooldown. A missing ASR entitlement must never disable vision.
          if (error.transient || error.fundsExhausted) rethrow;
          if (error.invalidProfile || const {405, 410, 429}.contains(error.status) || error.code == 2062) {
            _limits._subscription = fingerprint;
            _limits._subscriptionRetry = error.status == 429 || error.code == 2062
                ? _limits._retryAfter(retryAfter) : null;
          }
          throw const FormatException('订阅接口暂时无法转写');
        } on FormatException catch (error) {
          attempt?.failed(error);
          if (subscription) {
            _limits._subscription = fingerprint;
            _limits._subscriptionRetry = null;
          }
          throw const FormatException('没有返回有效转写文字');
        } catch (error) {
          attempt?.failed(error);
          rethrow;
        } finally {
          attempt?.finish();
          // Each attempt has its own WifiVideoClient. Closing it aborts the
          // Android request on timeout before a retry or paid fallback.
          if (_clients.remove(client)) client.close();
        }
      },
    );
  }

  VideoTranscript _decode(http.Response response, bool subscription, int bytes, String baseKey) {
    final status = response.statusCode;
    if (status != 200) {
      if (subscription) {
        FirstChannelFailure.check(status, utf8.decode(response.bodyBytes, allowMalformed: true));
        throw FirstChannelFailure(status);
      }
      _rejectBase(status, baseKey, response.headers['retry-after']);
    }
    final body = utf8.decode(response.bodyBytes);
    final data = subscription ? FirstChannelFailure.decodeEnvelope(body) : jsonDecode(body);
    if (subscription) FirstChannelFailure.checkFrame(status, data);
    if (!subscription && data is Map) {
      final code = FirstChannelFailure.embeddedStatus(data);
      if (code != null) _rejectBase(code, baseKey, response.headers['retry-after']);
      if (data['error'] != null) throw const FormatException('没有返回转写文字');
    }
    if (data is! Map || data['text'] is! String) {
      throw const FormatException('没有返回转写文字');
    }
    final duration = subscription ? data['duration'] : data['duration_ms'];
    final ms = duration is num ? duration * (subscription ? 1000 : 1) : null;
    return (
      text: (data['text'] as String).trim(),
      durationMs: ms != null && ms.isFinite && ms >= 0
          ? ms.round() : math.max(0, (bytes - 44) * 1000 ~/ 32000),
    );
  }

  void close() {
    _closed = true;
    for (final client in _clients) {
      client.close();
    }
    _clients.clear();
  }
}
