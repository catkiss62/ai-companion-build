import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

typedef DshCallback =
    Future<Object?> Function(
      String method,
      Map<String, dynamic> data,
      Future<bool> Function() cancelled,
    );

abstract interface class DshTransport {
  Future<Object?> request(
    String key,
    String method,
    Map<String, dynamic> data, {
    required DshCallback callback,
    Future<bool> Function()? cancelled,
    Duration? timeout,
  });

  Future<void> close(String key);
}

/// Optional: only a transport which receives runner disconnect notifications
/// can safely avoid the next redundant background handshake.
abstract interface class DshRunnerStatus implements DshTransport {
  bool hasRunner(String key, String mode);
}

// One channel per Flutter engine. The Android coordinator owns the shared
// process and routes each foreground request back to its originating engine.
final DshTransport defaultDshTransport = ChannelDshTransport();

class _Route {
  _Route(this.key, this.callback, this.cancelled);

  final String key;
  final DshCallback callback;
  final Future<bool> Function()? cancelled;
}

class _Request {
  _Request(this.route);

  final _Route route;
  final result = Completer<Object?>();
}

class ChannelDshTransport implements DshRunnerStatus {
  ChannelDshTransport([
    this._channel = const MethodChannel('ai_companion/fishbowl_js'),
  ]) {
    _channel.setMethodCallHandler(_receive);
  }

  final MethodChannel _channel;
  final _requests = <String, _Request>{};
  final _callbacks = <String, _Route>{};
  _Route? _runner;
  String? _mode;
  int _generation = 0;

  @override
  bool hasRunner(String key, String mode) =>
      _runner?.key == key && _mode == mode;

  Future<void> _send(Map<String, dynamic> frame) =>
      _channel.invokeMethod<void>('send', jsonEncode(frame));

  // A failed reply cannot be recovered by repeating a model call or a write.
  Future<void> _bestEffort(Map<String, dynamic> frame) async {
    try {
      await _send(frame);
    } catch (_) {
      // The private process or originating Flutter engine already went away.
    }
  }

  void _fail(String id, String code, {bool cancel = false}) {
    final pending = _requests.remove(id);
    if (pending == null) return;
    if (cancel) unawaited(_bestEffort({'type': 'cancel', 'id': id}));
    pending.result.completeError(PlatformException(code: code));
  }

  void _forget(String key, {bool cancel = false}) {
    if (_runner?.key == key) {
      _generation++;
      _runner = null;
      _mode = null;
    }
    _callbacks.removeWhere((_, route) => route.key == key);
    for (final entry in _requests.entries.toList()) {
      if (entry.value.route.key == key) {
        _fail(entry.key, 'fishbowl_unknown', cancel: cancel);
      }
    }
  }

  Future<void> _receive(MethodCall call) async {
    final value = call.arguments;
    if (value is! String) return;
    if (call.method == 'disconnected') {
      _forget(value);
      return;
    }
    if (call.method != 'message') return;
    final Object? frame;
    try {
      frame = jsonDecode(value);
    } on FormatException {
      return;
    }
    if (frame is! Map || frame['id'] is! String) return;
    final id = frame['id'] as String;
    switch (frame['type']) {
      case 'response':
        if (frame['ok'] != true) {
          _fail(id, 'fishbowl_failed');
        } else {
          _requests.remove(id)?.result.complete(frame['data']);
        }
      case 'cancel':
        _callbacks.remove(id);
      case 'request':
        // Do not block the channel while fetch/model is pending. Node can
        // cancel it while the Dart operation is awaiting a network response.
        if (!_callbacks.containsKey(id)) {
          unawaited(_reply(id, frame['method'], frame['data']));
        }
    }
  }

