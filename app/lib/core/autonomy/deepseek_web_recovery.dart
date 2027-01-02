part of 'layered_public_web_provider.dart';

/// Only bounded, non-content metadata may leave the provider for diagnostics.
class WebStage {
  const WebStage({
    required this.stage,
    required this.service,
    this.error = '',
    this.elapsed = Duration.zero,
    this.input = 0,
    this.output = 0,
    this.recovery = false,
    this.statusCode,
  });

  final String stage, service, error;
  final Duration elapsed;
  final int input, output;
  final bool recovery;
  final int? statusCode;

  static int? _status(String error) {
    final code = RegExp(r'(?:^|_)http_(\d{3})$').firstMatch(error)?[1];
    if (code != null) return int.tryParse(code);
    if (error.isEmpty ||
        error.endsWith('_empty') ||
        error.endsWith('_partial') ||
        error.endsWith('_invalid_response') ||
        error.endsWith('_format') ||
        error.endsWith('_incomplete')) {
      return 200;
    }
    return null;
  }
}

/// One request, shared by the configured search routes. Direct web tools
/// require their own opt-in and an official key. Never send a relay or
/// subscription credential, a conversation, or a URL from another route.
class DeepSeekWebRecovery {
  DeepSeekWebRecovery(this._secure, {required this.allowed});

  final SecureConfig _secure;
  final Future<bool> Function() allowed;
  final _elapsed = Stopwatch();
  final _attempted = <String>{};
  final _read = <String, String>{};
  final _originals = <String, String>{};
  final _requestedBodies = <String>{};
  bool _terminal = false;
  String? _activeQuery;
  String? _account;
  bool _searchFailure = false;
  bool _hasLinks = false;
  int _running = 0;

  // Changing the query resets only the primary engines' outcome. The official
  // request cap and retrieved source versions belong to the whole tool chain.
  bool _needsSearch(String query, String failure, bool hasLinks) {
    if (_activeQuery != query) {
      _activeQuery = query;
      _searchFailure = false;
      _hasLinks = false;
    }
    _searchFailure |=
        failure.isNotEmpty && !failure.endsWith('_not_configured');
    _hasLinks |= hasLinks;
    return _searchFailure && !_hasLinks;
  }

  bool _unavailable(String slot) =>
      _terminal ||
      _attempted.contains(slot) ||
      slot.startsWith('fetch:') &&
          _attempted.where((s) => s.startsWith('fetch:')).length >= 3;

  static const _budget = Duration(seconds: 16);
  static const _perRequest = Duration(seconds: 9);

  // No retry on an unknown outcome. Reserve the slot before the POST and use
  // the caller's cancellable client. A disabled path is not a failed request.
  Future<_WebReply?> _post(
    http.Client client,
    GenerationCancellationToken? token,
    String tool,
    Map<String, Object> body,
  ) async {
    token?.throwIfCancelled();
    final slot = tool == 'search' ? 'search' : 'fetch:${body['url']}';
    if (_unavailable(slot)) return null;
    Duration remaining() => _budget - _elapsed.elapsed;
    if (remaining() <= Duration.zero) return null;
    final abort = Completer<void>();
    _running++;
    _elapsed.start();
    try {
      if (!await allowed().timeout(remaining())) return null;
      token?.throwIfCancelled();
      final profile = await _secure.readFirstProfile().timeout(remaining());
      final endpoint = Uri.tryParse(profile.endpoint.trim());
      final key = profile.apiKey.trim();
      if (endpoint == null ||
          endpoint.scheme != 'https' ||
          endpoint.host != 'api.deepseek.com' ||
          endpoint.port != 443 ||
          endpoint.userInfo.isNotEmpty ||
          key.isEmpty) {
        return null;
      }
      token?.throwIfCancelled();
      if (!await allowed().timeout(remaining())) return null;
      token?.throwIfCancelled();
      final left = remaining();
      if (left <= Duration.zero || _unavailable(slot)) return null;
      final account = sha256.convert(utf8.encode(key)).toString();
      _account ??= account;
      if (_account != account) return null;
      _attempted.add(slot);
      final request =
          http.AbortableRequest(
              'POST',
              Uri.https('api.deepseek.com', '/v1/tools/$tool'),
              abortTrigger: abort.future,
            )
            ..followRedirects = false
            ..headers.addAll({
              'Authorization': 'Bearer $key',
              'Content-Type': 'application/json',
            })
            ..bodyBytes = utf8.encode(jsonEncode(body));
      final response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(left < _perRequest ? left : _perRequest);
      token?.throwIfCancelled();
      final status = response.statusCode;
      if (status != 200) {
        if (const {401, 402, 403, 429}.contains(status)) _terminal = true;
        return _WebReply(status, 'deepseek_${tool}_http_$status');
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map) throw const FormatException();
      return _WebReply(status, '', decoded);
    } on GenerationCancelledByUserException {
      rethrow;
    } on GenerationSuspendedByRuntimeGateException {
      rethrow;
    } on TimeoutException {
      _terminal = true;
      return _attempted.contains(slot)
          ? _WebReply(null, 'deepseek_${tool}_timeout')
          : null;
    } on FormatException {
      return _attempted.contains(slot)
          ? _WebReply(200, 'deepseek_${tool}_invalid_response')
          : null;
    } catch (_) {
      token?.throwIfCancelled();
      _terminal = true;
      return _attempted.contains(slot)
          ? _WebReply(null, 'deepseek_${tool}_network')
          : null;
    } finally {
      abort.complete();
      if (--_running == 0) _elapsed.stop();
    }
  }

