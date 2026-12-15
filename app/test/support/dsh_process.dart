import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:ai_companion_localfirst/core/fishbowl/dsh/transport.dart';

/// The app protocol over pipes instead of the Android-only socketpair.
class OfflineNode implements DshTransport {
  final Map<String, Completer<Object?>> _waiting = {};
  final Map<String, DshCallback> _routes = {};
  DshCallback? runner;
  final Set<String> _cancelled = {};
  final errors = <String>[];
  final frames = <String>[];
  late final Process _node;
  late final Directory home;
  int serial = 0;
  bool _closing = false;
  static bool available() {
    try {
      final r = Process.runSync('node', [
        '-e',
        'if(!require("node:module").registerHooks)process.exit(1)',
      ]);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  bool _ownsHome = true;
  Future<void> open({Directory? workspace}) async {
    _ownsHome = workspace == null;
    home = workspace ?? await Directory.systemTemp.createTemp('dsh-');
    if (workspace != null) await workspace.create(recursive: true);
    _node = await Process.start('node', [
      'tools/fishbowl/desktop.mjs',
      home.path,
    ]);
    _node.stderr.transform(utf8.decoder).listen(errors.add);
    _node.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(
      (line) async {
        final frame = jsonDecode(line);
        final id = frame['id'] as String;
        if (frame['type'] == 'response') {
          if (frame['ok'] == true) {
            _waiting[id]?.complete(frame['data']);
          } else {
            _waiting[id]?.completeError(StateError(frame['error']));
          }
        } else if (frame['type'] == 'cancel') {
          _cancelled.add(id);
        } else {
          final data = frame['data'] as Map<String, dynamic>;
          final callback = data['__origin'] == null
              ? runner
              : _routes[data['__origin']];
          try {
            final result = await callback!(
              frame['method'],
              data,
              () async => _closing || _cancelled.contains(id),
            );
            if (!_closing) {
              _send({'type': 'response', 'ok': true, 'data': result, 'id': id});
            }
          } catch (e, st) {
            if (!_closing && !_cancelled.contains(id)) {
              errors.add('$e ${st.toString().split("\n").take(4).join("\n")}');
              _send({'type': 'response', 'id': id, 'ok': false});
            }
          }
        }
      },
    );
  }

  void _send(Map packet) {
    frames.add(jsonEncode(packet));
    _node.stdin.writeln(frames.last);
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
    final id = 't-${serial++}';
    _routes[id] = callback;
    if (method == 'setMode') runner = callback;
    final c = _waiting[id] = Completer();
    _send({
      'type': 'request',
      'id': id,
      'method': method,
      'data': {...data, '__key': key, '__origin': id},
    });
    try {
      return await c.future.timeout(const Duration(seconds: 10));
    } finally {
      _waiting.remove(id);
      _routes.remove(id);
    }
  }

  @override
  Future<void> close(String key) async {
    if (_closing) return;
    await request(key, 'close', {}, callback: (_, _, _) async => null);
    await dispose();
  }

  Future<void> dispose() async {
    if (_closing) return;
    _closing = true;
    await _node.stdin.close();
    await _node.exitCode.timeout(
      const Duration(seconds: 4),
      onTimeout: () {
        _node.kill();
        return -1;
      },
    );
    if (_ownsHome) await home.delete(recursive: true);
  }
}