  Future<void> _reply(String id, Object? method, Object? data) async {
    Future<void> reject(String reason) => _bestEffort({
      'type': 'response',
      'id': id,
      'ok': false,
      'error': reason,
    });
    if (data is! Map<String, dynamic> || method is! String) {
      return reject('fishbowl_invalid');
    }
    // There is deliberately no fallback from a missing/expired owner request
    // to the autonomous callback. Owner text and capabilities stay scoped.
    final origin = data['__origin'];
    _Route? source() => origin == null ? _runner : _requests[origin]?.route;
    final route = source();
    if (route == null || data['__key'] != route.key) {
      return reject('fishbowl_stale');
    }
    _callbacks[id] = route;
    final generation = _generation;
    bool stale() =>
        _callbacks[id] != route ||
        (origin == null ? generation != _generation : source() != route);
    Future<bool> cancelled() async =>
        stale() || await _cancelled(route.cancelled) || stale();

    try {
      if (await cancelled()) return await reject('fishbowl_cancelled');
      final result = await route.callback(method, data, cancelled);
      if (_callbacks[id] != route) return;
      if (await cancelled()) return await reject('fishbowl_cancelled');
      await _send({'type': 'response', 'id': id, 'ok': true, 'data': result});
    } catch (_) {
      if (_callbacks[id] == route) await reject('fishbowl_callback');
    } finally {
      if (_callbacks[id] == route) _callbacks.remove(id);
    }
  }

  static Future<bool> _cancelled(Future<bool> Function()? test) async {
    try {
      return test != null && await test();
    } catch (_) {
      return true;
    }
  }

  @override
  Future<Object?> request(
    String key,
    String method,
    Map<String, dynamic> data, {
    required DshCallback callback,
    Future<bool> Function()? cancelled,
    Duration? timeout,
  }) async {
    if (await _cancelled(cancelled)) {
      throw PlatformException(code: 'fishbowl_cancelled');
    }
    final id = 'd-${const Uuid().v4()}';
    final route = _Route(key, callback, cancelled);
    final pending = _Request(route);
    _requests[id] = pending;
    // Only the background lease owner sends setMode. A repeated start from
    // chat or settings never displaces a running event or turn subscription.
    if (method == 'setMode') {
      // A lease heartbeat refreshes the handler for future requests without
      // aborting the long poll already owned by this mode and generation.
      if (_runner?.key != key || _mode != data['mode']) _generation++;
      _mode = data['mode']?.toString();
      _runner = route;
    }
    final deadline = Timer(timeout ?? const Duration(minutes: 4), () {
      _fail(id, 'fishbowl_unknown', cancel: true);
    });
    var checking = false;
    final watcher = cancelled == null
        ? null
        : Timer.periodic(const Duration(milliseconds: 500), (_) async {
            if (checking) return;
            checking = true;
            if (await _cancelled(cancelled)) {
              _fail(id, 'fishbowl_cancelled', cancel: true);
            }
            checking = false;
          });
    try {
      unawaited(
        Future.sync(
          () => _send({
            'type': 'request',
            'id': id,
            'method': method,
            'data': {...data, '__key': key, '__origin': id},
          }),
        ).catchError((Object error) {
          _fail(
            id,
            error is PlatformException && error.code == 'fishbowl_unknown'
                ? 'fishbowl_unknown'
                : 'fishbowl_unavailable',
          );
        }),
      );
      final result = await pending.result.future;
      if (await _cancelled(cancelled)) {
        throw PlatformException(code: 'fishbowl_cancelled');
      }
      return result;
    } catch (_) {
      if (_runner == route) {
        _runner = null;
        _generation++;
      }
      rethrow;
    } finally {
      watcher?.cancel();
      deadline.cancel();
      _requests.remove(id);
    }
  }

  @override
  Future<void> close(String key) async {
    _forget(key, cancel: true);
    try {
      await request(
        key,
        'close',
        const {},
        callback: (_, _, _) => throw PlatformException(code: 'fishbowl_stale'),
        timeout: const Duration(seconds: 3),
      );
    } catch (_) {
      // A stuck runner or detached engine still requires native teardown.
    } finally {
      await _channel.invokeMethod<void>('reset', key);
    }
  }
}