  Future<_TavilyBatch?> _search(
    LayeredPublicWebProvider provider,
    String query,
    DateTime now,
  ) async {
    final domains = provider.topic?.domains ?? const <String>[];
    final fresh = provider.recentMode || provider.topic?.fresh == true;
    final after = now
        .subtract(const Duration(days: 7))
        .toIso8601String()
        .split('T')
        .first;
    final scoped = [
      query,
      if (domains.isNotEmpty) domains.map((d) => 'site:$d').join(' OR '),
      if (fresh) 'after:$after',
    ].join(' ');
    final timer = Stopwatch()..start();
    final reply = await _post(provider._client, provider._token, 'search', {
      'query': scoped,
      'count': 5,
      'need_content': false,
    });
    if (reply == null) return null;
    final raw = reply.data['results'];
    final hits = <_TavilyResult>[];
    var error = reply.error;
    if (error.isEmpty) {
      if (raw is! List) {
        error = 'deepseek_search_invalid_response';
      } else {
        for (final row in raw.whereType<Map>().take(5)) {
          final uri = PublicWebTopic.publicPage(row['url']?.toString() ?? '');
          if (uri == null || !PublicWebTopic.matchesDomain(uri.host, domains)) {
            continue;
          }
          final title = LayeredPublicWebProvider._plain(
            row['title']?.toString() ?? '',
          );
          if (title.isEmpty) continue;
          hits.add(
            _TavilyResult(
              title: LayeredPublicWebProvider._bounded(title, 160),
              domain: uri.host,
              url: uri.toString(),
              content: LayeredPublicWebProvider._bounded(
                LayeredPublicWebProvider._plain(
                  row['snippet']?.toString() ?? '',
                ),
                800,
              ),
            ),
          );
        }
      }
    }
    provider.stages.add(
      WebStage(
        stage: 'search',
        service: 'deepseek',
        recovery: true,
        input: 1,
        output: hits.length,
        elapsed: timer.elapsed,
        statusCode: reply.status,
        error: error,
      ),
    );
    return _TavilyBatch(results: hits, failureReason: error);
  }

  Future<String?> _fetch(LayeredPublicWebProvider provider, String url) async {
    final uri = PublicWebTopic.publicPage(url);
    if (uri == null ||
        WebPageEvidence.sourceUrl(url) != url ||
        !PublicWebTopic.matchesDomain(
          uri.host,
          provider.topic?.domains ?? const [],
        )) {
      return null;
    }
    final timer = Stopwatch()..start();
    final reply = await _post(provider._client, provider._token, 'fetch', {
      'url': uri.toString(),
    });
    if (reply == null) return null;
    var error = reply.error;
    final raw = reply.data['content'];
    final content = raw is String ? raw.trim() : '';
    if (error.isEmpty) {
      final issue = WebPageEvidence.rejection(
        content,
        truncated:
            reply.data['truncated'] == true ||
            reply.data['is_truncated'] == true,
      );
      if (issue != null) error = 'deepseek_fetch_$issue';
    }
    provider.stages.add(
      WebStage(
        stage: 'extract',
        service: 'deepseek',
        recovery: true,
        input: 1,
        output: error.isEmpty ? 1 : 0,
        elapsed: timer.elapsed,
        statusCode: reply.status,
        error: error,
      ),
    );
    return error.isEmpty ? content : null;
  }
}

class _WebReply {
  const _WebReply(this.status, this.error, [this.data = const {}]);
  final int? status;
  final String error;
  final Map data;
}
